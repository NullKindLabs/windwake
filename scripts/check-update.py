#!/usr/bin/env python3
"""The whole way of an update on this Mac: a made-up Windwake finds a release, downloads, checks and swaps
it, and comes back as the new version. Also what must not work: changed files, wrong places, no network.

    WINDWAKE_CONFIG=debug SKIP_SPEECH_BUNDLE=1 scripts/build-app.sh     (with Sparkle, scripts/fetch-sparkle.sh)
    scripts/check-update.py [APP]                                       (default .build/Windwake.app)

Needs macOS and node. The keys, the signing certificate, the server and the app identifiers are made up for
the run and gone after it. The installed Windwake, its settings and the login keychain are not touched, and
nothing comes to the front.
"""
import concurrent.futures
import ctypes
import hashlib
import http.server
import json
import os
import plistlib
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OLD, NEW = "0.0.7", "0.0.8"
failures = []


def check(good, label, seen=""):
    print("PASS" if good else "FAIL", label, "" if good else f"({seen})", flush=True)
    if not good:
        failures.append(label)


def run(*command, **more):
    result = subprocess.run([str(part) for part in command], capture_output=True, text=True, **more)
    if result.returncode != 0:
        raise SystemExit(f"error: {command[0]} failed: {result.stdout}{result.stderr}")
    return result.stdout + result.stderr


class Identity:
    """A self-signed certificate like the one of the releases, in a keychain of its own."""

    def __init__(self, folder):
        self.keychain, password = folder / "check.keychain-db", secrets.token_hex(12)
        config = folder / "cert.cnf"
        config.write_text(
            "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=Windwake update check\n"
            "[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n")
        openssl = "/usr/bin/openssl"
        run(openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-config", config,
            "-keyout", folder / "key.pem", "-out", folder / "cert.pem")
        run(openssl, "pkcs12", "-export", "-in", folder / "cert.pem", "-inkey", folder / "key.pem",
            "-out", folder / "id.p12", "-passout", f"pass:{password}")
        self.before = re.findall(r'"([^"]+)"', run("security", "list-keychains", "-d", "user"))
        run("security", "create-keychain", "-p", password, self.keychain)
        run("security", "set-keychain-settings", self.keychain)
        run("security", "unlock-keychain", "-p", password, self.keychain)
        run("security", "import", folder / "id.p12", "-k", self.keychain, "-f", "pkcs12", "-P", password, "-T", "/usr/bin/codesign")
        run("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", password, self.keychain)
        run("security", "list-keychains", "-d", "user", "-s", self.keychain, *self.before)
        listing = run("security", "find-identity", "-p", "codesigning", self.keychain)
        self.name = re.search(r"\b[0-9A-F]{40}\b", listing).group(0)

    def remove(self):
        subprocess.run(["security", "list-keychains", "-d", "user", "-s", *self.before])
        subprocess.run(["security", "delete-keychain", str(self.keychain)], capture_output=True)


class Releases(http.server.ThreadingHTTPServer):
    """Stands for GitHub. Each scenario has a folder of its own in it."""

    daemon_threads = True

    def __init__(self, root):
        self.root, self.requests = root, []
        super().__init__(("127.0.0.1", 0), Answer)
        threading.Thread(target=self.serve_forever, daemon=True).start()


class Answer(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append((self.path, dict(self.headers)))
        file = self.server.root / self.path.lstrip("/").replace("latest/download", f"download/v{NEW}")
        data = file.read_bytes() if file.is_file() else None
        tag = '"%s"' % hashlib.sha256(data or b"").hexdigest()[:16]
        status = 404 if data is None else 304 if self.headers.get("If-None-Match") == tag else 200
        self.send_response(status)
        self.send_header("Set-Cookie", "tracks=you; Path=/; Max-Age=9999999")
        self.send_header("ETag", tag)
        self.send_header("Content-Length", str(len(data) if status == 200 else 0))
        self.end_headers()
        if status == 200:
            self.wfile.write(data)

    def log_message(self, *_):
        pass


class Scenario:
    def __init__(self, base, name, app, identity, server, keys):
        self.id, self.name = f"app.openfall.update-check.{name}", name
        self.identity, self.app, self.keys, self.server = identity, app, keys, server
        self.folder = base / name
        self.home, self.log = self.folder / "Applications", self.folder / "log"
        self.home.mkdir(parents=True)
        self.log.touch()
        self.installed = self.home / "Windwake.app"
        self.root = f"http://127.0.0.1:{server.server_port}/{name}/releases"
        self.published = server.root / name / "releases/download" / f"v{NEW}"
        self.published.mkdir(parents=True)

    def make(self, version, where):
        run("ditto", self.app, where)
        plist = where / "Contents/Info.plist"
        info = plistlib.loads(plist.read_bytes())
        info.update(
            CFBundleIdentifier=self.id, CFBundleShortVersionString=version, CFBundleVersion=version, LSUIElement=True,
            SUPublicEDKey=self.keys["public"],
            LSEnvironment={
                "WINDWAKE_CHECK_UPDATE": str(self.log), "WINDWAKE_CHECK_RELEASES": self.root, "WINDWAKE_CHECK_NEW": NEW})
        plist.write_bytes(plistlib.dumps(info))
        frameworks = where / "Contents/Frameworks"
        sparkle = frameworks / "Sparkle.framework"
        for code in (sparkle / "Versions/B/Autoupdate", sparkle / "Versions/B/Updater.app", sparkle,
                     frameworks / "libWindwakeInstaller.dylib", where):
            run("codesign", "--force", "--sign", self.identity.name, code)
        run("codesign", "--verify", "--deep", "--strict", where)

    def publish(self):
        """The new version, packed as scripts/build-dmg.sh does and signed by the script of the release."""
        self.new = self.folder / "new/Windwake.app"
        self.new.parent.mkdir()
        self.make(NEW, self.new)
        archive = self.published / f"Windwake-{NEW}-arm64.zip"
        run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", self.new, archive)
        script = (ROOT / "scripts/update-feed.mjs").read_text()
        for real, made_up in (("app.openfall.desktop", self.id), ("https://github.com/NullKindLabs/windwake/releases", self.root)):
            assert script.count(real) == 1
            script = script.replace(real, made_up)
        (self.folder / "feed.mjs").write_text(script)
        (self.folder / "notes.md").write_text("* Faster start by @someone in https://github.com/a/b/pull/1\n")
        run("node", self.folder / "feed.mjs", NEW, self.published, self.folder / "notes.md", env={
            **os.environ, "WINDWAKE_UPDATE_PUBLIC_KEY": self.keys["public"], "WINDWAKE_UPDATE_PRIVATE_KEY": self.keys["private"]})
        return archive

    def prepare(self):
        self.make(OLD, self.installed)
        return self

    def open(self, app=None):
        run("open", "-g", "-n", app or self.installed)
        return self

    def lines(self):
        return [line.split("\t") for line in self.log.read_text().splitlines()]

    def wait(self, what, text="", seconds=25):
        end = time.time() + seconds
        while time.time() < end:
            for line in self.lines():
                if line[3] == what and text in line[4]:
                    return line
            time.sleep(0.05)
        return None

    def story(self):
        return " | ".join(f"{line[0]} {line[3]} {line[4]}" for line in self.lines())

    def version(self):
        return plistlib.loads((self.installed / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]

    def refused(self, reason, label):
        failed = self.wait("phase", "failed")
        check(failed and reason in failed[4] and self.version() == OLD, label, self.story())
        run("codesign", "--verify", "--deep", "--strict", self.installed)

    def clean(self):
        subprocess.run(["pkill", "-f", str(self.folder)], capture_output=True)
        subprocess.run(["defaults", "delete", self.id], capture_output=True)
        register = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        for app in (self.installed, self.folder / "new/Windwake.app"):
            subprocess.run([register, "-u", str(app)], capture_output=True)
        library = Path.home() / "Library"
        for place in ("Caches", "HTTPStorages"):
            shutil.rmtree(library / place / self.id, ignore_errors=True)
        for file in (f"HTTPStorages/{self.id}.binarycookies", f"Preferences/{self.id}.plist"):
            (library / file).unlink(missing_ok=True)


def front():
    return run("lsappinfo", "info", "-only", "bundleid", run("lsappinfo", "front").strip()).strip()


def works(case):
    case.publish()
    case.prepare()
    hold = Path(str(case.log) + ".hold")
    hold.touch()
    mark = lambda app: re.search(r"designated => (.*)", run("codesign", "-d", "-r-", app)).group(1)
    code = lambda app: re.search(r"^CDHash=(\w+)", run("codesign", "-dvvv", app), re.M).group(1)
    old, new = mark(case.installed), code(case.new)
    case.open()
    check(case.wait("found", f"available {NEW}"), "the new version is found", case.story())
    check(case.wait("phase", "waiting task"), "it is downloaded, checked, and waits while a task runs", case.story())
    time.sleep(4)
    check(case.version() == OLD and not case.wait("phase", "restarting", 0.1), "nothing is swapped meanwhile", case.story())
    hold.unlink()
    quiet = time.time()
    restarting = case.wait("phase", "restarting", 120)
    back = case.wait("start", "restarted")
    told = case.wait("told")
    check(back and back[0] == NEW and told and told[4] == f"Windwake is updated to {NEW}.", "it comes back as the new one and says so once", case.story())
    check(case.version() == NEW and code(case.installed) == new, "what is installed is the released app, bit for bit")
    check(mark(case.installed) == old, "the requirement that macOS ties permissions to is the same", mark(case.installed))
    run("codesign", "--verify", "--deep", "--strict", case.installed)
    # Whoever uses this Mac may go to another app meanwhile, so only the made-up one must not be there.
    in_front = case.wait("front")
    check(in_front and in_front[4] == "false" and case.id not in front(), "it does not come to the front", front())
    if restarting and back:
        print(f"INFO waited {float(restarting[2]) - quiet:.1f} s for quiet, away for {float(back[2]) - float(restarting[2]):.1f} s")
    own = [(path, headers) for path, headers in case.server.requests if path.startswith("/works/")]
    print("INFO requests:", ", ".join(path.split("/releases/")[1] for path, _ in own))
    check(sum("If-None-Match" in headers for _, headers in own) == 1, "the second look sends only the mark of the first")
    allowed = {"Host", "Accept", "User-Agent", "Accept-Language", "Accept-Encoding", "Connection", "If-None-Match", "Cache-Control", "Pragma", "Priority"}
    told = {name: value for _, headers in own for name, value in headers.items()}
    check(set(told) <= allowed and "Cookie" not in told, "no request says more than it must", sorted(set(told) - allowed))
    check({headers.get("User-Agent") for _, headers in own} == {"Windwake"}, "nor which version asks", told.get("User-Agent"))


def quit_early(case):
    case.publish()
    case.prepare()
    Path(str(case.log) + ".hold").touch()
    case.open()
    waiting = case.wait("phase", "waiting")
    if not check_now(waiting, case):
        return
    os.kill(int(waiting[1]), 15)
    end = time.time() + 30
    while time.time() < end and case.version() != NEW:
        time.sleep(0.2)
    check(case.version() == NEW, "when Windwake quits while the update waits, it is put in place then", case.story())
    time.sleep(1)
    check(not case.wait("start", "restarted", 0.1), "and is not opened against the user's will")
    case.open()
    check(case.wait("told", "updated"), "the next start says so", case.story())


def check_now(good, case):
    if not good:
        check(False, f"{case.name}: it got as far as waiting", case.story())
    return good


def changed_archive(case):
    archive = case.publish()
    data = bytearray(archive.read_bytes())
    data[len(data) // 2] ^= 1
    archive.write_bytes(data)
    case.prepare().open().refused("refused", "a changed download is refused, and the old app stays whole")


def other_archive(case):
    """Signed well, but by somebody else."""
    archive = case.publish()
    data = (case.published / "appcast.xml").read_bytes()
    other = {**case.keys, **make_keys()}
    mine, case.keys = case.keys, other
    shutil.rmtree(case.new.parent)
    archive.unlink()
    case.publish()
    case.keys = mine
    (case.published / "appcast.xml").write_bytes(data)
    case.prepare().open().refused("refused", "an archive signed with another key is refused")


def changed_feed(case):
    case.publish()
    feed = case.published / "appcast.xml"
    feed.write_text(feed.read_text().replace("Faster", "Slower"))
    case.prepare().open()
    check(case.wait("found", "failed signature"), "a changed list is not used", case.story())


def no_feed(case):
    case.prepare().open()
    check(case.wait("found", "failed noFeed"), "a release without a list is told as it is", case.story())


def current(case):
    case.publish()
    case.make("0.0.9", case.installed)
    case.open()
    check(case.wait("found", "current"), "a newer app is offered nothing older", case.story())


def no_network(case):
    case.root = "http://127.0.0.1:9/releases"
    case.prepare().open()
    check(case.wait("found", "failed offline"), "without a connection it says so", case.story())


def image(case):
    case.publish()
    case.prepare()
    picture, mount = case.folder / "check.dmg", case.folder / "mount"
    run("hdiutil", "create", "-srcfolder", case.home, "-format", "UDRO", picture)
    run("hdiutil", "attach", picture, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount)
    try:
        case.open(mount / "Windwake.app")
        case.refused("diskImage", "from a disk image it says where to put the app")
    finally:
        time.sleep(0.5)
        run("hdiutil", "detach", mount, "-force")


def locked_folder(case):
    case.publish()
    case.prepare()
    case.home.chmod(0o555)
    try:
        case.open().refused("notWritable", "a folder that may not be changed is told at once")
    finally:
        case.home.chmod(0o755)


def coding_agent(case):
    """The small program that a coding agent keeps running lives longer than the app it came with."""
    case.prepare()
    new, program = case.folder / "Windwake.app", case.installed / "Contents/MacOS/Openfall"
    case.make(NEW, new)
    meeting = case.folder.parent / "agent"
    calls, answers = [], []

    def app(times):
        """Stands for the app: tells who called, and answers so many calls."""
        with socket.socket(socket.AF_UNIX) as door:
            meeting.unlink(missing_ok=True)
            door.bind(str(meeting))
            door.listen()
            door.settimeout(10)
            line = door.accept()[0]
            pid, path = line.getsockopt(0, 2, 4), ctypes.create_string_buffer(4096)
            ctypes.CDLL(None).proc_pidpath(int.from_bytes(pid, "little"), path, 4096)
            with line, line.makefile("rwb") as wire:
                for _ in range(times):
                    call = json.loads(wire.readline())
                    calls.append((int.from_bytes(pid, "little"), path.value.decode(), call["client"], call["tool"]))
                    wire.write(json.dumps({"id": call["id"], "text": "seen " + call["tool"]}).encode() + b"\n")
                    wire.flush()

    bridge = subprocess.Popen([program, "--mcp"], env={**os.environ, "WINDWAKE_CHECK_SOCKET": str(meeting)},
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def ask(number, method, **parameters):
        return json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": parameters}).encode() + b"\n"

    def say(data):
        bridge.stdin.write(data)
        bridge.stdin.flush()

    def hear(count):
        for _ in range(count):
            answers.append(json.loads(bridge.stdout.readline())["id"])

    stop = threading.Timer(20, bridge.kill)
    stop.start()
    try:
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            first = pool.submit(app, 1)
            while not meeting.exists():
                time.sleep(0.01)
            say(ask(1, "initialize", protocolVersion="2025-06-18", clientInfo={"name": "check-agent"}))
            say(ask(2, "tools/call", name="look", arguments={"goal": "a"}))
            hear(2)
            first.result()
            case.installed.rename(case.folder / "gone.app")
            new.rename(case.installed)
            shutil.rmtree(case.folder / "gone.app")
            meeting.unlink()
            second = pool.submit(app, 2)
            while not meeting.exists():
                time.sleep(0.01)
            last = ask(5, "tools/call", name="done", arguments={})
            say(ask(3, "tools/call", name="look", arguments={}) + ask(4, "ping") + last[:20])
            time.sleep(0.3)
            say(last[20:])
            hear(3)
            second.result()
        check(sorted(answers) == [1, 2, 3, 4, 5] and [call[3] for call in calls] == ["look", "look", "done"],
              "a coding agent goes on after an update, and nothing it asked is lost or done twice", (answers, calls))
        check({call[:3] for call in calls} == {(bridge.pid, str(program), "check-agent")},
              "it talks to the new version as the same program", calls)
    finally:
        stop.cancel()
        bridge.kill()


def make_keys():
    text = run("node", "-e", """
      const { publicKey, privateKey } = require("node:crypto").generateKeyPairSync("ed25519");
      const last = (key, type) => key.export({ format: "der", type }).subarray(-32).toString("base64");
      console.log(JSON.stringify({ public: last(publicKey, "spki"), private: last(privateKey, "pkcs8") }));""")
    return json.loads(text)


def main():
    if sys.platform != "darwin":
        raise SystemExit("error: this runs on a Mac")
    app = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / ".build/Windwake.app").resolve()
    if b"WINDWAKE_CHECK_UPDATE" not in (app / "Contents/MacOS/Openfall").read_bytes():
        raise SystemExit(f"error: {app} is no debug build")
    ways = [works, quit_early, changed_archive, other_archive, changed_feed, no_feed, current, no_network, image, locked_folder, coding_agent]
    with tempfile.TemporaryDirectory(prefix="windwake-update-") as name:
        base = Path(name).resolve()
        (base / "server").mkdir()
        identity = Identity(base)
        server, keys = Releases(base / "server"), make_keys()
        cases = [Scenario(base, way.__name__.replace("_", "-"), app, identity, server, keys) for way in ways]
        try:
            # The one that looks at the time and at what is in front goes alone.
            works(cases[0])
            with concurrent.futures.ThreadPoolExecutor(5) as pool:
                for done in [pool.submit(way, case) for way, case in zip(ways[1:], cases[1:])]:
                    done.result()
        finally:
            for case in cases:
                case.clean()
            identity.remove()
    if failures:
        raise SystemExit(f"{len(failures)} check(s) failed")
    print("PASS update check")


main()
