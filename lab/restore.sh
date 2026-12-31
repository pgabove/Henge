#!/bin/bash
# Lab: installs macOS the way the app does (the same engine and restore code, on GitHub's Mac), so that there is a Data
# volume nobody ever booted from; puts the two files on it; starts that Mac. Everything of Apple's stays on the runner.
cd "$(dirname "$0")/.."; T=$PWD; L=$T/lab; exec 2>&1; . lab/params
W=/tmp/w; mkdir -p $W; H=$T/build/hengevm
log() { echo "[$(date +%T)] $*"; }
al() { perl -e "alarm shift; exec @ARGV" "$@"; }
sw_vers | tr '\n' ' '; echo; sysctl hw.ncpu hw.memsize machdep.cpu.brand_string kern.hv_support; df -h /tmp | tail -1
find . -name "*.sh" -exec chmod +x {} +; sudo rm -rf /Library/Android ~/Library/Android /usr/local/share/dotnet ~/.dotnet 2>/dev/null; df -h /tmp | tail -1
log build; brew install -q libslirp pkg-config cmake 2>&1 | tail -3
CF="-std=c11 -Wall -Wextra -O2 -g -DHV_APFS_TEST -Ihost"; mkdir -p build
clang $CF tools/apfs_add_main.c host/apfs_add.c -o build/apfs_add_fast || exit 1
make build/hengevm > $W/make.log 2>&1 || { tail -40 $W/make.log; exit 1; }
make build/test_share_setup >/dev/null 2>&1; ls build | tr '\n' ' '; build/test_share_setup daemon > $W/setup.plist; build/test_share_setup flag > $W/ff.plist; plutil -lint $W/setup.plist $W/ff.plist
ROM=/System/Library/Frameworks/Virtualization.framework/Versions/A/Resources/AVPBooter.vmapple2.bin; ls -l $ROM; cp $ROM $W/rom
IP=${IPSW:-https://updates.cdn-apple.com/2026FallFCS/b4fd2908-58c9-4027-b19b-0a631089ba22/UniversalMac_27.3.1_26C91_Restore.ipsw}
log fetch; curl -fsS --retry 5 -C - -o $W/i.ipsw "$IP" || exit 1; ls -l $W/i.ipsw; log fetched; df -h /tmp | tail -1
truncate -s ${DISK:-64g} $W/d.img
python3 -c "import sys; sys.stdout.buffer.write(bytes([0xa5,0xd5,0xb3,0xfe,0x97,0xad,0x1d,0x27,1]+[0]*7+[1]+[0]*7).ljust(33570816,b'\0'))" > $W/aux.bin
ECID=$(python3 -c "import random; print(random.randrange(1<<40,1<<62))"); RAM=${RAM:-3072}; BRAM=${BRAM:-4096}; N=$(sysctl -n hw.ncpu); [ $N -gt 6 ] && N=6
SP=/Library/LaunchDaemons/com.idream.setup.plist; FF=/Library/Preferences/FeatureFlags/Domain/backboardd.plist
log "restore with $RAM MB, $N CPUs"
HV_WRITE_CACHE=0 $H --phone --rom $W/rom --disk $W/d.img --aux $W/aux.bin --ecid $ECID --ram $RAM --cpus $N --install $W/i.ipsw > $W/restore.log 2>&1 & P=$!
E=$(( $(date +%s) + ${RMAX:-14400} )); k=0; last=
while kill -0 $P 2>/dev/null; do
  if grep -q "install: done\|install: failed" $W/restore.log; then break; fi
  k=$((k+1)); [ $((k % 240)) = 0 ] && log "$(grep 'install: step\|^install' $W/restore.log | tail -1) | $(du -h $W/d.img | cut -f1) | $(uptime | sed 's/.*averages*: //')"
  [ $(date +%s) -gt $E ] && { log "too slow"; break; }; sleep 0.5; done
log "restore: $(grep 'install: done\|install: failed' $W/restore.log | head -1)"
# The app stops the Mac within a second of this; here it runs on, and its disk is copied while it does.
if grep -q "install: done" $W/restore.log; then for i in $(seq 10 69); do kill -0 $P 2>/dev/null || { log "stopped by itself after copy $((i-1))"; break; }; cp -c $W/d.img $W/s$i.img; cp -c $W/aux.bin $W/s$i.aux; [ $i -lt 30 ] && sleep 0.4 || sleep 2; done; fi
kill -TERM $P 2>/dev/null; for i in $(seq 30); do kill -0 $P 2>/dev/null || break; sleep 1; done; kill -9 $P 2>/dev/null
grep -v "install: step" $W/restore.log | cut -c1-240 | tail -60; log "restore ended"
grep -q "install: done" $W/restore.log || { grep -i "error\|fail" $W/restore.log | cut -c1-240 | tail -40; exit 1; }
rm -f $W/i.ipsw; rm -rf $W/d.img.restore; cp -c $W/d.img $W/s99.img; cp -c $W/aux.bin $W/s99.aux; df -h /tmp | tail -1; ls -ls $W/d.img
echo "=== the copies"; prev=; for s in $W/s??.img; do x=$(python3 lab/vol.py $s | grep -o "newest xid [0-9]*" | tr '\n' ' '); r=$(./build/apfs_add_fast -n $s $SP=$W/setup.plist $FF=$W/ff.plist); [ "$x$r" = "$prev" ] || echo "$(basename $s) $(stat -f %Sm -t %T $s): $x: $r"; prev="$x$r"; done
A=$W/s10.img; Z=$W/s99.img
echo "=== first copy: what is on it"; python3 lab/vol.py $A; echo "=== last copy"; python3 lab/vol.py $Z
for v in A Z; do echo "=== $v before and after"; bash lab/look.sh ${!v} $W/setup.plist $W/ff.plist $v; done
cat > $W/f.c <<'C'
#include <stdio.h>
#include <stdbool.h>
extern bool _os_feature_enabled_impl(const char *, const char *);
int main(int c, char **v) { for (int i = 1; i + 1 < c; i += 2) printf("%s/%s=%d ", v[i], v[i + 1], _os_feature_enabled_impl(v[i], v[i + 1])); puts(""); return 0; }
C
clang -mmacosx-version-min=13.0 $W/f.c -o $W/f; $W/f backboardd SupportExternalTouchscreen
echo "=== start the first copy, with the files on it"; bash lab/start.sh $W/s10 $W $ECID ${START:-3600} edited $N $BRAM
[ -f $W/edited.ok ] || { echo "=== start the first copy as the restore left it, to compare"; bash lab/start.sh $W/s10 $W $ECID ${START:-3600} plain $N $BRAM; }
log done; exit 0
