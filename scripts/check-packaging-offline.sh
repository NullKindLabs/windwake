#!/usr/bin/env bash
# Offline regression suite for Windwake packaging scripts (`build-app.sh`, `build-dmg.sh` and `update-feed.mjs`).
# Runs on Linux and macOS without Swift, Xcode, network access, or live signing certificates. Needs node.
# Exercises the real script logic inside an isolated temp directory with stubbed macOS tools.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"

python3 - "$ROOT" <<'PY'
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(sys.argv[1])
EXPECTED_AQ_COMMIT = "caecd0c0096e11fca14aae3a68acd76f7a995cb5"
EXPECTED_AQ_SHA = "6dd9eb155dd9cd1b2e3d833e48e1be528072e1ca6f87123c49b6029fb9ab3c54"
EXPECTED_WH_COMMIT = "96ec4d9823e9d0211944172da35f9f29134af990"
EXPECTED_WH_SHA = "4d46e659151f31535b3947e322a58b0c604d3cbe93dfb284294e989a19d25ad7"
EXPECTED_PK_COMMIT = "5c9b0fbbd8e611d88e47d7e1ebae9bca9b447e8f"
EXPECTED_PK_SHA = "a6544898a6721a9ab54a8af37362cb9a79a8b50feaf16a597091790a8874debe"
EXPECTED_PK_GGML_COMMIT = "e705c5fed490514458bdd2eaddc43bd098fcce9b"
EXPECTED_PK_GGML_SHA = "77eacb7cc20c2e47ffbaa5a69fe6f9fd9da0bea2a6431b7fae1a8283cb2c4e43"
CERT_FP = "0123456789ABCDEF0123456789ABCDEF01234567"

failures = 0

def check(ok: bool, label: str, detail: str = "") -> None:
    global failures
    if ok:
        print(f"PASS {label}")
    else:
        suffix = f" ({detail})" if detail else ""
        print(f"FAIL {label}{suffix}", file=sys.stderr)
        failures += 1

def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()

def write_exec(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    os.chmod(path, 0o755)

def make_speech_bundle(dest: Path, sig: str, arch: str = "arm64", include_parakeet: bool = True) -> dict:
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    names = ["hewn", "whisper-cli", "hewn-whisper-helper"]
    if include_parakeet:
        names.append("parakeet-cli")
    for name in names:
        p = dest / name
        write_exec(p, f"#!/bin/sh\n# mock {name}\n# SIG:{sig}\nexit 0\n")
    (dest / "LICENSES.txt").write_text(
        f"MIT\nparakeet.cpp v0.6.1\nggml {EXPECTED_PK_GGML_COMMIT}\n",
        encoding="utf-8",
    )
    os.chmod(dest / "LICENSES.txt", 0o644)
    manifest = {
        "schemaVersion": 1,
        "product": "Windwake",
        "transcriptionOnly": True,
        "weightsBundled": False,
        "platform": "macos",
        "arch": arch,
        "runtimes": {
            "whisperCli": True,
            "hewnHelper": True,
            "parakeetONNX": False,
            "parakeetGGUF": include_parakeet,
            "parakeetCoreML": False,
        },
        "afterquill": {"commit": EXPECTED_AQ_COMMIT, "tarballSha256": EXPECTED_AQ_SHA},
        "whisperCpp": {"commit": EXPECTED_WH_COMMIT, "tarballSha256": EXPECTED_WH_SHA},
        "binaries": {
            name: {"sha256": sha256_file(dest / name)}
            for name in names
        },
    }
    if include_parakeet:
        manifest["parakeetCpp"] = {
            "repo": "mudler/parakeet.cpp",
            "tag": "v0.6.1",
            "version": "0.6.1",
            "commit": EXPECTED_PK_COMMIT,
            "tarballSha256": EXPECTED_PK_SHA,
            "ggmlRepo": "ggml-org/ggml",
            "ggmlCommit": EXPECTED_PK_GGML_COMMIT,
            "ggmlTarballSha256": EXPECTED_PK_GGML_SHA,
            "license": "MIT",
            "sourceBuild": True,
            "serverBuilt": False,
        }
    (dest / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    os.chmod(dest / "manifest.json", 0o644)
    return manifest

def prepare_workspace(tmp: Path) -> tuple[Path, Path, Path]:
    repo = tmp / "repo"
    scripts = repo / "scripts"
    stubs = tmp / "stubs"
    state = tmp / "state"
    scripts.mkdir(parents=True)
    stubs.mkdir(parents=True)
    state.mkdir(parents=True)

    # Copy real scripts verbatim except rewriting hardcoded macOS absolute tool paths to PATH stubs.
    for name in ("build-app.sh", "build-dmg.sh"):
        text = (ROOT / "scripts" / name).read_text(encoding="utf-8")
        text = (
            text.replace("/usr/libexec/PlistBuddy", "PlistBuddy")
            .replace("/usr/bin/plutil", "plutil")
            .replace("/usr/bin/lipo", "lipo")
            .replace("/usr/sbin/lsof", "lsof")
        )
        # On Linux, test build-dmg.sh logic with stubbed Darwin utilities.
        if name == "build-dmg.sh":
            text = text.replace('"$(uname -s)" != "Darwin"', '"${MOCK_UNAME:-$(uname -s)}" != "Darwin"')
        write_exec(scripts / name, text)

    # Copy verify-speech-bundle.sh untouched, plus a stubbed wrapper? Better: run real script with
    # --skip-relocation only? No, on Linux ldd fails on shell scripts, so pass a real stub ldd on PATH.
    shutil.copy2(ROOT / "scripts/verify-speech-bundle.sh", scripts / "verify-speech-bundle.sh")
    os.chmod(scripts / "verify-speech-bundle.sh", 0o755)

    write_exec(scripts / "generate-icon.swift", "#!/bin/sh\nprintf 'ICON' > \"$1\"\n")
    write_exec(
        stubs / "swift",
        f"""#!/usr/bin/env python3
import os, sys
from pathlib import Path
args = sys.argv[1:]
bin_dir = Path({str(repo / '.build/release')!r})
if "--show-bin-path" in args:
    print(bin_dir)
    sys.exit(0)
bin_dir.mkdir(parents=True, exist_ok=True)
exe = bin_dir / "Openfall"
exe.write_bytes(b"#!/bin/sh\\nexit 0\\n")
os.chmod(exe, 0o755)
""",
    )
    write_exec(
        stubs / "security",
        """#!/usr/bin/env python3
import os
ident = os.environ.get("MOCK_IDENTITY", "")
if ident:
    print(f'  1) {ident} "Openfall Local Signing"')
""",
    )
    write_exec(
        stubs / "codesign",
        """#!/usr/bin/env python3
import os, re, sys
from pathlib import Path

log_file = Path(os.environ["MOCK_CODESIGN_LOG"])
args = sys.argv[1:]
with log_file.open("a", encoding="utf-8") as f:
    f.write(" ".join(args) + "\\n")

def read_sig(path: Path) -> str:
    if path.is_dir():
        return "dir"
    m = re.search(rb"# SIG:([^\\n]+)", path.read_bytes())
    return m.group(1).decode("utf-8") if m else ""

if "--force" in args:
    idx = args.index("--sign")
    identity = args[idx + 1]
    target = Path(args[-1])
    if target.is_file():
        data = target.read_bytes()
        new_data = re.sub(rb"# SIG:[^\\n]*", f"# SIG:{identity}".encode("utf-8"), data)
        if new_data == data:
            new_data += f"\\n# SIG:{identity}\\n".encode("utf-8")
        target.write_bytes(new_data)
    sys.exit(0)

if "--verify" in args:
    target = Path(args[-1])
    sig = read_sig(target)
    if not sig and target.is_file():
        sys.exit(1)
    if "-R" in args:
        req = args[args.index("-R") + 1]
        m = re.search(r'certificate leaf = H"([0-9A-Fa-f]{40})"', req)
        if not m or sig.upper() != m.group(1).upper():
            sys.exit(1)
    sys.exit(0)

if "-dv" in args:
    target = Path(args[-1])
    sig = read_sig(target)
    if sig == "-":
        print("Signature=adhoc", file=sys.stderr)
    elif sig:
        print(f"Authority={sig}", file=sys.stderr)
    sys.exit(0)

sys.exit(0)
""",
    )
    write_exec(
        stubs / "PlistBuddy",
        """#!/usr/bin/env python3
import plistlib, re, sys
from pathlib import Path

cmd = sys.argv[sys.argv.index("-c") + 1]
plist_path = Path(sys.argv[-1])
data = plistlib.loads(plist_path.read_bytes())
m_set = re.match(r"Set :(\\S+) (.+)", cmd)
m_print = re.match(r"Print :(\\S+)", cmd)
m_add = re.match(r"Add :(\\S+) string (.+)", cmd)
if m_add and m_add.group(1) not in data:
    data[m_add.group(1)] = m_add.group(2)
    plist_path.write_bytes(plistlib.dumps(data))
elif m_set:
    data[m_set.group(1)] = m_set.group(2)
    plist_path.write_bytes(plistlib.dumps(data))
elif m_print:
    key = m_print.group(1)
    if key not in data:
        print(f"Print: Entry, :{key}, Does Not Exist", file=sys.stderr)
        sys.exit(1)
    print(data[key])
else:
    sys.exit(2)
""",
    )
    write_exec(stubs / "plutil", "#!/bin/sh\nexit 0\n")
    write_exec(stubs / "lsof", "#!/bin/sh\nexit 1\n")
    write_exec(
        stubs / "lipo",
        """#!/usr/bin/env python3
import sys
from pathlib import Path
if "-thin" in sys.argv:
    data = Path(sys.argv[1]).read_bytes()
    Path(sys.argv[-1]).write_bytes(data.replace(b"x86_64 arm64", sys.argv[sys.argv.index("-thin") + 1].encode()))
else:
    print("arm64")
""",
    )
    write_exec(
        stubs / "swiftc",
        """#!/usr/bin/env python3
import sys
from pathlib import Path
Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"library")
""",
    )
    write_exec(stubs / "ldd", "#!/bin/sh\necho 'not a dynamic executable'\n")
    write_exec(
        stubs / "ditto",
        """#!/usr/bin/env python3
import os, stat, subprocess, sys, zipfile
from pathlib import Path
source, target = Path(sys.argv[-2]), Path(sys.argv[-1])
if "-c" in sys.argv:
    with zipfile.ZipFile(target, "w") as archive:
        for path in [source, *sorted(source.rglob("*"))]:
            name = path.relative_to(source.parent).as_posix()
            if path.is_symlink():
                link = zipfile.ZipInfo(name)
                link.external_attr = (stat.S_IFLNK | 0o755) << 16
                archive.writestr(link, os.readlink(path))
            else:
                archive.write(path, name)
elif "-x" in sys.argv:
    subprocess.run(["unzip", "-q", source, "-d", target], check=True)
else:
    subprocess.run(["cp", "-R", source, target], check=True)
""",
    )
    write_exec(stubs / "shasum", "#!/bin/sh\nshift; shift; exec sha256sum \"$@\"\n")
    write_exec(
        stubs / "stat",
        """#!/usr/bin/env python3
import os, sys
print(os.stat(sys.argv[-1]).st_size)
""",
    )
    write_exec(
        stubs / "hdiutil",
        f"""#!/usr/bin/env python3
import os, shutil, sys
from pathlib import Path

cmd = sys.argv[1]
log_file = Path(os.environ.get("MOCK_HDIUTIL_LOG", "/dev/null"))
with log_file.open("a", encoding="utf-8") as f:
    f.write(" ".join(sys.argv[1:]) + "\\n")

if cmd == "create":
    src = Path(sys.argv[sys.argv.index("-srcfolder") + 1])
    out = Path(sys.argv[-1])
    out.parent.mkdir(parents=True, exist_ok=True)
    store = out.parent / (out.name + ".tree")
    if store.exists():
        shutil.rmtree(store)
    shutil.copytree(src, store, symlinks=True)
    out.write_bytes(b"MOCKDMG")
elif cmd == "verify":
    sys.exit(0 if Path(sys.argv[-1]).exists() else 1)
elif cmd == "attach":
    dmg = Path(sys.argv[2])
    mnt = Path(sys.argv[sys.argv.index("-mountpoint") + 1])
    store = dmg.parent / (dmg.name + ".tree")
    if mnt.exists():
        shutil.rmtree(mnt)
    shutil.copytree(store, mnt, symlinks=True)
    # Mark read-only so write test fails as expected on real macOS.
    os.chmod(mnt, 0o555)
elif cmd == "detach":
    mnt = Path(sys.argv[2])
    if mnt.exists():
        os.chmod(mnt, 0o755)
        shutil.rmtree(mnt)
""",
    )
    return repo, stubs, state

def run_env(stubs: Path, state: Path, extra: dict) -> dict:
    env = os.environ.copy()
    env["PATH"] = f"{stubs}:{env['PATH']}"
    env["MOCK_CODESIGN_LOG"] = str(state / "codesign.log")
    env["MOCK_HDIUTIL_LOG"] = str(state / "hdiutil.log")
    env.update(extra)
    return env

def make_sparkle(dest: Path) -> None:
    """A folder as scripts/fetch-sparkle.sh leaves it, with made-up contents."""
    script = (ROOT / "scripts/fetch-sparkle.sh").read_text(encoding="utf-8")
    pins = [re.search(rf'^{name}="([^"]+)"$', script, re.M).group(1) for name in ("release", "checksum")]
    framework = dest / "Sparkle.framework"
    inside = framework / "Versions/B"
    for code in ("Sparkle", "Autoupdate", "Updater.app/Contents/MacOS/Updater"):
        (inside / code).parent.mkdir(parents=True, exist_ok=True)
        write_exec(inside / code, f"x86_64 arm64 {code}\n# SIG:Sparkle\n")
    for folder in ("Headers", "PrivateHeaders", "Modules", "XPCServices", "Resources"):
        (inside / folder).mkdir()
        (inside / folder / "file").write_text(folder, encoding="utf-8")
    for folder in ("Resources", "Updater.app/Contents/Resources"):
        for language in ("Base", "en", "de", "pt_BR"):
            (inside / folder / f"{language}.lproj").mkdir(parents=True)
    (framework / "Versions/Current").symlink_to("B")
    for name in ("Sparkle", "Autoupdate", "Updater.app", "Headers", "PrivateHeaders", "Modules", "XPCServices", "Resources"):
        (framework / name).symlink_to(f"Versions/Current/{name}")
    (dest / "LICENSE").write_text("MIT", encoding="utf-8")
    (dest / "RELEASE").write_text(" ".join(pins) + "\n", encoding="utf-8")

def make_keys() -> tuple[str, str]:
    """A made-up pair in the form the release uses: 32 bytes each, in base64."""
    text = subprocess.run(["node", "-e", """
const { publicKey, privateKey } = require("node:crypto").generateKeyPairSync("ed25519");
const last = (key, type) => key.export({ format: "der", type }).subarray(-32).toString("base64");
console.log(last(publicKey, "spki") + " " + last(privateKey, "pkcs8"));
"""], capture_output=True, text=True, check=True).stdout.split()
    return text[0], text[1]

def check_updates(tmp: Path) -> None:
    """What installed copies update from: Sparkle inside the app, the archive, and the signed list."""
    repo, stubs, state = prepare_workspace(tmp)
    shutil.copy2(ROOT / "scripts/fetch-sparkle.sh", repo / "scripts/fetch-sparkle.sh")
    app, dist, cs_log = repo / ".build/Windwake.app", tmp / "dist", state / "codesign.log"
    speech, sparkle = tmp / "speech", tmp / "sparkle"
    make_speech_bundle(speech, sig=CERT_FP)
    make_sparkle(sparkle)
    public, private = make_keys()
    version = "1.2.0-beta.1"

    def build(**extra: str) -> subprocess.CompletedProcess:
        cs_log.write_text("", encoding="utf-8")
        env = {"WINDWAKE_SPEECH_DIR": str(speech), "MOCK_IDENTITY": CERT_FP, "VERSION": version, **extra}
        return subprocess.run([str(repo / "scripts/build-app.sh")], env=run_env(stubs, state, env), capture_output=True, text=True)

    def pack() -> subprocess.CompletedProcess:
        env = {"MOCK_UNAME": "Darwin", "DIST_DIR": str(dist)}
        return subprocess.run([str(repo / "scripts/build-dmg.sh")], env=run_env(stubs, state, env), capture_output=True, text=True)

    # Without a key: as before, and nothing is offered.
    r = build()
    plist = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    check(r.returncode == 0 and "cannot install updates" in r.stderr, "build-app without Sparkle only warns", r.stderr)
    check("SUPublicEDKey" not in plist and not (app / "Contents/Frameworks").exists(), "a build without a key looks for no updates")
    dist.mkdir()
    (dist / "Windwake-0.0.1-arm64.zip").write_bytes(b"old")
    r = pack()
    check(r.returncode == 0 and not list(dist.glob("*.zip")), "build-dmg makes no archive without a key, and leaves no old one", r.stderr)

    check(build(WINDWAKE_UPDATE_PUBLIC_KEY=public).returncode != 0, "build-app rejects a key without Sparkle")
    check(build(WINDWAKE_SPARKLE_DIR=str(tmp / "none")).returncode != 0, "build-app rejects a named Sparkle that is not there")
    for wrong in (public[:-4], "not a key", public + "\n"):
        r = build(WINDWAKE_SPARKLE_DIR=str(sparkle), WINDWAKE_UPDATE_PUBLIC_KEY=wrong)
        check(r.returncode != 0 and "32 bytes" in r.stderr, "build-app rejects a broken public key", r.stderr)
    other = tmp / "other-sparkle"
    shutil.copytree(sparkle, other, symlinks=True)
    (other / "RELEASE").write_text("1.0 0\n", encoding="utf-8")
    check(build(WINDWAKE_SPARKLE_DIR=str(other)).returncode != 0, "build-app rejects another release of Sparkle")

    # With everything.
    r = build(WINDWAKE_SPARKLE_DIR=str(sparkle), WINDWAKE_UPDATE_PUBLIC_KEY=public)
    check(r.returncode == 0, "build-app includes Sparkle", r.stderr)
    signed = [line.split() for line in cs_log.read_text(encoding="utf-8").splitlines() if line.startswith("--force")]
    order = [line[-1].split("/Contents/", 1)[1] if "/Contents/" in line[-1] else Path(line[-1]).name for line in signed]
    inside = "Frameworks/Sparkle.framework"
    check(order == [f"{inside}/Versions/B/Autoupdate", f"{inside}/Versions/B/Updater.app", inside,
                    "Frameworks/libWindwakeInstaller.dylib", "Windwake.app"], "nested code is signed from the inside out", str(order))
    check(all(line[line.index("--sign") + 1] == CERT_FP and "--options" not in line for line in signed),
          "all of it by one identity, without the hardened runtime")
    framework = app / "Contents" / inside
    left = sorted(path.name for path in (framework / "Versions/B").iterdir())
    check(left == ["Autoupdate", "Resources", "Sparkle", "Updater.app"] and all(path.exists() for path in framework.iterdir()),
          "Sparkle has only what is needed, and no link to nowhere", str(left))
    languages = {path.name for path in framework.rglob("*.lproj")}
    check(languages == {"Base.lproj", "en.lproj"}, "and only the language of the app", str(languages))
    check(b"x86_64" not in (framework / "Versions/B/Autoupdate").read_bytes(), "and only arm64")
    check((framework / "Versions/B/Resources/LICENSE").is_file(), "its license comes with it")
    plist = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    check(plist["SUPublicEDKey"] == public and plist["CFBundleShortVersionString"] == version, "the app has the public key")
    check(plist["CFBundleVersion"] == "1.2.0beta.1", "the build number grows with the version", plist["CFBundleVersion"])
    r = pack()
    archive, sums = dist / f"Windwake-{version}-arm64.zip", (dist / "SHA256SUMS.txt").read_text(encoding="utf-8")
    check(r.returncode == 0 and archive.is_file(), "build-dmg makes the archive for the updater", r.stderr)
    check(re.fullmatch(rf"[0-9a-f]{{64}}  Windwake-{re.escape(version)}-arm64\.dmg\n", sums) is not None,
          "SHA256SUMS.txt stays about the DMG alone", sums)
    with zipfile.ZipFile(archive) as opened:
        link = opened.getinfo("Windwake.app/Contents/Frameworks/Sparkle.framework/Versions/Current")
        check(stat.S_ISLNK(link.external_attr >> 16), "links in the archive stay links")
    installer = app / "Contents/Frameworks/libWindwakeInstaller.dylib"
    installer.rename(tmp / "installer")
    check(pack().returncode != 0, "build-dmg rejects an app that could not install the next update")

    # The signed list.
    notes = tmp / "notes.md"
    notes.write_text("## What's Changed\n* Faster <b> & `safer` by @one in https://github.com/a/b/pull/1\n"
                     "* @two made their first contribution in https://github.com/a/b/pull/2\n\n**Full Changelog**: https://x\n", encoding="utf-8")
    shutil.copy2(archive, tmp / "archive.zip")
    feed = dist / "appcast.xml"

    def sign(label: str, good: bool, public_key: str = "", private_key: str = "", named: str = version, there: bool = True) -> None:
        feed.unlink(missing_ok=True)
        archive.unlink(missing_ok=True)
        if there:
            shutil.copy2(tmp / "archive.zip", dist / f"Windwake-{named}-arm64.zip")
        env = {"PATH": os.environ["PATH"], "WINDWAKE_UPDATE_PUBLIC_KEY": public_key, "WINDWAKE_UPDATE_PRIVATE_KEY": private_key}
        r = subprocess.run(["node", str(ROOT / "scripts/update-feed.mjs"), named, str(dist), str(notes)], env=env, capture_output=True, text=True)
        written = feed.exists() == (good and bool(public_key))
        said = r.stdout + r.stderr
        check((r.returncode == 0) == good and written and not (private_key and private_key in said), label, said)

    other_public, other_private = make_keys()
    sign("without keys the release has no list", True, there=False)
    sign("an archive that nobody signs is not released", False)
    sign("a public key alone stops the release", False, public, "")
    sign("a private key alone stops the release", False, "", private)
    sign("two keys that do not belong together stop the release", False, public, other_private)
    sign("a broken private key stops the release", False, public, private[:-4])
    sign("an app with another key inside stops the release", False, other_public, other_private)
    sign("an app of another version stops the release", False, public, private, named="1.2.0")
    sign("a missing archive stops the release", False, public, private, there=False)
    sign("the list is signed", True, public, private)
    text = feed.read_text(encoding="utf-8") if feed.exists() else ""
    check("Faster &#60;b&#62; &#38; safer</description>" in text and "@" not in text, "it says what is new, and names nobody", text)
    # Checked once more by other means: the raw key, and the file as it is.
    r = subprocess.run(["node", "-e", """
const { createPublicKey, verify } = require("node:crypto"), { readFileSync } = require("node:fs");
const [key, feed, archive] = process.argv.slice(1);
const x = Buffer.from(key, "base64").toString("base64url");
const publicKey = createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x }, format: "jwk" });
const text = readFileSync(feed, "latin1"), good = (data, mark) =>
  verify(null, data, publicKey, Buffer.from(text.match(mark)[1], "base64"));
const length = Number(text.match(/\\nlength: (\\d+)\\n/)[1]);
const isGood = good(Buffer.from(text, "latin1").subarray(0, length), /\\nedSignature: (\\S+)\\n/)
  && good(readFileSync(archive), /sparkle:edSignature="([^"]+)"/);
process.exit(isGood ? 0 : 1);
""", public, str(feed), str(archive)], capture_output=True, text=True)
    check(r.returncode == 0, "both signatures hold for whoever has the public key", r.stderr)

def main() -> None:
    with tempfile.TemporaryDirectory(prefix="windwake-updates-offline-") as td:
        check_updates(Path(td))
    with tempfile.TemporaryDirectory(prefix="windwake-packaging-offline-") as td:
        tmp = Path(td)
        repo, stubs, state = prepare_workspace(tmp)
        cs_log = state / "codesign.log"
        hd_log = state / "hdiutil.log"

        # 1. Valid ad-hoc cached bundle reused with ad-hoc signing: NO re-sign, manifest untouched.
        adhoc_bundle = tmp / "speech-adhoc"
        orig_manifest = make_speech_bundle(adhoc_bundle, sig="-")
        cs_log.write_text("", encoding="utf-8")
        r = subprocess.run(
            [str(repo / "scripts/build-app.sh")],
            env=run_env(stubs, state, {"WINDWAKE_SPEECH_DIR": str(adhoc_bundle) + "/"}),
            capture_output=True, text=True,
        )
        check(r.returncode == 0, "build-app reuses valid ad-hoc WINDWAKE_SPEECH_DIR", r.stderr)
        log = cs_log.read_text(encoding="utf-8")
        speech_resigns = [ln for ln in log.splitlines() if "--force" in ln and "/Contents/Resources/speech/" in ln]
        check(not speech_resigns, "build-app skips unnecessary re-sign for matching ad-hoc bundle", "\n".join(speech_resigns))
        staged_manifest = json.loads((repo / ".build/Windwake.app/Contents/Resources/speech/manifest.json").read_text(encoding="utf-8"))
        check(staged_manifest == orig_manifest, "build-app preserves manifest.json byte semantics when no re-sign occurs")

        # 2. Valid ad-hoc cached bundle reused with Openfall Local Signing cert: re-signs + updates manifest hashes.
        cs_log.write_text("", encoding="utf-8")
        r = subprocess.run(
            [str(repo / "scripts/build-app.sh")],
            env=run_env(stubs, state, {"WINDWAKE_SPEECH_DIR": str(adhoc_bundle), "MOCK_IDENTITY": CERT_FP}),
            capture_output=True, text=True,
        )
        check(r.returncode == 0, "build-app re-signs ad-hoc cache for certificate identity and passes final verify", r.stderr)
        log = cs_log.read_text(encoding="utf-8")
        speech_resigns = [ln for ln in log.splitlines() if "--force" in ln and "/Contents/Resources/speech/" in ln]
        check(len(speech_resigns) == 4, "build-app re-signs all 4 mismatched speech binaries", f"count={len(speech_resigns)}")
        staged_speech = repo / ".build/Windwake.app/Contents/Resources/speech"
        resigned_manifest = json.loads((staged_speech / "manifest.json").read_text(encoding="utf-8"))
        hashes_match = all(
            resigned_manifest["binaries"][name]["sha256"] == sha256_file(staged_speech / name)
            for name in ("hewn", "whisper-cli", "hewn-whisper-helper", "parakeet-cli")
        )
        check(hashes_match, "build-app updates manifest.json SHA-256s to match re-signed binaries")
        mode = stat.S_IMODE(os.lstat(staged_speech / "manifest.json").st_mode)
        check((mode & 0o022) == 0, "updated manifest.json is not group/other-writable", oct(mode))

        # 3. Cached bundle already matching certificate fingerprint: NO re-sign.
        cert_bundle = tmp / "speech-cert"
        make_speech_bundle(cert_bundle, sig=CERT_FP)
        cs_log.write_text("", encoding="utf-8")
        r = subprocess.run(
            [str(repo / "scripts/build-app.sh")],
            env=run_env(stubs, state, {"WINDWAKE_SPEECH_DIR": str(cert_bundle), "MOCK_IDENTITY": CERT_FP}),
            capture_output=True, text=True,
        )
        check(r.returncode == 0, "build-app reuses bundle matching certificate fingerprint", r.stderr)
        log = cs_log.read_text(encoding="utf-8")
        speech_resigns = [ln for ln in log.splitlines() if "--force" in ln and "/Contents/Resources/speech/" in ln]
        check(not speech_resigns, "build-app skips re-sign when leaf cert fingerprint matches")

        # 4. Tampered cached bundle MUST fail BEFORE any codesign call on speech binaries.
        tampered = tmp / "speech-tampered"
        make_speech_bundle(tampered, sig="-")
        (tampered / "whisper-cli").write_text("#!/bin/sh\necho tampered\n# SIG:-\n", encoding="utf-8")
        os.chmod(tampered / "whisper-cli", 0o755)
        cs_log.write_text("", encoding="utf-8")
        r = subprocess.run(
            [str(repo / "scripts/build-app.sh")],
            env=run_env(stubs, state, {"WINDWAKE_SPEECH_DIR": str(tampered), "MOCK_IDENTITY": CERT_FP}),
            capture_output=True, text=True,
        )
        check(r.returncode != 0, "build-app rejects tampered WINDWAKE_SPEECH_DIR")
        log = cs_log.read_text(encoding="utf-8")
        check("codesign" not in log and "--force" not in log, "build-app fails before any codesign mutation on tampered bundle", log)

        # 5. Symlinked WINDWAKE_SPEECH_DIR MUST fail before copy/codesign.
        link_dir = tmp / "speech-link"
        link_dir.symlink_to(adhoc_bundle)
        cs_log.write_text("", encoding="utf-8")
        r = subprocess.run(
            [str(repo / "scripts/build-app.sh")],
            env=run_env(stubs, state, {"WINDWAKE_SPEECH_DIR": str(link_dir)}),
            capture_output=True, text=True,
        )
        check(r.returncode != 0, "build-app rejects symlinked WINDWAKE_SPEECH_DIR")
        check(cs_log.read_text(encoding="utf-8") == "", "build-app does not invoke codesign on symlinked speech dir")

        # 5b. Whisper-only cached bundle (missing Parakeet runtime) MUST fail before codesign.
        no_pk_bundle = tmp / "speech-no-parakeet"
        make_speech_bundle(no_pk_bundle, sig="-", include_parakeet=False)
        cs_log.write_text("", encoding="utf-8")
        r = subprocess.run(
            [str(repo / "scripts/build-app.sh")],
            env=run_env(stubs, state, {"WINDWAKE_SPEECH_DIR": str(no_pk_bundle)}),
            capture_output=True, text=True,
        )
        check(r.returncode != 0, "build-app rejects Whisper-only WINDWAKE_SPEECH_DIR lacking Parakeet runtime")
        check(cs_log.read_text(encoding="utf-8") == "", "build-app does not invoke codesign when Parakeet runtime is missing")

        # 6. build-dmg.sh succeeds WITH NSScreenCaptureUsageDescription, preserving identity.
        dist = tmp / "dist"
        hd_log.write_text("", encoding="utf-8")
        r = subprocess.run(
            [str(repo / "scripts/build-dmg.sh")],
            env=run_env(stubs, state, {"MOCK_UNAME": "Darwin", "DIST_DIR": str(dist)}),
            capture_output=True, text=True,
        )
        check(r.returncode == 0, "build-dmg packages Windwake.app with NSScreenCaptureUsageDescription", r.stderr)
        check((dist / "Windwake-0.0.1-arm64.dmg").is_file(), "build-dmg emits Windwake-0.0.1-arm64.dmg")
        check((dist / "SHA256SUMS.txt").is_file(), "build-dmg emits SHA256SUMS.txt")
        check('-volname Windwake ' in hd_log.read_text(encoding="utf-8"), "build-dmg uses Windwake volume name")

        plist_path = repo / ".build/Windwake.app/Contents/Info.plist"
        plist = plistlib.loads(plist_path.read_bytes())
        check(plist["CFBundleIdentifier"] == "app.openfall.desktop", "build-app preserves CFBundleIdentifier")
        check(plist["CFBundleExecutable"] == "Openfall", "build-app preserves CFBundleExecutable")
        check(plist["CFBundleName"] == "Windwake" and plist["CFBundleDisplayName"] == "Windwake", "build-app sets Windwake bundle names")
        for key in (
            "NSRemindersFullAccessUsageDescription",
            "NSCalendarsFullAccessUsageDescription",
            "NSAppleEventsUsageDescription",
        ):
            check(bool(plist.get(key)), f"build-app declares {key}")
            saved_val = plist.pop(key)
            plist_path.write_bytes(plistlib.dumps(plist))
            r_missing = subprocess.run(
                [str(repo / "scripts/build-dmg.sh")],
                env=run_env(stubs, state, {"MOCK_UNAME": "Darwin", "DIST_DIR": str(dist)}),
                capture_output=True, text=True,
            )
            check(r_missing.returncode != 0, f"build-dmg rejects missing {key}")
            plist[key] = saved_val
        plist["NSScreenCaptureUsageDescription"] = "Optional live capture when explicitly approved."
        plist_path.write_bytes(plistlib.dumps(plist))
        r = subprocess.run(
            [str(repo / "scripts/build-dmg.sh")],
            env=run_env(stubs, state, {"MOCK_UNAME": "Darwin", "DIST_DIR": str(dist)}),
            capture_output=True, text=True,
        )
        check(r.returncode == 0, "build-dmg allows optional NSScreenCaptureUsageDescription", r.stderr)

        # 7. build-dmg.sh still rejects broken upgrade identity.
        plist["CFBundleIdentifier"] = "com.example.wrong"
        plist_path.write_bytes(plistlib.dumps(plist))
        r = subprocess.run(
            [str(repo / "scripts/build-dmg.sh")],
            env=run_env(stubs, state, {"MOCK_UNAME": "Darwin", "DIST_DIR": str(dist)}),
            capture_output=True, text=True,
        )
        check(r.returncode != 0, "build-dmg rejects mismatched CFBundleIdentifier")

    if failures:
        print(f"\n{failures} packaging regression check(s) failed", file=sys.stderr)
        sys.exit(1)
    print("\nAll offline packaging regression checks passed")

if __name__ == "__main__":
    main()
PY
