#!/bin/bash
# Lab: the same on a real macOS installation: a public virtual Mac's disk, fetched into the runner and thrown away with it.
cd "$(dirname "$0")"; L="$PWD"; mkdir -p b
[ "$(id -u)" = 0 ] || exec sudo bash "$L/real.sh"
exec 2>&1; . ./params; sw_vers | tr '\n' ' '; echo; df -h /tmp | tail -1
al() { perl -e "alarm shift; exec @ARGV" "$@"; }
log() { echo "[$(date +%T)] $*"; }
fail() { echo "$*"; exit 1; }
clang -std=c11 -Wall -Wextra -Werror -O2 -g -DHV_APFS_TEST -I../host ../tools/apfs_add_main.c ../host/apfs_add.c -o b/apfs_add || exit 1
(cd .. && xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot $(xcrun --sdk iphoneos --show-sdk-path) -std=c11 -Wall -Wextra -Werror -O2 -mcpu=apple-m1 -g -Icore -Ihost -Idevices -c host/apfs_add.c -o /tmp/ios.o && echo "builds for iOS: $(file /tmp/ios.o)"
  make build/apfs_add test-apfs-add 2>&1 | tail -6; make -n ios-lib 2>/dev/null | grep -c "host/apfs_add" )
mdutil -a -i off >/dev/null 2>&1
I=/tmp/real.img; T=/tmp/try.img; SP=/Library/LaunchDaemons/com.idream.setup.plist; FF=/Library/Preferences/FeatureFlags/Domain/backboardd.plist
log fetch; al 1500 python3 real.py ${REAL:-cirruslabs/macos-tahoe-vanilla} ${TAG:-latest} $I || exit 1
log fetched; if [ "$(head -c 4 $I)" = shdw ] && [ -z "$DIRECT" ]; then # Apple's own sparse format: copy it out to a raw image, like the app's
  mv $I /tmp/real.asif; diskutil image attach --noMount /tmp/real.asif | tee /tmp/att; D=$(awk '/GUID_partition_scheme/{print $1}' /tmp/att); [ -n "$D" ] || D=$(grep -o '/dev/disk[0-9]*' /tmp/att | head -1)
  diskutil info "$D" | grep "Disk Size"; al 1200 dd if=/dev/r${D#/dev/} of=$I bs=8m conv=sparse 2>&1 | tail -2; diskutil eject "$D"; rm /tmp/real.asif; log copied; fi
ls -ls $I; df -h /tmp | tail -1
at() { if [ -n "$DIRECT" ]; then D=$(diskutil image attach --noMount "$1" | awk '/GUID_partition_scheme/{print $1}'); ln -sfn $D /tmp/thedisk; else D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage "$1" | awk '/GUID_partition_scheme/{print $1}'); ln -sfn "$1" /tmp/thedisk; fi; sleep 3; C=""; for P in $(diskutil list "$D" | awk '/Apple_APFS Container/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}'); do
  X=$(diskutil apfs list "$P" | sed -n 's/.*APFS Volume Disk (Role): *\([a-z0-9]*\) *(Data).*/\1/p' | head -1); [ -n "$X" ] && C=$P V=$X; done; echo "$D: container $C, Data $V"; }
de() { for i in 1 2 3 4 5 6; do hdiutil detach "$D" >/dev/null 2>&1 && return; sleep 1; done; hdiutil detach -force "$D"; }
echo "=== would it work?"; [ -n "$DIRECT" ] && { I=/tmp/real.asif; T=/tmp/try.asif; mv /tmp/real.img $I; at $I; time ./b/apfs_add -n /tmp/thedisk $SP=setup.plist $FF=ff.plist; de; } || time ./b/apfs_add -n $I $SP=setup.plist $FF=ff.plist
echo "=== before"; cp -c $I $T; at $T; diskutil list $D; diskutil apfs list $C | head -60
log fsck; time al 900 fsck_apfs -n /dev/r$C | tee /tmp/f1 | tail -40; mkdir -p /tmp/m; mount -t apfs -o nobrowse,owners /dev/$V /tmp/m
ls -lOd /tmp/m/Library /tmp/m/Library/LaunchDaemons /tmp/m/Library/Preferences; ls -ld /tmp/m/Library/Preferences/FeatureFlags; python3 manifest.py /tmp/m > /tmp/man1; wc -l /tmp/man1; umount /tmp/m; de; rm $T
[ -s /tmp/man1 ] && [ $(wc -l < /tmp/man1) -gt 100 ] || fail "the volume did not mount"
echo "=== add"; cp -c $I $T; [ -n "$DIRECT" ] && at $T || ln -sfn $T /tmp/thedisk; time ./b/apfs_add /tmp/thedisk $SP=setup.plist $FF=ff.plist; ls /tmp/thedisk*; [ -n "$DIRECT" ] && { sync; de; }
at $T; log fsck; al 900 fsck_apfs -n /dev/r$C > /tmp/f2; echo "fsck rc $?"; sed 's/disk[0-9s]*/diskN/g' /tmp/f1 > /tmp/g1; sed 's/disk[0-9s]*/diskN/g' /tmp/f2 > /tmp/g2; diff /tmp/g1 /tmp/g2 && echo "fsck says the same as before"; tail -4 /tmp/f2
mount -t apfs -o nobrowse,owners /dev/$V /tmp/m && for f in $SP $FF; do ls -lO@ /tmp/m$f; plutil -lint /tmp/m$f; done
cmp /tmp/m$SP setup.plist && cmp /tmp/m$FF ff.plist && echo "contents right"; ls -ld /tmp/m/Library/Preferences/FeatureFlags /tmp/m/Library/Preferences/FeatureFlags/Domain
python3 manifest.py /tmp/m > /tmp/man2; diff /tmp/man1 /tmp/man2 | head -20
echo "=== launchd takes the file straight from that volume"
rm -f /tmp/idream-lab-ran.txt; launchctl bootstrap system /tmp/m$SP; echo "bootstrap rc $?"; sleep 3; cat /tmp/idream-lab-ran.txt; launchctl bootout system/com.idream.setup
ditto /tmp/m$SP $SP; ls -lO $SP; rm -f /tmp/idream-lab-ran.txt; launchctl bootstrap system $SP; echo "bootstrap rc $?"; sleep 3; cat /tmp/idream-lab-ran.txt; launchctl bootout system/com.idream.setup
echo "=== use"; for i in $(seq 1 300); do echo $i > /tmp/m/Library/LaunchDaemons/n$i; echo $i > /tmp/m/Library/Preferences/FeatureFlags/Domain/n$i; done; echo "<!-- -->" >> /tmp/m$FF; rm /tmp/m$SP; rm /tmp/m/Library/LaunchDaemons/n*5; sync; umount /tmp/m
al 900 fsck_apfs -n /dev/r$C > /tmp/f3; echo "fsck rc $?"; tail -3 /tmp/f3; grep -i "error\|warn\|invalid\|bad" /tmp/f3 | head; de; log done; exit 0
