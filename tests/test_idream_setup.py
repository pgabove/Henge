#!/usr/bin/env python3
"""tools/idream-setup.sh from start to end, with host/share.c itself as the app and stand-ins for macOS's own tools.

    test_idream_setup.py SHARE_HOST TEST_SHARE_SETUP [name of a case ...]

The script runs unchanged but for its paths, which point into a folder of the test's, and its waits, which are short.
The stand-ins keep the state of a small Mac there: who is logged in, launchd's jobs, settings, processes."""
import json
import os
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.join(HERE, "..", "tools")
NAMES = ("stat pgrep launchctl defaults systemsetup notifyutil PlistBuddy sysctl sw_vers killall chown sudo umount id sleep "
         "date csrutil dscl").split()


TCC = "Library/Application Support/com.apple.TCC/TCC.db"  # there: whoever asks has Full Disk Access


# ---- the stand-ins: this file under another name ----

def stand_in(name, args):
    t = os.environ["FAKE_MAC"]
    path = lambda *p: os.path.join(t, *p)

    def load(what, default):
        try:
            with open(path(what)) as f:
                return json.load(f)
        except FileNotFoundError:
            return default

    def save(what, value):
        with open(path(what + "." + str(os.getpid())), "w") as f:
            json.dump(value, f)
        os.replace(f.name, path(what))

    def note(text):
        with open(path("calls"), "a") as f:
            f.write(text + "\n")

    with open(path("console")) as f:
        console = f.read().strip()
    procs = load("procs", {})  # name -> [uid, pid]
    note(name + " " + " ".join(args))

    if name == "sleep":
        time.sleep(float(args[0]) * 0.02)
    elif name == "date":
        os.execv("/bin/date", ["date"] + args)
    elif name == "id":
        print({"_locationd": 205, "tester": 501}.get(args[1], 0) if len(args) > 1 else 0)
    elif name == "stat":
        assert args[0] == "-f"
        print(console if args[1] == "%Su" else 501 if "/tester" in args[2] else 0)
    elif name == "sw_vers":
        print("27.3.1")
    elif name == "sysctl":
        print(load("boot", "BOOT-1"))
    elif name == "pgrep":
        uid = int(args[args.index("-u") + 1]) if "-u" in args else None
        found = procs.get(args[-1])
        if not found or (uid is not None and found[0] != uid):
            return 1
        print(found[1])
    elif name == "killall":
        if args[-1] in procs:
            procs[args[-1]][1] += 1
            save("procs", procs)
    elif name == "sudo":
        while args[0].startswith("-"):
            args = args[2:] if args[0] == "-u" else args[1:]
        os.execvp(args[0], args)
    elif name == "systemsetup":  # knows few zones, and is back before it is done
        zone = args[1]
        if zone not in ("America/New_York", "America/Los_Angeles", "Europe/Paris"):
            print("%s is not a valid timezone." % zone)
            return 1
        link = path("etc/localtime")
        os.unlink(link)
        if os.fork() == 0:
            time.sleep(0.03)
            os.symlink(path("var/db/timezone/zoneinfo", zone), link)
            os._exit(0)
    elif name == "defaults":
        store = load("defaults", {})
        if args[0] == "-currentHost":
            args = ["byhost:" + a if i == 1 else a for i, a in enumerate(args[1:])]
        verb, domain, key = args[0], args[1], args[2] if len(args) > 2 else None
        if verb != "read" and domain == "byhost:com.apple.locationd":
            in_session, access = os.environ.get("FAKE_SESSION") == "205", os.path.exists(path(TCC))
            if not (access and not in_session or in_session and load("refuse", "") != "the session"):
                sys.stderr.write("Could not write domain com.apple.locationd; exiting\n")
                return 1
        have = store.setdefault(domain, {})
        if verb == "read" and key is None:
            if not have:
                return 1
            print("{\n" + "".join("    %s = %s;\n" % kv for kv in sorted(have.items())) + "}")
        elif verb == "read":
            if key not in have:
                sys.stderr.write("The domain/default pair of (%s, %s) does not exist\n" % (domain, key))
                return 1
            print(have[key])
        elif verb == "write":
            if load("refuse", "") == key:
                return 1
            have[key] = {"true": 1, "false": 0}[args[4]] if args[3] == "-bool" else args[4]
            save("defaults", store)
        elif verb == "delete":
            if have.pop(key, None) is None:
                return 1
            save("defaults", store)
    elif name == "PlistBuddy":
        command, key, value = (args[1].split(None, 2) + ["", ""])[:3]
        try:
            with open(args[2], "rb") as f:
                plist = plistlib.load(f)
        except FileNotFoundError:
            if command != "Add":
                return 1
            plist = {}
        keys = key.strip(":").split(":")
        at = plist
        for k in keys[:-1]:
            if k not in at:
                return 1
            at = at[k]
        if command == "Print":
            if keys[-1] not in at:
                return 1
            print(str(at[keys[-1]]).lower())
            return 0
        if (command == "Add") == (keys[-1] in at):
            return 1
        if command == "Delete":
            del at[keys[-1]]
        else:
            at[keys[-1]] = {} if value == "dict" else value.endswith("true")
        with open(args[2], "wb") as f:
            plistlib.dump(plist, f)
    elif name == "launchctl":
        jobs = load("jobs", {})  # domain/label -> program
        verb = args[0]
        if verb == "asuser":
            os.environ["FAKE_SESSION"] = args[1]
            os.execvp(args[2], args[2:])
        if verb == "bootstrap":
            with open(args[2], "rb") as f:
                plist = plistlib.load(f)
            job, gui = args[1] + "/" + plist["Label"], args[1].startswith("gui/")
            if job in jobs or (gui and (console != "tester" or args[1] != "gui/501")):
                return 5
            jobs[job] = plist["ProgramArguments"][-1 if gui else 1]
            if gui:
                procs["henge-agent"] = [501, os.getpid()]
        elif verb == "bootout":
            if jobs.pop(args[1], None) is None:
                return 3
            if args[1].endswith("com.henge.agent"):
                procs.pop("henge-agent", None)
        elif verb == "print":
            if args[1] not in jobs:
                return 113
            print("%s = {\n\tprogram = %s\n}" % (args[1], jobs[args[1]]))
            return 0
        elif verb == "kickstart":
            if args[-1] not in jobs:
                return 113
            procs["henge-agent"] = [501, os.getpid()]
        save("jobs", jobs)
        save("procs", procs)
    return 0


# ---- the Mac and the app ----

class Mac:
    ZONES = "America/New_York America/Los_Angeles Europe/Paris Asia/Kolkata".split()

    def __init__(self, shell, share_host, plist_tool):
        self.t = tempfile.mkdtemp(prefix="mac.")
        self.share_host, self.plist_tool, self.shell = share_host, plist_tool, shell
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        self.port = s.getsockname()[1]
        s.close()
        for d in ("bin", "etc", "folder", "app", "Library/Preferences/FeatureFlags/Domain", "Library/LaunchDaemons",
                  "Library/Application Support", "Library/LaunchAgents", "Users/Shared", "Users/tester/Library/LaunchAgents"):
            os.makedirs(self.path(d))
        for z in self.ZONES:
            os.makedirs(os.path.dirname(self.path("var/db/timezone/zoneinfo", z)), exist_ok=True)
            self.write("var/db/timezone/zoneinfo/" + z, z)
        for n in NAMES:
            self.write("bin/" + n, "#!%s -B\nimport runpy, sys\nsys.argv[1:1] = [%r]\nrunpy.run_path(%r, run_name='stand_in')\n"
                       % (sys.executable, n, os.path.abspath(__file__)))
            os.chmod(self.path("bin", n), 0o755)
        os.symlink(shutil.which(shell[0]), self.path("bin/theshell"))
        self.write("bin/sh", '#!/bin/sh\nexec "%s" %s "$@"\n' % (self.path("bin/theshell"), " ".join(shell[1:])))
        os.chmod(self.path("bin/sh"), 0o755)
        self.console("_mbsetupuser")
        self.write("procs", json.dumps({"WindowServer": [88, 150], "locationd": [205, 141]}))
        self.set_zone("America/Los_Angeles")
        self.app_files()
        self.host = self.job = None
        self.env = {"PATH": self.path("bin") + ":/usr/bin:/bin", "FAKE_MAC": self.t}

    def path(self, *p):
        return os.path.join(self.t, *p)

    def write(self, name, text):
        with open(self.path(name), "w") as f:
            f.write(text)

    def read(self, name):
        try:
            with open(self.path(name)) as f:
                return f.read()
        except FileNotFoundError:
            return None

    def here(self, text):
        """A script with this Mac's folder for its paths, and with short waits."""
        text = re.sub(r"(?<![\w}$.*/%])/(Library|Users|var/db|etc)/", lambda m: self.path(m.group(1)) + "/", text)
        for a, b in ((r"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "PATH=" + self.path("bin") + ":/usr/bin:/bin"),
                     (r"/usr/libexec/PlistBuddy", "PlistBuddy"), (r"/bin/sh\b(?!\n#)", self.path("bin/sh")),
                     (r"http://10\.0\.2\.4", "http://127.0.0.1:%d" % self.port),
                     (r"follow 300", "follow 3"), (r"follow 10\b", "follow 1"), (r"\+ 300\)", "+ 15)"),
                     (r"AT_TIME \+ 120", "AT_TIME + 2"), (r"-le 120", "-le 2")):
            text = re.sub(a, b, text)
        return text

    def app_files(self, version=1):
        with open(os.path.join(TOOLS, "idream-setup.sh")) as f:
            self.write("app/idream-setup.sh", self.here(f.read()) + "# version %d\n" % version)
        with open(os.path.join(TOOLS, "native-touch.sh")) as f:
            self.write("app/native-touch.sh", self.here(f.read()))
        subprocess.run(["gzip", "-n"], input=b"agent %d" % version, stdout=open(self.path("app/henge-agent.gz"), "wb"), check=True)

    def console(self, user):
        self.write("console", user)

    def procs(self, **changes):
        p = json.loads(self.read("procs"))
        p.update(changes)
        self.write("procs", json.dumps({k: v for k, v in p.items() if v}))

    def login(self):
        self.console("tester")
        self.procs(Dock=[501, 400])

    def set_zone(self, zone):
        link = self.path("etc/localtime")
        if os.path.lexists(link):
            os.unlink(link)
        os.symlink(self.path("var/db/timezone/zoneinfo", zone), link)

    def zone(self):
        try:
            return os.readlink(self.path("etc/localtime")).split("/zoneinfo/")[1]
        except FileNotFoundError:  # for a moment, while systemsetup is at it
            return None

    def defaults(self, domain, **values):
        domain = domain if domain.startswith("byhost") or domain == "com.apple.timed" else self.path("Library/Preferences", domain)
        store = json.loads(self.read("defaults") or "{}")
        if values:
            store.setdefault(domain, {}).update(values)
            self.write("defaults", json.dumps(store))
        return store.get(domain, {})

    def forget(self, domain, key):
        store = json.loads(self.read("defaults"))
        del store[self.path("Library/Preferences", domain)][key]
        self.write("defaults", json.dumps(store))

    def jobs(self):
        return json.loads(self.read("jobs") or "{}")

    def calls(self, start):
        return [c for c in (self.read("calls") or "").splitlines() if c.startswith(start)]

    # the app
    def host_up(self, *commands):
        self.host = subprocess.Popen([self.share_host, "127.0.0.1", str(self.port), self.path("folder"), self.path("app/henge-agent.gz")],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(self.path("host.err"), "a"), text=True,
                                     env=dict(os.environ, HV_SHARE_LOG="1"))
        assert self.host.stdout.readline() == "ok\n", self.read("host.err")
        for c in commands:
            self.tell(c)

    def tell(self, command):
        self.host.stdin.write(command + "\n")
        self.host.stdin.flush()
        lines = []
        if command in ("status", "seen"):
            while (line := self.host.stdout.readline()) != ".\n":
                assert line, "the host is gone"
                lines.append(line)
            return "".join(lines)
        assert self.host.stdout.readline() == "ok\n"

    def host_down(self):
        if self.host:
            self.tell("seen")
            self.host.stdin.close()
            self.host.wait()
            self.host = None

    def status(self):
        return dict(line.split(": ", 1) for line in self.tell("status").splitlines() if ": " in line)

    def requests(self, what):
        return (self.read("host.err") or "").count("share: " + what)

    # the Mac's start: launchd runs the daemon just as the app wrote it
    def start(self):
        plist = plistlib.loads(self.here(subprocess.run([self.plist_tool, "daemon"], stdout=subprocess.PIPE, check=True, text=True).stdout
                                         ).encode())
        assert plist["Label"] == "com.idream.setup" and plist["RunAtLoad"] is True
        self.job = subprocess.Popen(plist["ProgramArguments"], env=self.env, stdin=subprocess.DEVNULL, start_new_session=True,
                                    stdout=open(self.path("daemon.out"), "a"), stderr=subprocess.STDOUT)

    def stop(self):
        if self.job:
            try:
                os.killpg(self.job.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            self.job.wait()
            self.job = None

    def shut_down(self):
        """The Mac goes off: its processes and jobs end, and what is on its disk stays."""
        self.stop()
        self.host_down()
        self.write("procs", json.dumps({"WindowServer": [88, 150], "locationd": [205, 141]}))
        self.write("jobs", "{}")
        self.write("boot", json.dumps("BOOT-" + str(time.time())))
        self.write("Users/Shared/idream-native-touch.log", "")
        self.console("root")

    def run(self, how, script=None):
        text = open(script).read() if script else None
        r = subprocess.run([self.path("bin/sh")] + how, env=self.env, input=text, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
        return r.returncode, r.stdout

    def touch_says(self, word):
        self.write("Users/Shared/idream-native-touch.log", "[12-31 01:02:03] RESULT: %s\n" % word)

    def until(self, what, f, seconds=40):
        end = time.time() + seconds
        while time.time() < end:
            if f():
                return
            time.sleep(0.1)
        raise AssertionError("%s: %s\n%s\n%s" % (what, self.host and self.status(), self.read("Users/Shared/idream-setup.log"), self.read("daemon.out")))

    def end(self):
        self.stop()
        if self.host:
            self.host.kill()
            self.host.wait()
        shutil.rmtree(self.t)


FLAGS = "Library/Preferences/FeatureFlags/Domain/backboardd.plist"
DIR = "Library/Application Support/iDream/"
OFF = dict.fromkeys("AutomaticCheckEnabled AutomaticDownload AutomaticallyInstallMacOSUpdates ConfigDataInstall CriticalUpdateInstall SplatEnabled".split(), 0)


def switch_on(m):
    """macOS's switch for the touchscreen, as the app writes it before the first start."""
    m.write(FLAGS, subprocess.run([m.plist_tool, "flag"], stdout=subprocess.PIPE, text=True, check=True).stdout)


def new_mac(m):
    """A Mac as the installer leaves it, up to its desktop."""
    switch_on(m)
    m.start()
    time.sleep(1)  # nothing answers yet
    m.host_up("zone America/New_York", "location 40.7128 -74.006 20")
    m.until("waits for the login", lambda: m.status().get("setup") == "waiting for someone to log in")
    assert m.zone() == "America/New_York"
    assert m.status()["agent"] == "ready for the next login" and "gui/501/com.henge.agent" not in m.jobs()
    assert m.read(DIR + "henge-agent") == "agent 1" and not m.read(DIR + "setup/timezone")
    assert "system/com.idream.nativetouch" in m.jobs() and not m.read(DIR + "setup/restart")
    assert plistlib.loads(m.read("Library/LaunchAgents/com.henge.agent.plist").encode())["ProgramArguments"] == [m.path(DIR + "henge-agent")]
    assert not m.defaults("byhost:com.apple.locationd")
    # Setup Assistant has ideas of its own, and one comes late.
    m.set_zone("America/Los_Angeles")
    m.defaults("com.apple.timezone.auto", Active=1)
    m.defaults("com.apple.timed", TMAutomaticTimeZoneEnabled=1)
    m.defaults("com.apple.SoftwareUpdate", AutomaticDownload=1)
    m.login()
    m.until("runs", lambda: m.status().get("agent") == "running")
    m.until("zone", lambda: m.zone() == "America/New_York")
    assert m.defaults("com.apple.timezone.auto")["Active"] == 0
    assert m.defaults("com.apple.timed")["TMAutomaticTimeZoneEnabled"] == 0 and len(m.calls("killall timed")) == 1
    assert m.status()["setup"] == "working" and m.status()["touch"] == "working"
    m.set_zone("America/Los_Angeles")
    m.until("the late one", lambda: m.zone() == "America/New_York")
    m.touch_says("PASS")
    m.until("done", lambda: m.status() == {"setup": "done", "macos": "27.3.1", "timezone": "America/New_York", "updates": "off", "agent": "running",
                                           "touch": "PASS", "location": "set"})
    assert m.defaults("com.apple.SoftwareUpdate") == OFF and m.defaults("com.apple.commerce") == {"AutoUpdate": 0}
    d = m.defaults("byhost:com.apple.locationd")
    assert (d["LocationServicesEnabled"], d["AllowSimulatedLocations"], d["SimulatedLocationLatitude"], d["SimulatedLocationLongitude"],
            d["SimulatedLocationAccuracy"], d["SimulatedLocationType"]) == (1, 1, "40.71280000", "-74.00600000", "20.00", "1")
    assert len(m.calls("killall locationd")) == 1
    m.defaults("com.apple.timed", TMAutomaticTimeZoneEnabled=1)  # and one more comes late
    m.until("the first minutes are over", lambda: m.defaults("com.apple.timed")["TMAutomaticTimeZoneEnabled"] == 0)
    time.sleep(1)


def next_start(m):
    """The same Mac the next day: what was picked on it stays, and it hardly does anything."""
    new_mac(m)
    m.set_zone("Europe/Paris")
    m.forget("com.apple.SoftwareUpdate", "AutomaticCheckEnabled")  # as macOS 27 does
    m.shut_down()
    m.app_files()
    m.write("calls", "")
    m.host_up("zone America/New_York", "location 40.713 -74.0061 20")
    m.start()
    m.until("waits", lambda: m.status().get("setup") == "waiting for someone to log in")
    m.login()
    m.until("runs", lambda: m.status().get("agent") == "running")
    m.touch_says("PASS")
    m.until("done", lambda: m.status().get("setup") == "done")
    assert m.status()["timezone"] == "Europe/Paris, picked on the Mac" and m.zone() == "Europe/Paris"
    assert not m.calls("systemsetup") and not m.calls("defaults write") and not m.calls("killall")
    time.sleep(1)
    asked, ran = m.requests(""), len(m.calls(""))
    time.sleep(7)  # two and a half of the long waits, which are 3 s here and 300 s on a Mac
    assert m.requests("") - asked <= 3 and len(m.calls("")) - ran <= 12, (m.requests("") - asked, m.calls("")[ran:])
    # The iPad travels, to a zone that systemsetup doesn't know.
    m.tell("zone Asia/Kolkata")
    m.until("follows", lambda: m.zone() == "Asia/Kolkata" and m.status()["timezone"] == "Asia/Kolkata")
    m.tell("location 22.57 88.36 20")
    m.until("follows", lambda: m.defaults("byhost:com.apple.locationd")["SimulatedLocationLatitude"] == "22.57000000")
    m.tell("location 22.571 88.361 20")
    time.sleep(4)
    assert m.defaults("byhost:com.apple.locationd")["SimulatedLocationLatitude"] == "22.57000000" and len(m.calls("killall locationd")) == 1


def logs_out(m):
    """native-touch.sh says so when the window server is another one, and the app hears both that and the next login."""
    switch_on(m)
    m.login()
    m.host_up("zone America/Los_Angeles", "location 1 2 3")
    m.start()
    m.touch_says("PASS")
    m.until("done", lambda: m.status().get("setup") == "done")
    m.touch_says("waiting for someone to log in")
    m.until("logged out", lambda: m.status()["touch"] == "waiting for someone to log in")
    m.touch_says("PASS")
    m.until("back", lambda: m.status()["touch"] == "PASS" and m.status()["setup"] == "done")


def no_shared_folder(m):
    """The first start may come here before macOS has made /Users/Shared. There is no log then, and that is all."""
    shutil.rmtree(m.path("Users/Shared"))
    m.host_up("zone America/New_York")
    m.start()
    m.until("goes on", lambda: m.status().get("setup") == "waiting for someone to log in")
    assert m.zone() == "America/New_York"


def another_app(m):
    """The app is closed and a newer one opens, while the Mac goes on where it was."""
    new_mac(m)
    m.host_down()
    m.app_files(version=2)
    time.sleep(1)
    m.write("calls", "")
    m.host_up("zone America/New_York", "location 40.7128 -74.006 20")
    m.until("done again", lambda: m.status().get("setup") == "done")
    assert m.read(DIR + "henge-agent") == "agent 2" and m.read(DIR + "idream-setup.sh").endswith("# version 2\n")
    assert len(m.calls("launchctl kickstart -k gui/501/com.henge.agent")) == 1
    assert not m.calls("killall") and not m.calls("systemsetup")
    assert "Going on with that one" in m.read("Users/Shared/idream-setup.log")


def no_host(m):
    """Nothing answers at the start: the copy from last time runs, and takes up where the app comes back."""
    switch_on(m)
    m.start()
    m.job.wait(60)  # none from last time: it ends
    assert not os.path.exists(m.path(DIR + "idream-setup.sh")) and not os.listdir(m.path(DIR))
    shutil.copy(m.path("app/idream-setup.sh"), m.path(DIR))
    m.login()
    m.start()
    m.until("runs the copy", lambda: "start of the Mac" in (m.read("Users/Shared/idream-setup.log") or ""), 60)
    m.host_up("zone America/New_York")
    m.until("takes up", lambda: m.status().get("agent") == "running")
    assert m.status()["location"] == "waiting for the iPad"
    m.until("touch doesn't say anything", lambda: m.status().get("touch") == "no answer")
    assert m.status()["setup"] == "problem with touch"


def earlier_idream(m):
    """A Mac from before, set up by hand, and the command in Terminal."""
    own = "Users/tester/Library/"
    os.makedirs(m.path(own + "Application Support/Henge"))
    m.write(own + "Application Support/Henge/henge-agent", "old")
    m.write(own + "LaunchAgents/com.henge.agent.plist", "old")
    m.write("jobs", json.dumps({"gui/501/com.henge.agent": m.path(own + "Application Support/Henge/henge-agent")}))
    m.login()
    m.procs(**{"henge-agent": [501, 77]})
    m.defaults("com.apple.SoftwareUpdate", AutomaticCheckEnabled=1, AutomaticDownload=0)
    m.defaults("com.apple.timed", TMAutomaticTimeZoneEnabled=1)
    m.host_up("zone Asia/Kolkata", "location 22.57 88.36 20")
    code, out = m.run(["-s"], m.path("app/idream-setup.sh"))
    assert code == 0 and out.rstrip().endswith("RESULT: DONE. Restart the Mac once for touch."), out
    assert m.status()["touch"] == "restart once" and m.status()["setup"] == "restart the Mac once"
    assert m.jobs()["gui/501/com.henge.agent"] == m.path(DIR + "henge-agent")
    assert m.read(own + "LaunchAgents/com.henge.agent.plist") is None and not os.path.exists(m.path(own + "Application Support/Henge"))
    assert m.zone() == "Asia/Kolkata" and "system/com.idream.setup" in m.jobs()
    assert m.read("Library/LaunchDaemons/com.idream.setup.plist") == subprocess.run([m.plist_tool, "daemon"], stdout=subprocess.PIPE, text=True).stdout
    # After the restart.
    m.shut_down()
    m.host_up("zone Asia/Kolkata")
    m.login()
    m.start()
    m.until("no more restart", lambda: m.status().get("touch") == "working")
    m.touch_says("OFF. The window server went down soon after, twice. Run the setup command again to retry.")
    m.until("says so", lambda: m.status().get("setup") == "problem with touch" and m.status()["touch"].startswith("OFF."))
    # Someone takes native touch out: it stays out, until the command runs again.
    assert m.run([m.path(DIR + "native-touch.sh"), "undo"])[0] == 0
    m.stop()
    m.start()
    m.until("stays out", lambda: m.status().get("touch") == "taken out on the Mac")
    m.stop()
    m.run(["-s"], m.path("app/idream-setup.sh"))
    assert os.path.exists(m.path(DIR + "native-touch.sh"))
    # Everything back as it was.
    m.run([m.path(DIR + "idream-setup.sh"), "undo"])
    assert m.defaults("com.apple.timed") == {"TMAutomaticTimeZoneEnabled": 1} and m.defaults("com.apple.timezone.auto") == {}
    assert m.defaults("com.apple.SoftwareUpdate") == {"AutomaticCheckEnabled": 1, "AutomaticDownload": 0}


def taken_out(m):
    """Off on the iPad, off on the Mac, and all of it taken out again."""
    new_mac(m)
    before = {"LocationServicesEnabled": 0, "CLSilo.Version": 1}
    m.tell("allow 0")
    m.until("off", lambda: m.status().get("location") == "off on the iPad")
    assert not m.defaults("byhost:com.apple.locationd")
    m.defaults("byhost:com.apple.locationd", **before)
    m.tell("allow 1")
    m.until("on", lambda: m.status().get("location") == "set")
    m.defaults("byhost:com.apple.locationd", LocationServicesEnabled=0)  # in System Settings, and then the iPad moves
    m.tell("location 41.85 -87.65 20")
    m.until("stays off", lambda: m.status().get("location") == "off in System Settings")
    assert m.defaults("byhost:com.apple.locationd")["LocationServicesEnabled"] == 0
    m.defaults("byhost:com.apple.locationd", LocationServicesEnabled=1)
    m.tell("location 40.7128 -74.006 20")
    m.until("on again", lambda: m.status().get("location") == "set")
    m.defaults("byhost:com.apple.locationd", LocationServicesEnabled=0)
    m.tell("updates keep")
    m.until("as they were", lambda: m.status().get("updates") == "as macOS has them")
    m.until("stays off", lambda: m.status().get("location") == "off in System Settings")
    m.tell("location 48.85 2.35 20")
    time.sleep(4)
    assert m.defaults("byhost:com.apple.locationd")["LocationServicesEnabled"] == 0
    assert m.defaults("com.apple.SoftwareUpdate") == {} and m.defaults("com.apple.commerce") == {}
    m.stop()
    assert m.run([m.path(DIR + "idream-setup.sh"), "check"])[0] == 0
    code, out = m.run([m.path(DIR + "idream-setup.sh"), "undo"])
    assert code == 0 and m.defaults("byhost:com.apple.locationd") == before, m.defaults("byhost:com.apple.locationd")
    assert not os.path.exists(m.path(DIR)) and not os.listdir(m.path("Library/LaunchDaemons")) and not os.listdir(m.path("Library/LaunchAgents"))
    assert m.jobs() == {} and plistlib.loads(m.read(FLAGS).encode()) == {}
    assert os.listdir(m.path("Users/Shared")) == ["idream-native-touch.log"], os.listdir(m.path("Users/Shared"))


def refusals(m):
    """macOS doesn't take a zone or a position: that is what it says, and it doesn't try without end."""
    m.login()
    m.write("refuse", json.dumps("SimulatedLocationLongitude"))
    m.host_up("zone Mars/Olympus", "location 1 2 3")
    m.start()
    m.touch_says("PASS")
    m.until("says so", lambda: m.status().get("location") == "needs Full Disk Access")
    s = m.status()
    assert s["setup"] == "problem with timezone location" and s["timezone"] == "America/Los_Angeles, because macOS did not take Mars/Olympus"
    n = len(m.calls("defaults -currentHost write"))
    time.sleep(8)
    assert len(m.calls("defaults -currentHost write")) == n and not m.calls("killall")
    # The command in Terminal says what to do, and with that done it works.
    code, out = m.run([m.path(DIR + "idream-setup.sh")])
    assert "Privacy & Security > Full Disk Access" in out and "RESULT: PARTLY DONE, problem with timezone location." in out, out
    m.stop()
    os.makedirs(os.path.dirname(m.path(TCC)))
    m.write(TCC, "SQLite")
    code, out = m.run([m.path(DIR + "idream-setup.sh")])
    assert "location: macOS did not take it" in out and "Full Disk Access" not in out, out
    m.write("refuse", json.dumps("the session"))
    code, out = m.run([m.path(DIR + "idream-setup.sh")])
    assert "location: set" in out and m.defaults("byhost:com.apple.locationd")["SimulatedLocationLongitude"] == "2.00000000", out
    m.host_down()
    m.stop()
    m.shell = None
    assert m.run(["-s"], m.path("app/idream-setup.sh"))[1].rstrip().endswith("Update iDream on the iPad, restart the Mac, and try this again.")


CASES = [new_mac, next_start, logs_out, no_shared_folder, another_app, no_host, earlier_idream, taken_out, refusals]


def main():
    share_host, plist_tool = (os.path.abspath(p) for p in sys.argv[1:3])
    only, failed = sys.argv[3:], 0
    shells = [s for s in (["dash"], ["bash", "--posix"]) if shutil.which(s[0])]
    for shell in shells:
        for case in CASES:
            if only and case.__name__ not in only:
                continue
            mac, t = Mac(shell, share_host, plist_tool), time.time()
            try:
                case(mac)
                print("ok    %s, %s (%.0f s)" % (case.__name__, shell[0], time.time() - t))
            except (AssertionError, OSError, KeyError, subprocess.SubprocessError) as e:
                failed += 1
                import traceback
                print("FAIL  %s, %s" % (case.__name__, shell[0]))
                traceback.print_exc()
            finally:
                mac.end()
    sys.exit(failed != 0)


if __name__ == "stand_in":
    sys.exit(stand_in(sys.argv[1], sys.argv[2:]))
if __name__ == "__main__":
    main()
