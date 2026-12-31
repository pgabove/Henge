#!/bin/bash
# Lab: one image before and after the files are added. look.sh IMAGE setup.plist ff.plist NAME
[ "$(id -u)" = 0 ] || exec sudo bash "$0" "$@"
cd "$(dirname "$0")/.."; I=$1 S=$2 F=$3 N=$4 M=/tmp/m; mkdir -p $M; SP=/Library/LaunchDaemons/com.idream.setup.plist FF=/Library/Preferences/FeatureFlags/Domain/backboardd.plist
al() { perl -e "alarm shift; exec @ARGV" "$@"; }
at() { D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage "$1" | awk '/GUID_partition_scheme/{print $1}'); sleep 3; C=""; V=""; for P in $(diskutil list "$D" | awk '/Apple_APFS Container/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}'); do
  X=$(diskutil apfs list "$P" | sed -n 's/.*APFS Volume Disk (Role): *\([a-z0-9]*\) *(Data).*/\1/p' | head -1); [ -n "$X" ] && C=$P V=$X; done; echo "$D: container $C, Data $V"; }
de() { for i in 1 2 3 4 5 6; do hdiutil detach "$D" >/dev/null 2>&1 && return; sleep 1; done; hdiutil detach -force "$D"; }
cp -c "$I" /tmp/x.img; at /tmp/x.img; [ "$N" = A ] && diskutil apfs list $C
al 1200 fsck_apfs -n /dev/r$C > /tmp/f1; echo "fsck before: rc $?"; grep -i "warn\|error\|invalid\|appears" /tmp/f1 | head -20
mount -t apfs -o nobrowse,owners /dev/$V $M && {
  if [ "$N" = A ]; then echo "--- top"; ls -leO@ $M; echo "--- Library"; ls -leO@ $M/Library; echo "--- in them"; ls -leO@d $M $M/Library $M/Library/LaunchDaemons $M/Library/Preferences $M/private/var/db $M/usr/local; ls -leO@ $M/Library/LaunchDaemons $M/Library/Preferences $M/private/var/db $M/private | head -120; find -x $M | wc -l
    echo "--- templates here (macOS $(sw_vers -productVersion))"; ls -leO@d /System/Library/Templates/Data /System/Library/Templates/Data/Library /System/Library/Templates/Data/Library/LaunchDaemons /System/Library/Templates/Data/Library/Preferences /Library /Library/LaunchDaemons /Library/Preferences; fi
  python3 lab/manifest.py $M > /tmp/man1; wc -l < /tmp/man1; umount $M; }; de; rm -f /tmp/x.img
cp -c "$I" /tmp/x.img; time ./build/apfs_add_fast /tmp/x.img $SP=$S $FF=$F; ls /tmp/x.img*; python3 lab/vol.py /tmp/x.img | grep -A3 'role 40'; at /tmp/x.img
al 1200 fsck_apfs -n /dev/r$C > /tmp/f2; echo "fsck after: rc $?"; sed 's/disk[0-9s]*/diskN/g' /tmp/f1 > /tmp/g1; sed 's/disk[0-9s]*/diskN/g' /tmp/f2 > /tmp/g2; diff /tmp/g1 /tmp/g2 && echo "fsck says the same as before"
mount -t apfs -o nobrowse,owners /dev/$V $M && { for f in $SP $FF; do ls -lO@ $M$f; plutil -lint $M$f; done; cmp $M$SP $S && cmp $M$FF $F && echo "contents right"; ls -ldeO $M/Library/Preferences/FeatureFlags $M/Library/Preferences/FeatureFlags/Domain; python3 lab/manifest.py $M > /tmp/man2; diff /tmp/man1 /tmp/man2 | head -20; umount $M; }; de; rm -f /tmp/x.img
