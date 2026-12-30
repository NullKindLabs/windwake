#!/usr/bin/env python3
"""Generate seeded room/voice audio, run unseen --hear-wav replays, and enforce latency/accuracy gates."""

import argparse
import array
from concurrent.futures import ThreadPoolExecutor, as_completed
import ctypes
import json
import math
import os
from pathlib import Path
import random
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import wave

SAMPLE_RATE = 16000
SPEECH_DB = -32.0
ROOM_BASE_DB = -30.0
ROOM_DURATION_S = 45
SEED = 20261229

ALL_ROOMS = [
    ("silent", None, None),
    ("fan-45", "fan", -45),
    ("fan-38", "fan", -38),
    ("office-42", "office", -42),
    ("babble-45", "babble", -45),
    ("person-45", "person", -45),
    ("music-45", "music", -45),
]
ROOM_MAP = {name: (kind, db) for name, kind, db in ALL_ROOMS}

CHATTER_LINES = [
    "The weather looks pretty calm this afternoon and the train arrives around four thirty.",
    "I left the folder on the kitchen counter next to the green mug and the notebook.",
    "We should probably water the balcony plants before the sun gets too warm tomorrow.",
    "Last weekend we walked through the park and watched a long row of boats go by.",
]

NOVELTY_VOICES = {
    "Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos",
    "Eddy", "Flo", "Good News", "Grandma", "Grandpa", "Jester", "Junior",
    "Organ", "Reed", "Rocko", "Sandy", "Shelley", "Superstar", "Ralph",
    "Trinoids", "Whisper", "Wobble", "Zarvox",
}


# ---------------------------------------------------------------------------
# Audio helpers (plain Python stdlib, no numpy)
# ---------------------------------------------------------------------------

def read_wav(path):
    with wave.open(str(path), "rb") as wf:
        if wf.getnchannels() != 1 or wf.getsampwidth() != 2 or wf.getframerate() != SAMPLE_RATE:
            raise RuntimeError(f"unexpected WAV format in {path}")
        buf = array.array("h")
        buf.frombytes(wf.readframes(wf.getnframes()))
    if sys.byteorder != "little":
        buf.byteswap()
    return [v / 32768.0 for v in buf]


def write_wav(path, samples):
    buf = array.array(
        "h", (int(max(-1.0, min(1.0, v)) * 32767.0) for v in samples)
    )
    if sys.byteorder != "little":
        buf.byteswap()
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(SAMPLE_RATE)
        wf.writeframes(buf.tobytes())


def rms_db(samples):
    if not samples:
        return -120.0
    power = sum(v * v for v in samples) / len(samples)
    return 10.0 * math.log10(power + 1e-12)


def normalize_db(samples, target_db):
    current = rms_db(samples)
    if current <= -100.0:
        return list(samples)
    gain = 10.0 ** ((target_db - current) / 20.0)
    return [v * gain for v in samples]


def apply_fade(samples, fade_db, fade_seconds):
    """Ramp gain linearly in dB over the last `fade_seconds` of `samples`."""
    if not samples or fade_seconds <= 0 or fade_db == 0:
        return list(samples)
    fade_len = min(len(samples), int(round(fade_seconds * SAMPLE_RATE)))
    start = len(samples) - fade_len
    out = list(samples)
    for i in range(fade_len):
        frac = (i + 1) / float(fade_len)
        gain = 10.0 ** ((fade_db * frac) / 20.0)
        out[start + i] *= gain
    return out


def trim_silence(samples, keep_ms=30):
    if not samples:
        return []
    peak = max(abs(v) for v in samples)
    thresh = max(0.0025, peak * 0.04)
    win = SAMPLE_RATE // 100  # 10 ms
    n = len(samples)

    start = 0
    while start < n:
        end = min(n, start + win)
        rms = math.sqrt(sum(v * v for v in samples[start:end]) / (end - start))
        if rms >= thresh:
            break
        start = end

    stop = n
    while stop > start:
        beg = max(start, stop - win)
        rms = math.sqrt(sum(v * v for v in samples[beg:stop]) / (stop - beg))
        if rms >= thresh:
            break
        stop = beg

    if start >= stop:
        return list(samples)
    pad = int(SAMPLE_RATE * keep_ms / 1000.0)
    return samples[max(0, start - pad): min(n, stop + pad)]


def active_end_s(samples):
    if not samples:
        return 0.0
    peak = max(abs(v) for v in samples)
    thresh = max(0.0025, peak * 0.04)
    win = SAMPLE_RATE // 100
    stop = len(samples)
    while stop > 0:
        beg = max(0, stop - win)
        rms = math.sqrt(sum(v * v for v in samples[beg:stop]) / (stop - beg))
        if rms >= thresh:
            return stop / float(SAMPLE_RATE)
        stop = beg
    return 0.0


def synthesize_say(text, voice, tmp_dir, tag, target_db=SPEECH_DB):
    aiff = tmp_dir / f"{tag}.aiff"
    wav = tmp_dir / f"{tag}.wav"
    cmd = ["say", "-o", str(aiff)]
    if voice:
        cmd.extend(["-v", voice])
    cmd.append(text)
    subprocess.run(cmd, check=True)
    subprocess.run(
        [
            "afconvert",
            "-f", "WAVE",
            "-d", f"LEI16@{SAMPLE_RATE}",
            "-c", "1",
            str(aiff),
            str(wav),
        ],
        check=True,
    )
    aiff.unlink(missing_ok=True)
    raw = read_wav(wav)
    trimmed = trim_silence(raw, keep_ms=25)
    return normalize_db(trimmed, target_db)


def list_installed_voices():
    out = subprocess.check_output(["say", "-v", "?"], text=True, errors="replace")
    voices = []
    for line in out.splitlines():
        m = re.match(r"^(.+?)\s+([a-z]{2}_[A-Z]{2})\s+#", line)
        if not m:
            continue
        name = m.group(1).strip()
        locale = m.group(2).strip()
        base = name.split(" (", 1)[0].strip()
        if (base, locale) not in voices:
            voices.append((base, locale))
    return voices


def pick_voices():
    voices = list_installed_voices()
    good_en = [(n, loc) for n, loc in voices if n not in NOVELTY_VOICES and loc.startswith("en_")]
    if not good_en:
        good_en = [(n, loc) for n, loc in voices if loc.startswith("en_")]

    def choose(pool, locale_prefix, preferred):
        loc_voices = [n for n, loc in pool if loc == locale_prefix or loc.startswith(locale_prefix)]
        for pref in preferred:
            if pref in loc_voices:
                return pref
        return loc_voices[0] if loc_voices else None

    us = choose(good_en, "en_US", ["Samantha", "Alex", "Aaron", "Nicky", "Allison", "Ava", "Tom", "Fred"])
    gb = choose(good_en, "en_GB", ["Daniel", "Serena", "Kate", "Oliver", "Arthur", "Martha"])
    ind = choose(good_en, "en_IN", ["Rishi", "Aman", "Veena", "Sangeeta", "Tara"])
    extras = [
        n for n, loc in good_en
        if loc in ("en_AU", "en_IE", "en_ZA", "en_SG", "en_CA") and n not in (us, gb, ind)
    ]
    all_eng = [n for n, _ in good_en]

    picked = []
    for candidate in [us, gb, ind] + extras + all_eng:
        if candidate and candidate not in picked:
            picked.append(candidate)
    if not us:
        us = picked[0] if picked else None
    if not gb:
        gb = next((v for v in picked if v != us), us)
    if not ind:
        ind = next((v for v in picked if v not in (us, gb)), gb or us)

    good_es = [(n, loc) for n, loc in voices if n not in NOVELTY_VOICES and loc.startswith("es_")]
    if not good_es:
        good_es = [(n, loc) for n, loc in voices if loc.startswith("es_")]
    es = choose(good_es, "es_", ["Mónica", "Monica", "Paulina", "Jorge", "Juan", "Diego", "Marisol"])

    pool = []
    for candidate in [gb, ind, us] + extras + all_eng:
        if candidate and candidate not in pool:
            pool.append(candidate)
    return {"us": us, "gb": gb, "in": ind, "es": es, "pool": pool[:6]}


def pink_noise(rng, n):
    b0 = b1 = b2 = 0.0
    out = []
    gauss = rng.gauss
    for _ in range(n):
        w = gauss(0.0, 1.0)
        b0 = 0.99765 * b0 + w * 0.0990460
        b1 = 0.96300 * b1 + w * 0.2965164
        b2 = 0.57000 * b2 + w * 1.0526913
        out.append(b0 + b1 + b2 + w * 0.1848)
    return out


def generate_rooms(tmp_dir, voices):
    rng = random.Random(SEED)
    n = SAMPLE_RATE * ROOM_DURATION_S
    room_files = {}

    fan = normalize_db(pink_noise(rng, n), ROOM_BASE_DB)
    p = tmp_dir / "fan.wav"
    write_wav(p, fan)
    room_files["fan"] = p

    raw_of = pink_noise(rng, n)
    two_pi = 2.0 * math.pi
    inv_sr = 1.0 / SAMPLE_RATE
    office = [
        v * (1.0 + 0.6 * math.sin(two_pi * 0.23 * i * inv_sr) + 0.3 * math.sin(two_pi * 1.7 * i * inv_sr))
        for i, v in enumerate(raw_of)
    ]
    office = normalize_db(office, ROOM_BASE_DB)
    for _ in range(90):
        idx = rng.randrange(n - 300)
        for k in range(240):
            office[idx + k] += rng.gauss(0.0, 0.15) * math.exp(-k / 50.0)
    office = normalize_db(office, ROOM_BASE_DB)
    p = tmp_dir / "office.wav"
    write_wav(p, office)
    room_files["office"] = p

    pool = voices["pool"] or [None]
    chatter_clips = []
    for i in range(4):
        v = pool[i % len(pool)]
        clip = synthesize_say(CHATTER_LINES[i % len(CHATTER_LINES)], v, tmp_dir, f"chatter_{i}")
        chatter_clips.append(clip)

    babble = [0.0] * n
    for j in range(8):
        clip = chatter_clips[j % len(chatter_clips)]
        if not clip:
            continue
        clen = len(clip)
        offset = j * 37123
        for i in range(n):
            babble[i] += clip[(i + offset) % clen]
    p = tmp_dir / "babble.wav"
    write_wav(p, normalize_db(babble, ROOM_BASE_DB))
    room_files["babble"] = p

    solo = chatter_clips[0]
    person = [solo[i % len(solo)] for i in range(n)] if solo else [0.0] * n
    p = tmp_dir / "person.wav"
    write_wav(p, normalize_db(person, ROOM_BASE_DB))
    room_files["person"] = p

    chords = [
        (261.63, 329.63, 392.00, 493.88),
        (220.00, 261.63, 329.63, 392.00),
        (174.61, 220.00, 261.63, 329.63),
        (196.00, 246.94, 293.66, 392.00),
    ]
    chord_len = SAMPLE_RATE * 5
    fade = SAMPLE_RATE // 2
    music = [0.0] * n
    for i in range(n):
        c_idx = (i // chord_len) % len(chords)
        pos = i % chord_len
        env = 1.0
        if pos < fade:
            env = pos / float(fade)
        elif pos > chord_len - fade:
            env = (chord_len - pos) / float(fade)
        t = i * inv_sr
        val = 0.0
        for f in chords[c_idx]:
            val += (
                0.60 * math.sin(two_pi * f * t)
                + 0.25 * math.sin(two_pi * 2.0 * f * t)
                + 0.10 * math.sin(two_pi * 3.0 * f * t)
            )
        music[i] = val * env
    p = tmp_dir / "music.wav"
    write_wav(p, normalize_db(music, ROOM_BASE_DB))
    room_files["music"] = p

    return room_files


# ---------------------------------------------------------------------------
# Requests table
# ---------------------------------------------------------------------------

def parse_action_list(text):
    text = text.strip()
    if not text or text == "-":
        return []
    items = []
    for raw in text.split(","):
        raw = raw.strip()
        if not raw:
            continue
        seg = None
        if "@" in raw:
            raw, seg_s = raw.rsplit("@", 1)
            seg = int(seg_s)
        if ":" not in raw:
            raise ValueError(f"bad action spec: {raw}")
        kind, target = raw.split(":", 1)
        items.append({"kind": kind.strip().lower(), "target": target.strip(), "seg": seg})
    return items


def parse_spoken_segments(spoken):
    parts = re.split(r"\|([0-9]+(?:\.[0-9]+)?)\|", spoken)
    segments = []
    for i in range(0, len(parts), 2):
        text = parts[i].strip()
        pause_after = float(parts[i + 1]) if i + 1 < len(parts) else 0.0
        speaker = "user"
        rel_db = 0.0
        fade_db = 0.0
        fade_s = 0.0

        m_other = re.match(r"^other(?:@([+-]?[0-9]+(?:\.[0-9]+)?))?:\s*(.+)$", text, re.IGNORECASE)
        if m_other:
            speaker = "other"
            if m_other.group(1):
                rel_db = float(m_other.group(1))
            text = m_other.group(2).strip()

        m_fade = re.search(r"\{fade=([+-]?[0-9]+(?:\.[0-9]+)?),([0-9]+(?:\.[0-9]+)?)\}", text)
        if m_fade:
            fade_db = float(m_fade.group(1))
            fade_s = float(m_fade.group(2))
            text = (text[:m_fade.start()] + text[m_fade.end():]).strip()

        segments.append({
            "speaker": speaker,
            "rel_db": rel_db,
            "fade_db": fade_db,
            "fade_s": fade_s,
            "text": text,
            "pause_after": pause_after,
        })
    return segments


def load_requests(table_path):
    rows = []
    for lineno, raw in enumerate(Path(table_path).read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if lineno <= 30 and line.startswith("id\t"):
            continue
        cols = raw.split("\t")
        if len(cols) not in (9, 10):
            raise ValueError(f"{table_path}:{lineno}: expected 9 or 10 tab-separated columns, got {len(cols)}")
        (
            req_id,
            voice_role,
            spoken,
            expect_s,
            forbid_s,
            expect_task,
            max_action_raw,
            quick_rooms,
            rooms,
        ) = [c.strip() for c in cols[:9]]
        task_state_raw = cols[9].strip() if len(cols) >= 10 else "-"
        task_state = "" if task_state_raw == "-" else task_state_raw
        if expect_task not in ("yes", "no", "any", "something", "stop", "no_stop"):
            raise ValueError(f"{table_path}:{lineno}: expect_task must be yes/no/any/something/stop/no_stop")
        max_action_override = None if max_action_raw == "-" else float(max_action_raw)
        all_room_names = [r[0] for r in ALL_ROOMS]
        room_list = all_room_names if rooms == "all" else [r.strip() for r in rooms.split(",") if r.strip()]
        quick_list = [] if quick_rooms == "-" else (
            all_room_names if quick_rooms == "all" else [r.strip() for r in quick_rooms.split(",") if r.strip()]
        )
        rows.append({
            "id": req_id,
            "voice_role": voice_role,
            "spoken": spoken,
            "segments": parse_spoken_segments(spoken),
            "expect_actions": parse_action_list(expect_s),
            "forbid_actions": parse_action_list(forbid_s),
            "expect_task": expect_task,
            "max_action_override": max_action_override,
            "quick_rooms": quick_list,
            "rooms": room_list,
            "task_state": task_state,
        })
    return rows


def build_request_wav(req, voices, tmp_dir):
    primary_voice = voices.get(req["voice_role"])
    if primary_voice is None:
        if req["voice_role"] == "es":
            return None  # Caller reports loud SKIPPED for missing Spanish voice.
        primary_voice = voices.get("us")
    other_pool = [v for v in voices["pool"] if v != primary_voice]
    other_voice = other_pool[0] if other_pool else primary_voice

    combined = []
    seg_info = []
    cursor = 0
    for idx, seg in enumerate(req["segments"]):
        v = primary_voice if seg["speaker"] == "user" else other_voice
        target_db = SPEECH_DB + seg["rel_db"]
        clip = synthesize_say(seg["text"], v, tmp_dir, f"req_{req['id']}_seg_{idx}", target_db=target_db)
        if seg["fade_db"] != 0 and seg["fade_s"] > 0:
            clip = apply_fade(clip, seg["fade_db"], seg["fade_s"])
        start_s = cursor / float(SAMPLE_RATE)
        end_s = (cursor + len(clip)) / float(SAMPLE_RATE)
        sound_end_s = start_s + active_end_s(clip)
        seg_info.append({
            "index": idx,
            "speaker": seg["speaker"],
            "voice": v or "default",
            "rel_db": seg["rel_db"],
            "text": seg["text"],
            "start_s": round(start_s, 3),
            "end_s": round(sound_end_s, 3),
            "clip_end_s": round(end_s, 3),
        })
        combined.extend(clip)
        cursor += len(clip)
        if seg["pause_after"] > 0:
            gap = int(round(seg["pause_after"] * SAMPLE_RATE))
            combined.extend([0.0] * gap)
            cursor += gap

    wav_path = tmp_dir / f"{req['id']}.wav"
    write_wav(wav_path, combined)
    task_sidecar = tmp_dir / f"{req['id']}.task"
    if req.get("task_state"):
        task_sidecar.write_text(req["task_state"] + "\n", encoding="utf-8")
    else:
        task_sidecar.unlink(missing_ok=True)
    notes = [
        f"  {s['end_s']:5.2f} s  [{s['speaker']}:{s['voice']}] {s['text']}"
        for s in seg_info
    ]
    (tmp_dir / f"{req['id']}.txt").write_text("\n".join(notes) + "\n", encoding="utf-8")

    user_segs = [s for s in seg_info if s["speaker"] == "user"]
    user_last_word = user_segs[-1]["end_s"] if user_segs else active_end_s(combined)
    return {
        "id": req["id"],
        "wav": wav_path,
        "voice": primary_voice or "default",
        "segments": seg_info,
        "user_last_word": user_last_word,
        "has_other_after": any(s["speaker"] == "other" for s in seg_info),
    }


# ---------------------------------------------------------------------------
# App bundle staging and on-screen window monitor (CGWindowListCopyWindowInfo)
# ---------------------------------------------------------------------------

def find_app_bundle(root, explicit_app):
    candidates = []
    if explicit_app:
        candidates.append(Path(explicit_app))
    env_app = os.environ.get("WINDWAKE_TEST_APP")
    if env_app:
        candidates.append(Path(env_app))
    candidates.extend([
        root / ".build" / "Windwake.app",
        root / ".build" / "Openfall.app",
        root / ".build" / "debug" / "Windwake.app",
        root / ".build" / "debug" / "Openfall.app",
        root / ".build" / "arm64-apple-macosx" / "debug" / "Windwake.app",
        root / ".build" / "release" / "Windwake.app",
        root / "dist" / "Windwake.app",
        root / "dist" / "Openfall.app",
    ])
    for cand in candidates:
        if (cand / "Contents" / "Resources" / "speech").is_dir():
            return cand.resolve()

    speech_dir = os.environ.get("WINDWAKE_SPEECH_DIR")
    if speech_dir and Path(speech_dir).is_dir():
        return Path(speech_dir).resolve()
    default_speech = root / ".build" / "speech-bundle"
    if default_speech.is_dir():
        return default_speech.resolve()
    return None


def stage_temp_app(source, binary_override, tmp_dir, tag):
    """Prepare a private LSUIElement=true .app inside tmp_dir without modifying source bundles."""
    if not binary_override and (source / "Contents" / "MacOS" / "Openfall").is_file():
        return source

    app_dir = tmp_dir / f"{tag}.app"
    contents = app_dir / "Contents"
    macos = contents / "MacOS"
    resources = contents / "Resources"
    macos.mkdir(parents=True, exist_ok=True)
    resources.mkdir(parents=True, exist_ok=True)

    src_plist = source / "Contents" / "Info.plist"
    dst_plist = contents / "Info.plist"
    if src_plist.is_file():
        shutil.copy2(src_plist, dst_plist)
    else:
        dst_plist.write_text(
            """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Openfall</string>
<key>CFBundleIdentifier</key><string>test.windwake.rooms</string>
<key>CFBundleName</key><string>Windwake</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
""",
            encoding="utf-8",
        )
    subprocess.run(["plutil", "-replace", "LSUIElement", "-bool", "true", str(dst_plist)], check=True)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", "test.windwake.rooms", str(dst_plist)], check=True)

    src_speech = source / "Contents" / "Resources" / "speech"
    if not src_speech.is_dir():
        src_speech = source
    os.symlink(str(src_speech), str(resources / "speech"))

    bin_path = Path(binary_override).resolve() if binary_override else (source / "Contents" / "MacOS" / "Openfall")
    if not bin_path.is_file():
        raise RuntimeError(f"missing Openfall binary at {bin_path}")
    dst_bin = macos / "Openfall"
    shutil.copy2(bin_path, dst_bin)
    os.chmod(dst_bin, 0o755)
    subprocess.run(
        ["codesign", "--force", "--sign", "-", str(app_dir)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return app_dir


def filter_stderr(stderr_text):
    lines = []
    for line in (stderr_text or "").splitlines():
        if "sandbox_extension_issue_file_to_process failed" in line:
            continue
        lines.append(line)
    return "\n".join(lines)


class WindowChecker:
    """Checks CGWindowListCopyWindowInfo for any on-screen window owned by a target PID."""

    def __init__(self):
        self.available = False
        try:
            cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
            cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

            cg.CGWindowListCopyWindowInfo.restype = ctypes.c_void_p
            cg.CGWindowListCopyWindowInfo.argtypes = [ctypes.c_uint32, ctypes.c_uint32]

            cf.CFArrayGetCount.restype = ctypes.c_long
            cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]
            cf.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
            cf.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
            cf.CFDictionaryGetValue.restype = ctypes.c_void_p
            cf.CFDictionaryGetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
            cf.CFNumberGetValue.restype = ctypes.c_bool
            cf.CFNumberGetValue.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
            cf.CFRelease.argtypes = [ctypes.c_void_p]

            owner_key = ctypes.c_void_p.in_dll(cg, "kCGWindowOwnerPID")
            self.cg = cg
            self.cf = cf
            self.owner_key = owner_key
            self.k_onscreen_only = 1
            self.k_number_s32 = 3
            self.available = True
        except Exception:
            self.available = False

    def has_onscreen_window(self, pid):
        if not self.available:
            return False
        arr = self.cg.CGWindowListCopyWindowInfo(self.k_onscreen_only, 0)
        if not arr:
            return False
        try:
            count = self.cf.CFArrayGetCount(arr)
            pid_val = ctypes.c_int32(0)
            for i in range(count):
                d = self.cf.CFArrayGetValueAtIndex(arr, i)
                if not d:
                    continue
                num = self.cf.CFDictionaryGetValue(d, self.owner_key)
                if not num:
                    continue
                if self.cf.CFNumberGetValue(num, self.k_number_s32, ctypes.byref(pid_val)):
                    if pid_val.value == pid:
                        return True
            return False
        finally:
            self.cf.CFRelease(arr)


# ---------------------------------------------------------------------------
# Output parsing (JSON + legacy fallback for older builds like S/ht-old)
# ---------------------------------------------------------------------------

def parse_legacy_output(stdout, room_name, room_db):
    """Parse older LiveSmoke text output that lacks JSON lines."""
    records = []
    cur = None

    def flush():
        nonlocal cur
        if cur is not None:
            records.append(cur)
            cur = None

    for line in stdout.splitlines():
        m = re.match(r"^words end at\s+([0-9.]+)\s*s", line)
        if m:
            flush()
            cur = {
                "file": "",
                "room": room_name,
                "roomDb": room_db,
                "lastWord": float(m.group(1)),
                "phraseEnded": None,
                "phraseEnds": [],
                "finalText": "",
                "finalTexts": [],
                "actions": [],
                "tasks": [],
                "liveTexts": [],
                "statuses": [],
                "notices": [],
                "drafts": [],
                "heldEvents": [],
                "terminalEvents": [],
                "problems": [],
                "message": "",
                "draft": "",
                "showsNotice": False,
                "busyNotice": "",
                "hasFailedAtOnce": False,
                "isStarting": False,
                "stillWaiting": False,
                "waitingReasons": [],
                "listenedUntil": 0.0,
                "elapsedS": 0.0,
                "legacy": True,
            }
            continue
        if cur is None:
            continue
        m = re.match(r"^——\s+(.+)$", line)
        if m:
            cur["file"] = m.group(1).strip()
            continue
        m = re.match(r"^\s*(-?[0-9.]+)\s*s\s+(?:DID|SENT)\s+open\s+(.+)$", line)
        if m:
            cur["actions"].append({"kind": "open", "target": m.group(2).strip(), "at": float(m.group(1))})
            continue
        m = re.match(r"^\s*(-?[0-9.]+)\s*s\s+(?:DID|SENT)\s+search the web:\s*(.+)$", line)
        if m:
            cur["actions"].append({"kind": "search", "target": m.group(2).strip(), "at": float(m.group(1))})
            continue
        m = re.match(r"^\s*(-?[0-9.]+)\s*s\s+(?:DID|SENT)\s+go to\s+(\S+)", line)
        if m:
            cur["actions"].append({"kind": "site", "target": m.group(2).strip(), "at": float(m.group(1))})
            continue
        m = re.match(r"^\s*(-?[0-9.]+)\s*s\s+TASK\s+(.*)$", line)
        if m:
            cur["tasks"].append({"kind": "agent", "goal": m.group(2).strip(), "at": float(m.group(1))})
            continue
        m = re.match(r"^\s*(-?[0-9.]+)\s*s\s+FINAL\s+(.*?)\s+·\s+phrase ended\s+(-?[0-9.]+|-)\s*(?:s)?$", line)
        if m:
            t_final = float(m.group(1))
            txt = "" if m.group(2) == "-" else m.group(2).strip()
            cur["finalText"] = txt
            cur["finalTexts"].append({"text": txt, "at": t_final})
            cur["terminalEvents"].append({"kind": "final", "at": t_final})
            if m.group(3) != "-":
                pe = float(m.group(3))
                cur["phraseEnds"].append(pe)
                if cur["phraseEnded"] is None:
                    cur["phraseEnded"] = pe
            continue
        m = re.match(r"^\s*bar says:\s*(.*?)\s+·\s+draft:\s*(.*?)\s+·", line)
        if m:
            cur["message"] = m.group(1).strip()
            d = m.group(2).strip()
            cur["draft"] = "" if d == "-" else d
            continue

    flush()
    for r in records:
        if r["phraseEnded"] is None:
            r["stillWaiting"] = True
            r["waitingReasons"] = ["noPhraseEnd"]
    return records


def binary_has_hear_wav(exe_path):
    """Return True only when the executable includes the DEBUG-only --hear-wav check."""
    needle = b"--hear-wav"
    overlap = len(needle) - 1
    chunk_size = 1024 * 1024
    try:
        with open(exe_path, "rb") as fh:
            prev = b""
            while True:
                chunk = fh.read(chunk_size)
                if not chunk:
                    return False
                if needle in prev + chunk:
                    return True
                prev = chunk[-overlap:]
    except OSError:
        return False


def stream_room_batch(
    app_path, room_name, room_file, wav_paths, win_checker, whisper_only, tail_s, max_wait_s, on_record=None
):
    exe = app_path / "Contents" / "MacOS" / "Openfall"
    cmd = [str(exe), "--hear-wav"]
    if whisper_only:
        cmd.append("--whisper-only")
    cmd.append(f"--tail={tail_s}")
    cmd.append(f"--max-wait={max_wait_s}")
    kind, db = ROOM_MAP[room_name]
    if kind is not None:
        cmd.append(f"--room={room_file}@{db}")
    cmd.extend(str(p) for p in wav_paths)

    saw_window = False
    stop_poll = threading.Event()
    proc = subprocess.Popen(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1
    )
    stderr_lines = []

    def read_stderr():
        if proc.stderr is None:
            return
        for line in proc.stderr:
            stderr_lines.append(line)

    def poll_windows():
        nonlocal saw_window
        while not stop_poll.is_set():
            if proc.poll() is not None:
                break
            if win_checker.has_onscreen_window(proc.pid):
                saw_window = True
                try:
                    proc.terminate()
                except Exception:
                    pass
                break
            stop_poll.wait(0.2)

    t_err = threading.Thread(target=read_stderr, daemon=True)
    t_win = threading.Thread(target=poll_windows, daemon=True)
    t_err.start()
    t_win.start()

    stdout_lines = []
    records = []
    cold_ms = None
    if proc.stdout is not None:
        for line in proc.stdout:
            stdout_lines.append(line)
            s = line.strip()
            m_cold = re.match(r"^coldMs:\s*([0-9]+)$", s)
            if m_cold:
                cold_ms = int(m_cold.group(1))
                continue
            if s.startswith("{") and s.endswith("}"):
                try:
                    rec = json.loads(s)
                    rec.setdefault("room", room_name)
                    records.append(rec)
                    if on_record is not None:
                        on_record(room_name, rec)
                except json.JSONDecodeError:
                    pass

    proc.wait()
    stop_poll.set()
    t_err.join(timeout=1.0)
    t_win.join(timeout=1.0)
    stdout = "".join(stdout_lines)
    stderr = filter_stderr("".join(stderr_lines))

    if saw_window:
        return {
            "room": room_name,
            "returncode": proc.returncode,
            "skipped": False,
            "window_violation": True,
            "cold_ms": cold_ms,
            "records": [],
            "stdout": stdout,
            "stderr": stderr,
        }

    if proc.returncode == 3 or "SKIPPED:" in stdout:
        reason = next((l for l in stdout.splitlines() if "SKIPPED:" in l), "speech not ready")
        return {
            "room": room_name,
            "returncode": 3,
            "skipped": True,
            "skip_reason": reason,
            "window_violation": False,
            "cold_ms": cold_ms,
            "records": [],
            "stdout": stdout,
            "stderr": stderr,
        }

    if not records:
        records = parse_legacy_output(stdout, room_name, db)
        if on_record is not None:
            for rec in records:
                on_record(room_name, rec)

    return {
        "room": room_name,
        "returncode": proc.returncode,
        "skipped": False,
        "window_violation": False,
        "cold_ms": cold_ms,
        "records": records,
        "stdout": stdout,
        "stderr": stderr,
    }


# ---------------------------------------------------------------------------
# Gate evaluation (Round 2 fair rules)
# ---------------------------------------------------------------------------

def norm_text(s):
    return re.sub(r"\s+", " ", (s or "").strip().lower())


def norm_query(s):
    # Ignore case and punctuation, keep full words so partial queries fail.
    cleaned = re.sub(r"[^\w\s]", " ", (s or "").lower())
    return re.sub(r"\s+", " ", cleaned).strip()


def action_matches(actual, expected):
    if actual.get("kind", "").lower() != expected["kind"]:
        return False
    if expected["kind"] == "open":
        return norm_text(actual.get("target", "")) == norm_text(expected["target"])
    if expected["kind"] == "search":
        return norm_query(actual.get("target", "")) == norm_query(expected["target"])
    if expected["kind"] == "site":
        return norm_text(expected["target"]) in norm_text(actual.get("target", ""))
    return norm_text(actual.get("target", "")) == norm_text(expected["target"])


def compute_quiet_gap(start_t, end_t, statuses, event_times):
    """Longest interval in [start_t, end_t] with no visible status and no new text/action/task."""
    if end_t <= start_t:
        return 0.0
    sorted_statuses = sorted(statuses, key=lambda s: s.get("at", 0.0))
    visible = False
    for s in sorted_statuses:
        if s.get("at", 0.0) <= start_t:
            visible = bool((s.get("message") or "").strip())
        else:
            break

    changes = []
    for s in sorted_statuses:
        t = s.get("at", 0.0)
        if start_t < t < end_t:
            changes.append((t, 0, "status", bool((s.get("message") or "").strip())))
    for t in event_times:
        if start_t < t < end_t:
            changes.append((t, 1, "event", None))
    changes.sort(key=lambda item: (item[0], item[1]))

    prev = start_t
    cur_silent = 0.0
    worst = 0.0
    for t, _, kind, payload in changes:
        dt = t - prev
        if not visible:
            cur_silent += dt
            if cur_silent > worst:
                worst = cur_silent
        else:
            cur_silent = 0.0
        prev = t
        if kind == "status":
            visible = payload
            if visible:
                cur_silent = 0.0
        else:
            cur_silent = 0.0

    dt = end_t - prev
    if not visible:
        cur_silent += dt
        if cur_silent > worst:
            worst = cur_silent
    return round(worst, 3)


def action_limit_for(room_name, req, default_limit):
    limit = req["max_action_override"] if req["max_action_override"] is not None else default_limit
    if room_name == "person-45":
        limit = max(limit, 2.5)
    return limit


def evaluate_case(room_name, req, meta, rec, limits):
    errors = []
    warnings = []
    if rec is None:
        return {
            "room": room_name,
            "request": req["id"],
            "voice": meta["voice"],
            "action_dt": None,
            "end_dt": None,
            "quiet": None,
            "elapsed": 0.0,
            "actions": [],
            "tasks": 0,
            "ok": False,
            "errors": ["no output record from LiveSmoke"],
            "warnings": [],
        }

    actions = rec.get("actions", [])
    tasks = rec.get("tasks", [])
    stops = rec.get("stops", [])
    live_texts = rec.get("liveTexts", [])
    final_texts = rec.get("finalTexts", [])
    terminal_events = rec.get("terminalEvents", [])
    statuses = rec.get("statuses", [])
    notices = rec.get("notices", [])
    drafts = rec.get("drafts", [])
    held_events = rec.get("heldEvents", [])
    segs = meta["segments"]
    user_last_word = meta["user_last_word"]
    user_segs = [s for s in segs if s["speaker"] == "user"]
    # Always measure phrase end from the USER's last word, never the other person's.
    ref_last_word = user_last_word if meta["has_other_after"] else rec.get("lastWord", user_last_word)

    act_limit = action_limit_for(room_name, req, limits["max_action_s"])

    # 1. Check expected actions in order, segment-start bounds, missing, wrong/forbidden, duplicates.
    matched_indices = set()
    matched_action_times = []
    action_dts = []
    search_from = 0
    prev_exp = None
    for exp in req["expect_actions"]:
        found_idx = None
        for idx in range(search_from, len(actions)):
            if idx in matched_indices:
                continue
            if action_matches(actions[idx], exp):
                found_idx = idx
                break
        if found_idx is None:
            earlier_idx = next(
                (i for i in range(search_from) if action_matches(actions[i], exp)),
                None,
            )
            if earlier_idx is not None and prev_exp is not None:
                errors.append(
                    f"out-of-order action {exp['kind']}:{exp['target']} (before {prev_exp['kind']}:{prev_exp['target']})"
                )
            else:
                errors.append(f"missing action {exp['kind']}:{exp['target']}")
            continue
        matched_indices.add(found_idx)
        search_from = found_idx + 1
        prev_exp = exp
        act = actions[found_idx]
        matched_action_times.append(act["at"])
        if exp["seg"] is not None and exp["seg"] < len(segs):
            seg_start = segs[exp["seg"]].get("start_s", 0.0)
            need_s = segs[exp["seg"]]["end_s"]
        else:
            seg_start = segs[0].get("start_s", 0.0) if segs else 0.0
            need_s = ref_last_word
        if act["at"] < seg_start:
            errors.append(
                f"action too early {exp['kind']}:{exp['target']} (at {act['at']:.2f}s < segment start {seg_start:.2f}s)"
            )
        dt = act["at"] - need_s
        action_dts.append(dt)
        if dt > act_limit:
            errors.append(
                f"slow action {exp['kind']}:{exp['target']} ({dt:+.2f}s > {act_limit:.2f}s)"
            )

    for idx, act in enumerate(actions):
        if idx in matched_indices:
            continue
        # For "something" (e.g. Spanish), any action counts as the expected response.
        if req["expect_task"] == "something":
            matched_indices.add(idx)
            matched_action_times.append(act["at"])
            dt = act["at"] - ref_last_word
            action_dts.append(dt)
            continue
        is_dup = any(action_matches(act, exp) for exp in req["expect_actions"])
        if is_dup:
            errors.append(f"repeated action {act.get('kind')}:{act.get('target')} at {act.get('at'):.2f}s")
        else:
            errors.append(f"wrong action {act.get('kind')}:{act.get('target')} at {act.get('at'):.2f}s")

    for forb in req["forbid_actions"]:
        for act in actions:
            if action_matches(act, forb):
                msg = f"forbidden action {forb['kind']}:{forb['target']}"
                if not any(f"wrong action {act.get('kind')}:{act.get('target')}" in e for e in errors):
                    errors.append(msg)
                break

    # 2. Check phrase end latency (measured from USER's last word).
    #    When all expected actions were already sent on time, allow up to 2.0 s for the phrase
    #    to end; keep the tighter 1.2 s limit when the user is still waiting for a result.
    actions_all_on_time = (
        bool(req["expect_actions"])
        and len(matched_action_times) == len(req["expect_actions"])
        and all(dt <= act_limit for dt in action_dts)
    )
    phrase_end_limit = limits["max_phrase_end_s"]
    if actions_all_on_time and phrase_end_limit >= 1.2:
        phrase_end_limit = max(phrase_end_limit, 2.0)

    phrase_ends = rec.get("phraseEnds") or ([] if rec.get("phraseEnded") is None else [rec.get("phraseEnded")])
    end_dt = None
    if len(user_segs) > 1 and len(phrase_ends) >= len(user_segs):
        dts = [phrase_ends[i] - user_segs[i]["end_s"] for i in range(len(user_segs))]
        end_dt = max(dts)
    elif phrase_ends:
        end_dt = phrase_ends[0] - ref_last_word
    else:
        if rec.get("stillWaiting"):
            errors.append(f"phrase never ended (waiting: {','.join(rec.get('waitingReasons', []))})")
        elif req["expect_task"] in ("yes", "something") or req["expect_actions"]:
            errors.append("no phrase end recorded")

    if end_dt is not None and end_dt > phrase_end_limit:
        errors.append(f"slow phrase end ({end_dt:+.2f}s > {phrase_end_limit:.2f}s)")

    # 3. Check tasks and stop/no_stop on a simulated running task.
    complete_tasks = [t for t in tasks if t.get("kind") in ("all", "agent")]
    if req["expect_task"] == "yes":
        if len(tasks) == 0:
            errors.append("expected task was not started")
        elif not complete_tasks:
            errors.append("early task never got its full request")
        else:
            full_dt = complete_tasks[0]["at"] - ref_last_word
            if full_dt > 3.0:
                errors.append(f"slow task full request ({full_dt:+.2f}s > 3.00s)")
    elif req["expect_task"] == "something" and len(tasks) == 0 and len(actions) == 0:
        errors.append("nothing happened (expected an action or a task)")
    elif req["expect_task"] == "stop":
        stop_limit = req["max_action_override"] if req["max_action_override"] is not None else 1.0
        if not stops:
            errors.append("running task was not stopped")
        else:
            stop_dt = stops[0]["at"] - ref_last_word
            action_dts.append(stop_dt)
            if stop_dt > stop_limit:
                errors.append(f"slow stop ({stop_dt:+.2f}s > {stop_limit:.2f}s)")
    elif req["expect_task"] == "no_stop":
        if stops:
            errors.append(f"running task was wrongly stopped at {stops[0]['at']:.2f}s")
    elif req["expect_task"] == "no" and len(tasks) > 0:
        first_goal = tasks[0].get("goal", "")
        if meta["has_other_after"]:
            errors.append(f"unexpected task started (other person present): {first_goal!r}")
        else:
            errors.append(f"unexpected task started: {first_goal!r}")

    # 4. Determine when the user's request resolved.
    #    Quiet and "still waiting" are measured ONLY until resolution; after that, noise fails
    #    only when it produces a real/visible effect (action, task, notice, held request, draft).
    term_times = [e["at"] for e in terminal_events] if terminal_events else [f["at"] for f in final_texts]
    needed_terms = len(user_segs) if len(user_segs) > 1 else 1
    req_parts = []
    req_satisfied = True

    if req["expect_actions"]:
        if len(matched_action_times) == len(req["expect_actions"]):
            req_parts.extend(matched_action_times)
        else:
            req_satisfied = False
    if req["expect_task"] == "yes":
        if complete_tasks:
            req_parts.append(complete_tasks[0]["at"])
        else:
            req_satisfied = False
    if req["expect_task"] == "stop":
        if stops:
            req_parts.append(stops[0]["at"])
        else:
            req_satisfied = False
    if req["expect_task"] == "something":
        if matched_action_times or tasks:
            cand = []
            if matched_action_times:
                cand.append(min(matched_action_times))
            if tasks:
                cand.append(tasks[0]["at"])
            req_parts.append(min(cand))
        else:
            req_satisfied = False

    # For voice_stop, once the task was stopped, the request is resolved at the stop itself;
    # lingering transcription after the stop is not a fault.
    if req["expect_task"] == "stop" and stops:
        pass
    elif len(term_times) >= needed_terms:
        req_parts.append(term_times[needed_terms - 1])
    elif req_satisfied and term_times:
        req_parts.append(term_times[0])
    else:
        req_satisfied = False

    listened_until = rec.get("listenedUntil") or max(
        [ref_last_word] + term_times + [a["at"] for a in actions] + [t["at"] for t in tasks]
    )
    resolved_at = max(req_parts) if (req_satisfied and req_parts) else listened_until

    # Quiet: time with NO visible status and NO new text/action/task, before resolution.
    event_times = (
        [a["at"] for a in actions]
        + [t["at"] for t in tasks]
        + [l["at"] for l in live_texts]
        + [f["at"] for f in final_texts]
    )
    quiet = compute_quiet_gap(ref_last_word, resolved_at, statuses, event_times)
    if quiet > limits["max_quiet_s"]:
        errors.append(f"waited {quiet:.2f}s without visible status or text (> {limits['max_quiet_s']:.2f}s)")

    # Still waiting only counts if the request itself did NOT resolve.
    if not req_satisfied and rec.get("stillWaiting") and not any("phrase never ended" in e for e in errors):
        errors.append(f"still waiting on request ({','.join(rec.get('waitingReasons', []))})")

    # 5. Post-resolution real/visible effects from noise or late glitches.
    def is_allowed_running_notice(msg):
        if req["expect_task"] != "no_stop":
            return False
        text = (msg or "").strip()
        m = re.match(r"^(?:redirecting|saved while task runs):\s*(.+)$", text, re.IGNORECASE)
        if not m:
            return False
        body = m.group(1).strip().strip("“”\"'")
        user_words = set(norm_query(" ".join(s.get("text", "") for s in user_segs)).split())
        body_words = [w for w in norm_query(body).split() if len(w) > 1]
        if not user_words or not body_words:
            return False
        overlap = sum(1 for w in body_words if w in user_words)
        return overlap >= max(1, (len(body_words) + 1) // 2)

    if req_satisfied:
        # Actions/tasks after resolution were already flagged above if wrong/repeated/unexpected.
        for n in notices:
            nt = n.get("at", 0.0)
            if nt > resolved_at and not is_allowed_running_notice(n.get("message", "")):
                errors.append(f"notice after resolution ({n.get('kind')}): {n.get('message')!r} at {nt:.2f}s")
                break
        else:
            # Also catch legacy-style final notice with no timestamped notice list.
            fallback_msg = rec.get("busyNotice") or rec.get("message") or ""
            if (
                not notices
                and (rec.get("showsNotice") or rec.get("busyNotice") or rec.get("hasFailedAtOnce"))
                and not is_allowed_running_notice(fallback_msg)
            ):
                errors.append(f"notice after resolution: {fallback_msg!r}")

        for d in drafts:
            dt_t = d.get("at", 0.0)
            dtxt = (d.get("text") or "").strip()
            if dt_t > resolved_at and dtxt:
                errors.append(f"draft text after resolution: {dtxt!r} at {dt_t:.2f}s")
                break
        else:
            if (rec.get("draft") or "").strip():
                errors.append(f"draft text left after resolution: {rec.get('draft')!r}")

        # Plain chatter may be held silently (no message, notice, drawer, or draft). Fail only
        # when the held item is visible to the user (actions/tasks are already checked above).
        def hold_is_visible(ht):
            if any(n.get("at", 0.0) >= ht for n in notices):
                return True
            if any((d.get("text") or "").strip() for d in drafts if d.get("at", 0.0) >= ht):
                return True
            for s in statuses:
                if s.get("at", 0.0) < ht:
                    continue
                if "rawMessage" in s:
                    if (s.get("rawMessage") or "").strip():
                        return True
                    if s.get("drawer") not in (None, "", "none"):
                        return True
                elif (s.get("message") or "").strip():
                    return True
            return False

        for h in held_events:
            ht = h.get("at", 0.0)
            if ht > resolved_at and hold_is_visible(ht):
                errors.append(f"held request after resolution: {h.get('text', '')!r} at {ht:.2f}s")
                break
        else:
            if rec.get("isStarting") and (
                rec.get("drawer") not in (None, "", "none")
                or rec.get("showsNotice")
                or bool((rec.get("busyNotice") or "").strip())
                or bool((rec.get("draft") or "").strip())
            ):
                errors.append("request still held after resolution")

    def is_slow_only_error(msg):
        return msg.startswith(("slow action ", "slow phrase end ", "slow stop ", "slow task full request ", "waited "))

    known_limit = False
    slow_only = bool(errors) and all(is_slow_only_error(e) for e in errors)
    if room_name == "person-45" and slow_only:
        known_limit = True
        warnings = [f"slow, known limit: {e}" for e in errors] + warnings
        errors = []

    if rec.get("legacy"):
        warnings.append("legacy output")

    return {
        "room": room_name,
        "slow_only": slow_only,
        "request": req["id"],
        "voice": meta["voice"],
        "action_dt": max(action_dts) if action_dts else None,
        "end_dt": end_dt,
        "quiet": quiet,
        "elapsed": rec.get("elapsedS") or 0.0,
        "actions": [f"{a.get('kind')}:{a.get('target')}" for a in actions],
        "tasks": len(tasks),
        "ok": len(errors) == 0,
        "known_limit": known_limit,
        "errors": errors,
        "warnings": warnings,
        "finalText": rec.get("finalText", ""),
    }


def fmt_dt(v):
    return "-" if v is None else f"{v:+.2f}s"


def fmt_s(v):
    return "-" if v is None else f"{v:.2f}s"


def print_tables(results):
    print("")
    print(f"{'ROOM':<11} {'REQUEST':<19} {'VOICE':<9} {'ACTION':>8} {'END':>8} {'QUIET':>7} {'TIME':>6} {'TASK':>4}  {'STATUS'}")
    print("-" * 96)
    for r in results:
        status = "SLOW" if r.get("known_limit") else ("PASS" if r["ok"] else "FAIL")
        note = "; ".join(r["errors"] + r["warnings"])
        extra = f"  {note}" if note else ""
        print(
            f"{r['room']:<11} {r['request']:<19} {r['voice'][:9]:<9} "
            f"{fmt_dt(r['action_dt']):>8} {fmt_dt(r['end_dt']):>8} {fmt_s(r['quiet']):>7} "
            f"{fmt_s(r['elapsed']):>6} {r['tasks']:>4}  {status}{extra}"
        )

    print("")
    print(f"{'ROOM':<11} {'N':>3} {'PASS':>4} {'FAIL':>4} {'ACT_MED':>8} {'ACT_MAX':>8} {'END_MED':>8} {'END_MAX':>8} {'QUIET_MAX':>9}")
    print("-" * 74)
    seen_rooms = []
    for r in results:
        if r["room"] not in seen_rooms:
            seen_rooms.append(r["room"])
    for room in seen_rooms:
        rows = [r for r in results if r["room"] == room]
        passed = sum(1 for r in rows if r["ok"])
        failed = len(rows) - passed
        acts = [r["action_dt"] for r in rows if r["action_dt"] is not None]
        ends = [r["end_dt"] for r in rows if r["end_dt"] is not None]
        quie = [r["quiet"] for r in rows if r["quiet"] is not None]
        act_med = fmt_dt(statistics.median(acts)) if acts else "-"
        act_max = fmt_dt(max(acts)) if acts else "-"
        end_med = fmt_dt(statistics.median(ends)) if ends else "-"
        end_max = fmt_dt(max(ends)) if ends else "-"
        q_max = fmt_s(max(quie)) if quie else "-"
        print(
            f"{room:<11} {len(rows):>3} {passed:>4} {failed:>4} "
            f"{act_med:>8} {act_max:>8} {end_med:>8} {end_max:>8} {q_max:>9}"
        )

    slowest = sorted(results, key=lambda r: r.get("elapsed") or 0.0, reverse=True)[:5]
    if slowest and (slowest[0].get("elapsed") or 0.0) > 0:
        print("\nSlowest cases:")
        for r in slowest:
            print(f"  {r['room']}/{r['request']}: {r['elapsed']:.2f}s (action {fmt_dt(r['action_dt'])}, end {fmt_dt(r['end_dt'])})")


# ---------------------------------------------------------------------------
# Self-test for Round 2 gate rules (no audio/model needed)
# ---------------------------------------------------------------------------

def run_self_test():
    def base_req(rid="t", expect_actions=None, expect_task="no", max_action_override=None, has_other=False):
        segs = [{"index": 0, "speaker": "user", "end_s": 1.0}]
        if has_other:
            segs.append({"index": 1, "speaker": "other", "end_s": 4.0})
        return (
            {
                "id": rid,
                "expect_actions": expect_actions or [],
                "forbid_actions": [],
                "expect_task": expect_task,
                "max_action_override": max_action_override,
            },
            {"voice": "test", "segments": segs, "user_last_word": 1.0, "has_other_after": has_other},
        )

    def base_rec(**kw):
        rec = {
            "lastWord": 1.0,
            "phraseEnds": [1.5],
            "actions": [],
            "tasks": [],
            "liveTexts": [{"text": "Open Notes", "at": 1.1}],
            "finalTexts": [{"text": "Open Notes", "at": 2.0}],
            "terminalEvents": [{"kind": "final", "at": 2.0}],
            "statuses": [{"message": "", "at": 0.0}],
            "notices": [],
            "drafts": [],
            "heldEvents": [],
            "stillWaiting": False,
            "waitingReasons": [],
            "listenedUntil": 4.0,
            "elapsedS": 4.0,
            "draft": "",
            "showsNotice": False,
            "busyNotice": "",
            "hasFailedAtOnce": False,
            "isStarting": False,
        }
        rec.update(kw)
        return rec

    limits = {"max_action_s": 0.5, "max_phrase_end_s": 1.2, "max_quiet_s": 2.0}
    checks = []

    # 1. Post-resolution quiet typing noise (no visible effect) should PASS.
    req, meta = base_req(expect_actions=[{"kind": "open", "target": "Notes", "seg": None}])
    rec = base_rec(actions=[{"kind": "open", "target": "Notes", "at": 1.3}], stillWaiting=True, waitingReasons=["speaking"])
    r = evaluate_case("office-42", req, meta, rec, limits)
    checks.append(("post-resolution harmless noise passes", r["ok"], r["errors"]))

    # 2. Post-resolution notice ("Not sure you meant me.") must FAIL.
    rec_notice = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        notices=[{"kind": "message", "message": "Not sure you meant me.", "at": 3.1}],
    )
    r = evaluate_case("office-42", req, meta, rec_notice, limits)
    checks.append(("post-resolution notice fails", (not r["ok"]) and any("notice" in e for e in r["errors"]), r["errors"]))

    # 3. Post-resolution draft text must FAIL.
    rec_draft = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        drafts=[{"text": "Kekse", "at": 3.2}],
        draft="Kekse",
    )
    r = evaluate_case("office-42", req, meta, rec_draft, limits)
    checks.append(("post-resolution draft fails", (not r["ok"]) and any("draft" in e for e in r["errors"]), r["errors"]))

    # 4. Visible status the whole time is NOT silence -> PASS; empty status > 2s -> FAIL.
    rec_status = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        finalTexts=[{"text": "Open Notes", "at": 3.8}],
        terminalEvents=[{"kind": "final", "at": 3.8}],
        statuses=[{"message": "", "at": 0.0}, {"message": "Opening…", "at": 1.2}],
    )
    r = evaluate_case("silent", req, meta, rec_status, limits)
    checks.append(("visible status not counted as quiet", r["ok"] and r["quiet"] < 0.5, r["errors"]))

    rec_blank = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        finalTexts=[{"text": "Open Notes", "at": 3.8}],
        terminalEvents=[{"kind": "final", "at": 3.8}],
        statuses=[{"message": "", "at": 0.0}],
    )
    r = evaluate_case("silent", req, meta, rec_blank, limits)
    checks.append(("blank status > 2s fails quiet", (not r["ok"]) and any("without visible status" in e for e in r["errors"]), r["errors"]))

    # 5. person-45 allows +2.1s, fails +2.7s, and still fails wrong action.
    rec_p_ok = base_rec(actions=[{"kind": "open", "target": "Notes", "at": 3.1}], finalTexts=[{"text": "Open Notes", "at": 3.1}], terminalEvents=[{"kind": "final", "at": 3.1}], statuses=[{"message": "Working…", "at": 1.1}])
    r = evaluate_case("person-45", req, meta, rec_p_ok, limits)
    checks.append(("person-45 +2.1s passes", r["ok"], r["errors"]))
    rec_p_slow = base_rec(actions=[{"kind": "open", "target": "Notes", "at": 3.7}], finalTexts=[{"text": "Open Notes", "at": 3.7}], terminalEvents=[{"kind": "final", "at": 3.7}], statuses=[{"message": "Working…", "at": 1.1}])
    r = evaluate_case("person-45", req, meta, rec_p_slow, limits)
    checks.append(("person-45 +2.7s is slow known limit", r["ok"] and r["known_limit"] and any("slow action" in w for w in r["warnings"]), (r["errors"], r["warnings"])))
    rec_p_wrong = base_rec(actions=[{"kind": "open", "target": "Notes", "at": 1.3}, {"kind": "open", "target": "Calculator", "at": 2.0}])
    r = evaluate_case("person-45", req, meta, rec_p_wrong, limits)
    checks.append(("person-45 wrong action fails", (not r["ok"]) and any("wrong action" in e for e in r["errors"]), r["errors"]))

    # 6. web_search allows 1.8s, requires whole query ignoring case/punctuation, fails partial/wrong query.
    wreq, wmeta = base_req("web_search", expect_actions=[{"kind": "search", "target": "sourdough bread", "seg": None}], max_action_override=2.0)
    rec_w_ok = base_rec(actions=[{"kind": "search", "target": "Sourdough, bread!", "at": 2.8}], finalTexts=[{"text": "search", "at": 2.8}], terminalEvents=[{"kind": "final", "at": 2.8}], statuses=[{"message": "Searching…", "at": 1.2}])
    r = evaluate_case("silent", wreq, wmeta, rec_w_ok, limits)
    checks.append(("web_search whole query +1.8s passes", r["ok"], r["errors"]))
    rec_w_part = base_rec(actions=[{"kind": "search", "target": "sourdough", "at": 1.4}])
    r = evaluate_case("silent", wreq, wmeta, rec_w_part, limits)
    checks.append(("web_search partial query fails", (not r["ok"]) and any("missing action" in e for e in r["errors"]), r["errors"]))
    rec_w_bad = base_rec(actions=[{"kind": "search", "target": "salvador bread", "at": 1.4}])
    r = evaluate_case("silent", wreq, wmeta, rec_w_bad, limits)
    checks.append(("web_search wrong query fails", (not r["ok"]) and any("wrong action" in e for e in r["errors"]), r["errors"]))

    # 7. Phrase end measured from USER's last word (1.0s), not other person's (4.0s).
    creq, cmeta = base_req("cmd_then_chatter", expect_actions=[{"kind": "open", "target": "Notes", "seg": 0}], has_other=True)
    rec_c = base_rec(lastWord=4.0, phraseEnds=[1.5], actions=[{"kind": "open", "target": "Notes", "at": 1.3}])
    r = evaluate_case("silent", creq, cmeta, rec_c, limits)
    checks.append(("phrase end from user last word", r["ok"] and abs(r["end_dt"] - 0.5) < 0.01, r["errors"]))

    # 8. Spanish "something" passes on action or task, fails when nothing happens.
    sreq, smeta = base_req("spanish_calc", expect_task="something")
    r_ok = evaluate_case("silent", sreq, smeta, base_rec(tasks=[{"kind": "agent", "goal": "Abre", "at": 1.8}]), limits)
    r_bad = evaluate_case("silent", sreq, smeta, base_rec(), limits)
    checks.append(("spanish_calc task passes / empty fails", r_ok["ok"] and not r_bad["ok"], (r_ok["errors"], r_bad["errors"])))

    # 9. Phrase end up to 2.0s allowed when all expected actions were on time; 1.2s when user waits.
    rec_pe_ok = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        phraseEnds=[2.7],
        finalTexts=[{"text": "Open Notes", "at": 2.9}],
        terminalEvents=[{"kind": "final", "at": 2.9}],
    )
    r = evaluate_case("silent", req, meta, rec_pe_ok, limits)
    checks.append(("phrase end +1.7s with on-time action passes", r["ok"], r["errors"]))

    rec_pe_slow = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        phraseEnds=[3.3],
        finalTexts=[{"text": "Open Notes", "at": 3.5}],
        terminalEvents=[{"kind": "final", "at": 3.5}],
    )
    r = evaluate_case("silent", req, meta, rec_pe_slow, limits)
    checks.append(("phrase end +2.3s with on-time action fails", (not r["ok"]) and any("slow phrase end" in e for e in r["errors"]), r["errors"]))

    treq, tmeta = base_req("task_request", expect_task="yes")
    rec_t_pe = base_rec(
        tasks=[{"kind": "agent", "goal": "Compare", "at": 1.4}],
        phraseEnds=[2.7],
        finalTexts=[{"text": "Compare", "at": 2.9}],
        terminalEvents=[{"kind": "final", "at": 2.9}],
    )
    r = evaluate_case("silent", treq, tmeta, rec_t_pe, limits)
    checks.append(("phrase end +1.7s without expected action fails", (not r["ok"]) and any("slow phrase end" in e for e in r["errors"]), r["errors"]))

    # 10. Silent held chatter passes; visible held chatter fails.
    rec_hold_silent = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        heldEvents=[{"at": 3.0, "text": "The meeting"}],
        statuses=[{"at": 0.0, "rawMessage": "", "drawer": "none", "message": ""}],
        isStarting=True,
        drawer="none",
    )
    r = evaluate_case("silent", req, meta, rec_hold_silent, limits)
    checks.append(("silent held chatter passes", r["ok"], r["errors"]))

    rec_hold_visible = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 1.3}],
        heldEvents=[{"at": 3.0, "text": "The meeting"}],
        statuses=[
            {"at": 0.0, "rawMessage": "", "drawer": "none", "message": ""},
            {"at": 3.0, "rawMessage": "", "drawer": "compose", "message": ""},
        ],
        isStarting=True,
        drawer="compose",
    )
    r = evaluate_case("silent", req, meta, rec_hold_visible, limits)
    checks.append(("visible held chatter fails", (not r["ok"]) and any("held request" in e for e in r["errors"]), r["errors"]))

    # 11. Expected actions must be in order and not before their own segment starts.
    oreq, ometa = base_req(
        "two_steps",
        expect_actions=[
            {"kind": "open", "target": "Notes", "seg": 0},
            {"kind": "site", "target": "wikipedia.org", "seg": 1},
        ],
    )
    ometa["segments"] = [
        {"index": 0, "speaker": "user", "start_s": 0.0, "end_s": 1.0},
        {"index": 1, "speaker": "user", "start_s": 2.0, "end_s": 3.0},
    ]
    rec_ooo = base_rec(
        actions=[
            {"kind": "site", "target": "https://en.wikipedia.org/", "at": 2.2},
            {"kind": "open", "target": "Notes", "at": 2.5},
        ],
        phraseEnds=[1.4, 3.4],
        finalTexts=[{"text": "Open Notes", "at": 1.8}, {"text": "go", "at": 3.8}],
        terminalEvents=[{"kind": "final", "at": 1.8}, {"kind": "final", "at": 3.8}],
    )
    r = evaluate_case("silent", oreq, ometa, rec_ooo, limits)
    checks.append(("out-of-order actions fail", (not r["ok"]) and any("out-of-order" in e for e in r["errors"]), r["errors"]))

    rec_early = base_rec(
        actions=[
            {"kind": "open", "target": "Notes", "at": 0.9},
            {"kind": "site", "target": "https://en.wikipedia.org/", "at": 1.5},
        ],
        phraseEnds=[1.4, 3.4],
        finalTexts=[{"text": "Open Notes", "at": 1.8}, {"text": "go", "at": 3.8}],
        terminalEvents=[{"kind": "final", "at": 1.8}, {"kind": "final", "at": 3.8}],
    )
    r = evaluate_case("silent", oreq, ometa, rec_early, limits)
    checks.append(("action before segment start fails", (not r["ok"]) and any("action too early" in e for e in r["errors"]), r["errors"]))

    # 12. Running-task cases: cancel_meeting (no_stop) and voice_stop (stop <= 1.0s).
    cm_req, cm_meta = base_req("cancel_meeting", expect_task="no_stop")
    cm_meta["segments"] = [{"index": 0, "speaker": "user", "start_s": 0.0, "end_s": 1.0, "text": "Cancel my three o'clock meeting"}]
    r_cm_ok = evaluate_case("silent", cm_req, cm_meta, base_rec(stops=[]), limits)
    r_cm_redirect = evaluate_case(
        "silent",
        cm_req,
        cm_meta,
        base_rec(
            stops=[],
            notices=[{"kind": "busyNotice", "message": "Redirecting: “Cancel my three o'clock meeting.”", "at": 2.4}],
        ),
        limits,
    )
    r_cm_saved = evaluate_case(
        "silent",
        cm_req,
        cm_meta,
        base_rec(
            stops=[],
            notices=[{"kind": "busyNotice", "message": "Saved while task runs: “Cancel my three o'clock meeting.”", "at": 2.4}],
        ),
        limits,
    )
    r_cm_noise = evaluate_case(
        "silent",
        cm_req,
        cm_meta,
        base_rec(
            stops=[],
            notices=[{"kind": "busyNotice", "message": "Saved while task runs: “Kekse.”", "at": 2.4}],
        ),
        limits,
    )
    r_cm_bad = evaluate_case("silent", cm_req, cm_meta, base_rec(stops=[{"at": 1.4}]), limits)
    checks.append((
        "cancel_meeting allows own Redirecting/Saved, rejects noise & stop",
        r_cm_ok["ok"] and r_cm_redirect["ok"] and r_cm_saved["ok"] and (not r_cm_noise["ok"]) and (not r_cm_bad["ok"]),
        (r_cm_ok["errors"], r_cm_redirect["errors"], r_cm_saved["errors"], r_cm_noise["errors"], r_cm_bad["errors"]),
    ))

    # paused_sentence still fails on "Saved while task runs: ...".
    ps_req, ps_meta = base_req("paused_sentence", expect_task="yes")
    ps_meta["segments"] = [{"index": 0, "speaker": "user", "start_s": 0.0, "end_s": 1.0, "text": "Compare train tickets"}]
    r_ps_bad = evaluate_case(
        "fan-38",
        ps_req,
        ps_meta,
        base_rec(
            tasks=[{"kind": "agent", "goal": "Compare train tickets", "at": 1.5}],
            notices=[{"kind": "busyNotice", "message": "Saved while task runs: “Till next Friday.”", "at": 2.8}],
        ),
        limits,
    )
    checks.append(("paused_sentence still fails Saved notice", (not r_ps_bad["ok"]) and any("notice" in e for e in r_ps_bad["errors"]), r_ps_bad["errors"]))

    vs_req, vs_meta = base_req("voice_stop", expect_task="stop", max_action_override=1.0)
    r_vs_ok = evaluate_case("silent", vs_req, vs_meta, base_rec(stops=[{"at": 1.6}]), limits)
    r_vs_linger = evaluate_case(
        "silent",
        vs_req,
        vs_meta,
        base_rec(
            stops=[{"at": 1.6}],
            finalTexts=[],
            terminalEvents=[],
            stillWaiting=True,
            waitingReasons=["transcribing", "takingWords"],
        ),
        limits,
    )
    r_vs_slow = evaluate_case("silent", vs_req, vs_meta, base_rec(stops=[{"at": 2.4}]), limits)
    r_vs_miss = evaluate_case("silent", vs_req, vs_meta, base_rec(stops=[]), limits)
    checks.append((
        "voice_stop <=1s (even lingering) passes / slow & missing fail",
        r_vs_ok["ok"] and r_vs_linger["ok"] and (not r_vs_slow["ok"]) and any("slow stop" in e for e in r_vs_slow["errors"]) and (not r_vs_miss["ok"]) and any("not stopped" in e for e in r_vs_miss["errors"]),
        (r_vs_ok["errors"], r_vs_linger["errors"], r_vs_slow["errors"], r_vs_miss["errors"]),
    ))

    # person-45 purely slow results are marked "slow, known limit" and do not fail;
    # wrong/missing/missed-stop/unexpected-task results still fail there.
    rec_p45_slow = base_rec(
        actions=[{"kind": "open", "target": "Notes", "at": 3.7}],
        phraseEnds=[2.9],
        finalTexts=[{"text": "Open Notes", "at": 3.7}],
        terminalEvents=[{"kind": "final", "at": 3.7}],
        statuses=[{"message": "Working…", "at": 1.1}],
    )
    r_p45_slow = evaluate_case("person-45", req, meta, rec_p45_slow, limits)
    r_p45_wrong = evaluate_case(
        "person-45",
        req,
        meta,
        base_rec(actions=[{"kind": "open", "target": "Notes", "at": 3.7}, {"kind": "open", "target": "Calculator", "at": 3.8}], statuses=[{"message": "Working…", "at": 1.1}]),
        limits,
    )
    r_p45_miss = evaluate_case("person-45", req, meta, base_rec(actions=[]), limits)
    r_p45_stop = evaluate_case("person-45", vs_req, vs_meta, base_rec(stops=[]), limits)
    r_p45_task = evaluate_case("person-45", req, meta, base_rec(actions=[{"kind": "open", "target": "Notes", "at": 1.3}], tasks=[{"kind": "agent", "goal": "chatter", "at": 2.0}]), limits)
    checks.append((
        "person-45 slow-only is known limit / real faults still fail",
        r_p45_slow["ok"] and r_p45_slow["known_limit"] and any("slow, known limit" in w for w in r_p45_slow["warnings"])
        and (not r_p45_wrong["ok"]) and (not r_p45_miss["ok"]) and (not r_p45_stop["ok"]) and (not r_p45_task["ok"]),
        (r_p45_slow, r_p45_wrong["errors"], r_p45_miss["errors"], r_p45_stop["errors"], r_p45_task["errors"]),
    ))

    # 13. requests.tsv includes correction in babble-45, music-45, and fan-45 (normal set).
    table_path = Path(__file__).resolve().parent.parent / "Tests" / "SpeechTests" / "rooms" / "requests.tsv"
    if table_path.is_file():
        loaded = {r["id"]: r for r in load_requests(table_path)}
        corr_rooms = set(loaded.get("correction", {}).get("rooms", []))
        needed = {"babble-45", "music-45", "fan-45"}
        checks.append(("correction in babble-45/music-45/fan-45", needed.issubset(corr_rooms), sorted(corr_rooms)))

    # 14. Early task must receive its full request ("all") or normal task ("agent") within 3s.
    et_req, et_meta = base_req("task_request", expect_task="yes")
    r_et_only_early = evaluate_case(
        "silent", et_req, et_meta, base_rec(tasks=[{"kind": "early", "goal": "Compare", "at": 1.4}]), limits
    )
    r_et_more = evaluate_case(
        "silent",
        et_req,
        et_meta,
        base_rec(tasks=[{"kind": "early", "goal": "Compare", "at": 1.4}, {"kind": "more", "goal": "Compare train", "at": 1.8}]),
        limits,
    )
    r_et_all_ok = evaluate_case(
        "silent",
        et_req,
        et_meta,
        base_rec(tasks=[{"kind": "early", "goal": "Compare", "at": 1.4}, {"kind": "all", "goal": "Compare train tickets", "at": 3.2}], finalTexts=[{"text": "Compare train tickets", "at": 3.2}], terminalEvents=[{"kind": "final", "at": 3.2}], statuses=[{"message": "Working…", "at": 1.4}]),
        limits,
    )
    r_et_all_slow = evaluate_case(
        "silent",
        et_req,
        et_meta,
        base_rec(tasks=[{"kind": "early", "goal": "Compare", "at": 1.4}, {"kind": "all", "goal": "Compare train tickets", "at": 4.4}], finalTexts=[{"text": "Compare train tickets", "at": 4.4}], terminalEvents=[{"kind": "final", "at": 4.4}], statuses=[{"message": "Working…", "at": 1.4}]),
        limits,
    )
    r_et_p45_slow = evaluate_case(
        "person-45",
        et_req,
        et_meta,
        base_rec(tasks=[{"kind": "early", "goal": "Compare", "at": 1.4}, {"kind": "all", "goal": "Compare train tickets", "at": 4.4}], finalTexts=[{"text": "Compare train tickets", "at": 4.4}], terminalEvents=[{"kind": "final", "at": 4.4}], statuses=[{"message": "Working…", "at": 1.4}]),
        limits,
    )
    r_et_p45_never = evaluate_case(
        "person-45", et_req, et_meta, base_rec(tasks=[{"kind": "early", "goal": "Compare", "at": 1.4}]), limits
    )
    checks.append((
        "early task requires full request <=3s (p45 slow=known limit)",
        (not r_et_only_early["ok"]) and any("early task never got its full request" in e for e in r_et_only_early["errors"])
        and (not r_et_more["ok"]) and any("early task never got its full request" in e for e in r_et_more["errors"])
        and r_et_all_ok["ok"]
        and (not r_et_all_slow["ok"]) and any("slow task full request" in e for e in r_et_all_slow["errors"])
        and r_et_p45_slow["ok"] and r_et_p45_slow["known_limit"]
        and (not r_et_p45_never["ok"]) and any("early task never got its full request" in e for e in r_et_p45_never["errors"]),
        (r_et_only_early["errors"], r_et_more["errors"], r_et_all_ok["errors"], r_et_all_slow["errors"], r_et_p45_slow["warnings"], r_et_p45_never["errors"]),
    ))

    # 15. Release binary without --hear-wav is detected statically before launch.
    with tempfile.TemporaryDirectory(prefix="windwake-bincheck-") as td:
        fake_rel = Path(td) / "Openfall-release"
        fake_dbg = Path(td) / "Openfall-debug"
        fake_rel.write_bytes(b"\x00" * 1024 + b"Openfall")
        fake_dbg.write_bytes(b"\x00" * 1024 + b"--hear-wav" + b"\x00" * 64)
        checks.append((
            "binary_has_hear_wav detects release vs debug",
            (not binary_has_hear_wav(fake_rel)) and binary_has_hear_wav(fake_dbg),
            (binary_has_hear_wav(fake_rel), binary_has_hear_wav(fake_dbg)),
        ))

    failed = 0
    for name, ok, info in checks:
        print(f"{'PASS' if ok else 'FAIL'}  {name}" + ("" if ok else f"  ({info})"))
        if not ok:
            failed += 1
    return 0 if failed == 0 else 1


def main():
    parser = argparse.ArgumentParser(description="Windwake noisy-room voice release gate")
    parser.add_argument("--repo-root", required=True)
    parser.add_argument("--requests", required=True)
    parser.add_argument("--quick", action="store_true")
    parser.add_argument("--all", action="store_true", help="Run every request in every room")
    parser.add_argument("--only", nargs=2, metavar=("ROOM", "REQUEST"))
    parser.add_argument("--app", help="App bundle with Contents/Resources/speech")
    parser.add_argument("--binary", help="Override Openfall binary staged into a temp .app")
    parser.add_argument("--whisper-only", action="store_true")
    parser.add_argument("--workers", type=int, default=2)
    parser.add_argument("--repeat", type=int, default=1, help="Repeat selected cases N times and report flaky ones")
    parser.add_argument("--tail-s", type=float, default=2.0)
    parser.add_argument("--max-wait-s", type=float, default=8.0)
    parser.add_argument("--max-action-s", type=float, default=0.5)
    parser.add_argument("--max-phrase-end-s", type=float, default=1.2)
    parser.add_argument("--max-quiet-s", type=float, default=2.0)
    parser.add_argument("--self-test", action="store_true", help="Verify gate rules without running audio")
    parser.add_argument("--keep-tmp", action="store_true")
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    root = Path(args.repo_root).resolve()
    source = find_app_bundle(root, args.app)
    if source is None:
        print("SKIPPED: no app bundle with Contents/Resources/speech found (set WINDWAKE_TEST_APP or build with scripts/build-app.sh)")
        return 3

    for tool in ("say", "afconvert", "plutil"):
        if shutil.which(tool) is None:
            print(f"SKIPPED: required macOS tool '{tool}' not available")
            return 3

    requests = load_requests(args.requests)
    req_map = {r["id"]: r for r in requests}

    plan = {}
    if args.only:
        room, req_id = args.only
        if room not in ROOM_MAP:
            print(f"FAIL unknown room '{room}'. Known: {', '.join(ROOM_MAP.keys())}", file=sys.stderr)
            return 2
        if req_id not in req_map:
            print(f"FAIL unknown request '{req_id}'. Known: {', '.join(req_map.keys())}", file=sys.stderr)
            return 2
        plan[room] = [req_map[req_id]]
    else:
        for req in requests:
            if args.all:
                target_rooms = [r[0] for r in ALL_ROOMS]
            elif args.quick:
                target_rooms = req["quick_rooms"]
            else:
                target_rooms = req["rooms"]
            for room in target_rooms:
                if room not in ROOM_MAP:
                    continue
                plan.setdefault(room, []).append(req)

    if not plan:
        print("FAIL no test cases selected", file=sys.stderr)
        return 2

    tmp_dir = Path(tempfile.mkdtemp(prefix="windwake-rooms-"))
    t0 = time.monotonic()
    try:
        voices = pick_voices()
        print(
            f"voices: us={voices['us']} gb={voices['gb']} in={voices['in']} es={voices['es'] or 'none'} | "
            f"rooms={len(plan)} cases={sum(len(v) for v in plan.values())} workers={max(1, min(2, args.workers))}"
        )

        app_path = stage_temp_app(source, args.binary, tmp_dir, "RoomsTest")
        print(f"app: {app_path}")
        exe_path = app_path / "Contents" / "MacOS" / "Openfall"
        if not binary_has_hear_wav(exe_path):
            print(f"SKIPPED: binary at {exe_path} has no --hear-wav support (DEBUG build required)")
            return 3

        needed_room_kinds = {ROOM_MAP[r][0] for r in plan if ROOM_MAP[r][0] is not None}
        room_files = generate_rooms(tmp_dir, voices) if needed_room_kinds else {}

        needed_reqs = {}
        skipped_cases = []
        for room in list(plan.keys()):
            kept = []
            for req in plan[room]:
                if req["id"] not in needed_reqs:
                    meta = build_request_wav(req, voices, tmp_dir)
                    needed_reqs[req["id"]] = meta
                if needed_reqs[req["id"]] is None:
                    skipped_cases.append(f"{room}/{req['id']} (no {req['voice_role']} voice installed)")
                    continue
                kept.append(req)
            if kept:
                plan[room] = kept
            else:
                del plan[room]

        for sc in skipped_cases:
            print(f"SKIPPED: {sc}")

        if not plan:
            print("SKIPPED: all selected cases were skipped")
            return 3

        win_checker = WindowChecker()
        if not win_checker.available:
            print("warning: CGWindowListCopyWindowInfo unavailable; cannot verify zero windows", file=sys.stderr)

        limits = {
            "max_action_s": args.max_action_s,
            "max_phrase_end_s": args.max_phrase_end_s,
            "max_quiet_s": args.max_quiet_s,
        }

        repeats = max(1, args.repeat)
        max_workers = max(1, min(2, args.workers))
        ordered_rooms = [name for name, _, _ in ALL_ROOMS if name in plan]
        total_cases_per_run = sum(len(plan[r]) for r in ordered_rooms)
        grand_total = total_cases_per_run * repeats
        all_run_results = []
        window_violations = []
        skipped_reason = None
        progress_lock = threading.Lock()
        progress_done = [0]

        for rep in range(1, repeats + 1):
            if repeats > 1:
                print(f"\n=== Run {rep}/{repeats} ===", flush=True)

            # Build file-name -> (req, meta) map per room for live progress lines.
            room_req_by_file = {
                room: {needed_reqs[r["id"]]["wav"].name: (r, needed_reqs[r["id"]]) for r in plan[room]}
                for room in ordered_rooms
            }

            def on_record(room, rec):
                info = room_req_by_file.get(room, {}).get(rec.get("file"))
                with progress_lock:
                    progress_done[0] += 1
                    idx = progress_done[0]
                    if info is not None:
                        req, meta = info
                        res = evaluate_case(room, req, meta, rec, limits)
                        status = "SLOW" if res.get("known_limit") else ("PASS" if res["ok"] else "FAIL")
                        note_items = res["errors"] + res["warnings"]
                        note = f"  {'; '.join(note_items)}" if note_items else ""
                        print(
                            f"[{idx:>2}/{grand_total}] {room:<11} {req['id']:<19} {meta['voice'][:9]:<9} "
                            f"ACT {fmt_dt(res['action_dt']):>7} END {fmt_dt(res['end_dt']):>7} "
                            f"QUIET {fmt_s(res['quiet']):>6}  {status}{note}",
                            flush=True,
                        )
                    else:
                        print(f"[{idx:>2}/{grand_total}] {room:<11} {rec.get('file', '?')}", flush=True)

            batch_outputs = {}
            with ThreadPoolExecutor(max_workers=max_workers) as pool:
                futures = {}
                for room in ordered_rooms:
                    kind, _ = ROOM_MAP[room]
                    rfile = room_files.get(kind) if kind else None
                    wavs = [needed_reqs[r["id"]]["wav"] for r in plan[room]]
                    fut = pool.submit(
                        stream_room_batch,
                        app_path,
                        room,
                        rfile,
                        wavs,
                        win_checker,
                        args.whisper_only,
                        args.tail_s,
                        args.max_wait_s,
                        on_record,
                    )
                    futures[fut] = room

                for fut in as_completed(futures):
                    room = futures[fut]
                    out = fut.result()
                    batch_outputs[room] = out
                    if out.get("cold_ms") is not None:
                        print(f"  {room}: coldMs={out['cold_ms']}", flush=True)
                    if out["window_violation"]:
                        window_violations.append(f"run{rep}:{room}" if repeats > 1 else room)
                    if out["skipped"]:
                        skipped_reason = out.get("skip_reason", "speech not ready")
                    if args.verbose:
                        print(f"\n--- {room} stdout ---\n{out['stdout']}", flush=True)
                        if out["stderr"]:
                            print(f"--- {room} stderr ---\n{out['stderr']}", flush=True)

            if skipped_reason:
                print(skipped_reason, flush=True)
                return 3

            run_results = []
            for room in ordered_rooms:
                out = batch_outputs[room]
                by_file = {rec.get("file"): rec for rec in out["records"]}
                for req in plan[room]:
                    meta = needed_reqs[req["id"]]
                    rec = by_file.get(meta["wav"].name)
                    run_results.append(evaluate_case(room, req, meta, rec, limits))
            # Two rooms at once share one GPU, which no user's Mac does. What was only too slow is
            # timed again with nothing beside it, and that time counts. Wrong results never are.
            again = [i for i, r in enumerate(run_results) if not r["ok"] and r["slow_only"]]
            if max_workers > 1 and len(ordered_rooms) > 1 and again:
                print(f"\nOnly slow with two rooms at once, timed again alone: {len(again)}", flush=True)
                for i in again:
                    room, request = run_results[i]["room"], run_results[i]["request"]
                    req = next(r for r in plan[room] if r["id"] == request)
                    meta = needed_reqs[request]
                    kind, _ = ROOM_MAP[room]
                    out = stream_room_batch(
                        app_path, room, room_files.get(kind) if kind else None, [meta["wav"]],
                        win_checker, args.whisper_only, args.tail_s, args.max_wait_s, lambda *_: None,
                    )
                    if out["window_violation"]:
                        window_violations.append(room)
                    before = "; ".join(run_results[i]["errors"])
                    result = evaluate_case(room, req, meta, next(iter(out["records"]), None), limits)
                    run_results[i] = result
                    now = "PASS" if result["ok"] else "FAIL " + "; ".join(result["errors"])
                    print(f"  {room}/{request}: {now}  (at first: {before})", flush=True)
            all_run_results.append(run_results)

        results = all_run_results[-1]
        print_tables(results)

        elapsed = time.monotonic() - t0
        flat = [r for rr in all_run_results for r in rr]
        known_limits = [r for r in flat if r.get("known_limit")]
        passed = sum(1 for r in flat if r["ok"] and not r.get("known_limit"))
        failed = sum(1 for r in flat if not r["ok"])
        if repeats > 1:
            print(
                f"\ntotal ({repeats} runs): {len(flat)} case-runs, {passed} passed, "
                f"{len(known_limits)} slow (known limit, person-45), {failed} failed, "
                f"{len(skipped_cases)} skipped in {elapsed:.1f}s",
                flush=True,
            )
            by_key = {}
            for rr in all_run_results:
                for r in rr:
                    by_key.setdefault((r["room"], r["request"]), []).append(r["ok"])
            flaky = [
                (k, sum(v), len(v)) for k, v in by_key.items() if 0 < sum(v) < len(v)
            ]
            if flaky:
                print("\nFlaky cases (passed sometimes, failed sometimes):", flush=True)
                for (rm, rq), ok_n, tot_n in sorted(flaky):
                    print(f"  FLAKY {rm}/{rq}: {ok_n}/{tot_n} passed, {tot_n - ok_n}/{tot_n} failed", flush=True)
            else:
                print("\nNo flaky cases across repeated runs.", flush=True)
        else:
            print(
                f"\ntotal: {len(results)} cases, {passed} passed, "
                f"{len(known_limits)} slow (known limit, person-45), {failed} failed, "
                f"{len(skipped_cases)} skipped in {elapsed:.1f}s",
                flush=True,
            )

        if known_limits:
            print("\nKnown limits (person-45 purely slow; NOT counted as failures, NOT a clean pass):", flush=True)
            for rep_idx, rr in enumerate(all_run_results, 1):
                prefix = f"run {rep_idx} " if repeats > 1 else ""
                for r in rr:
                    if r.get("known_limit"):
                        print(f"  SLOW {prefix}{r['room']}/{r['request']}: {'; '.join(r['warnings'])}", flush=True)

        if window_violations:
            print(f"FAIL on-screen window owned by test process in rooms: {', '.join(window_violations)}", flush=True)
            return 1

        if failed > 0:
            print("\nFailures:", flush=True)
            for rep_idx, rr in enumerate(all_run_results, 1):
                prefix = f"run {rep_idx} " if repeats > 1 else ""
                for r in rr:
                    if not r["ok"]:
                        print(f"  FAIL {prefix}{r['room']}/{r['request']}: {'; '.join(r['errors'])}", flush=True)
            return 1

        if known_limits:
            print(
                f"PASS WITH KNOWN LIMIT: {len(known_limits)} person-45 case(s) were slow (known limit) "
                "and not counted as failures; zero on-screen windows",
                flush=True,
            )
            return 0

        print("PASS all executed room checks met limits with zero on-screen windows", flush=True)
        return 0
    finally:
        if args.keep_tmp:
            print(f"kept tmp dir: {tmp_dir}")
        else:
            shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
