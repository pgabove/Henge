#!/bin/bash
# Lab: how Apple's restore program makes the Data volume: messages in the program itself, read from Apple's image (only the parts needed), nothing kept.
cd "$(dirname "$0")"; exec 2>&1; . ./params; W=/tmp/r; mkdir -p $W; sw_vers | tr '\n' ' '; echo
bash ./check.sh | sed "s/^/check: /"
python3 - "${IPSW:-https://updates.cdn-apple.com/2026FallFCS/b4fd2908-58c9-4027-b19b-0a631089ba22/UniversalMac_27.3.1_26C91_Restore.ipsw}" $W <<'P' || exit 1
import io, plistlib, subprocess, sys, zipfile
url, W = sys.argv[1:]
class R(io.RawIOBase):
    def __init__(s):
        h = subprocess.run(['curl', '-fsSI', url], capture_output=True, text=True).stdout.lower(); s.n = int([l for l in h.splitlines() if l.startswith('content-length')][-1].split()[1]); s.p = 0
    def seekable(s): return True
    def readable(s): return True
    def tell(s): return s.p
    def seek(s, o, w=0): s.p = o if w == 0 else s.p + o if w == 1 else s.n + o; return s.p
    def read(s, k=-1):
        if k < 0: k = s.n - s.p
        k = min(k, s.n - s.p)
        if k <= 0: return b''
        d = subprocess.run(['curl', '-fsS', '--retry', '4', '-r', '%d-%d' % (s.p, s.p + k - 1), url], capture_output=True).stdout; s.p += len(d); return d
    def readinto(s, b):
        d = s.read(len(b)); b[:len(d)] = d; return len(d)
z = zipfile.ZipFile(io.BufferedReader(R(), 8 << 20)); m = plistlib.loads(z.read('BuildManifest.plist')); done = set()
for b in m['BuildIdentities']:
    i = b['Info']
    if 'vma2' not in i.get('DeviceClass', ''): continue
    print(i.get('DeviceClass'), i.get('RestoreBehavior'), i.get('Variant'), sorted(b['Manifest'])[:200])
    p = b['Manifest']['RestoreRamDisk']['Info']['Path']
    if i.get('RestoreBehavior') != 'Erase' or p in done: continue
    done.add(p); d = z.read(p); print(p, len(d), d[:16].hex()); k = d.find(b'\x04\x84'); n = int.from_bytes(d[k+2:k+6], 'big'); open(W + '/%d.dmg' % len(done), 'wb').write(d[k+6:k+6+n]); print('payload', n, d[k+6:k+22].hex())
P
for d in $W/*.dmg; do hdiutil attach -readonly -nobrowse -mountpoint $W/m $d | tail -2; ls $W/m $W/m/usr/local/bin $W/m/usr/sbin | head -80 | tr '\n' ' '; echo
 for b in $(find $W/m/usr -type f \( -name 'restored*' -o -name '*datavol*' -o -name 'asr' -o -name 'apfs_*' \) ); do echo "== $b"; done
 for b in $W/m/usr/local/bin/restored_external $W/m/usr/libexec/restored $(find $W/m -name 'libRestore*' -type f 2>/dev/null); do [ -f $b ] || continue; echo "=== $b"; strings -a -n 5 $b | grep -iE 'data.?volume|template|newfs|firmlink|LaunchDaemons|mtree|chflags|FeatureFlags|^/Library|populat|volume.?group|encrypt|protect|snapshot|firstboot|first boot|user data|unmount|system.volumes' | sort -u | cut -c1-220 | head -${LINES_MAX:-260}; done
 hdiutil detach $W/m >/dev/null; done
echo "=== template on this Mac"; T=/System/Library/Templates/Data; find -x $T | wc -l; ls -leO@d $T; ls -leO@ $T; ls -leO@ $T/Library; ls -leO@ $T/Library/LaunchDaemons $T/Library/Preferences $T/private/var/db | head -80
echo "=== the same on this Mac's own Data volume"; D=/System/Volumes/Data; ls -leO@d $D $D/Library $D/Library/LaunchDaemons $D/Library/Preferences $D/private $D/private/var $D/private/var/db; ls -leO@ $D
sudo find -x $D -flags +sunlnk -o -flags +restricted 2>/dev/null | head -20
