#!/bin/bash
# Lab: host/apfs_add.c against Apple's own APFS, on disks Apple's tools made and our own made-up files fill.
cd "$(dirname "$0")"; L="$PWD"; mkdir -p b; . ./params; [ -n "$MODE" ] && exec bash ./$MODE.sh
[ "$(id -u)" = 0 ] || exec sudo bash "$L/run.sh"
exec 2>&1; . ./params; sw_vers | tr '\n' ' '; echo; 
al() { perl -e "alarm shift; exec @ARGV" "$@"; }; export -f al
log() { echo "[$(date +%T)] $*"; }
clang -std=c11 -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined -DHV_APFS_TEST -I../host ../tools/apfs_add_main.c ../host/apfs_add.c -o b/apfs_add || exit 1
clang -std=c11 -Wall -Wextra -Werror -O2 -g -DHV_APFS_TEST -I../host ../tools/apfs_add_main.c ../host/apfs_add.c -o b/apfs_add_fast || exit 1
clang -std=c11 -Wall -Wextra -Werror -O2 -g -DHV_APFS_TEST -I../host ../tests/test_apfs_add.c ../host/apfs_add.c -o b/test || exit 1
mkdir -p /tmp/lab /tmp/img; mdutil -a -i off >/dev/null
echo "=== our own test here"; ./b/test ${UNIT:-40} 1 | tail -6

if [ "$ONLY" != own ]; then
echo "=== read-only: would it work on this virtual Mac's own Data volume, as macOS left it?"
for i in 1 2 3 4 5; do sync; O=$(./b/apfs_add_fast -n /dev/disk0 /Library/LaunchDaemons/com.idream.setup.plist=setup.plist /Library/Preferences/FeatureFlags/Domain/backboardd.plist=ff.plist); echo "$O"
  k=$(echo "$O" | sed -n 's/.*(block \([0-9]*\)).*/\1/p'); [ -n "$k" ] && python3 peek.py "$k"; done

SEEDDIR=/System/Library/Templates/Data; ls -d $SEEDDIR && du -sh $SEEDDIR | cut -f1
base() { # name size sector kind seed : a disk with three containers, the middle one holding Data; then copies along its history
  local n=$1 I=/tmp/img/$1.img D C V M s=$5 k=0
  truncate -s "$2" "$I"
  D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage -blocksize "$3" "$I" 2>/dev/null | awk '{print $1; exit}')
  [ -n "$D" ] || { echo "base $n: no attach at $3"; return; }
  diskutil partitionDisk "$D" GPT APFS First 30m APFS Data "$6" APFS Last R >/dev/null || { echo "base $n: no partitions"; return; }
  C=$(diskutil list "$D" | awk '/Apple_APFS/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}' | sed -n 2p); V=${C}s1
  if [ "$4" = many ]; then # like a real Mac's: System, Preboot and so on beside Data
    for r in "Preboot B" "VM V" "Update E"; do set -- $r; diskutil apfs addVolume "$C" APFS "$1" -role "$2" -nomount >/dev/null; done; set -- "$n" x x many
  fi
  [ "$4" = sens ] && { diskutil apfs deleteVolume "$V" >/dev/null; diskutil apfs addVolume "$C" "Case-sensitive APFS" Data >/dev/null; V=${C}s1; [ -e /dev/$V ] || V=${C}s2; }
  diskutil apfs chrole "$V" D >/dev/null; diskutil unmount "$V" >/dev/null
  M=/tmp/img/m-$n; mkdir -p "$M"; mount -t apfs -o nobrowse,owners "/dev/$V" "$M" || { echo "base $n: no mount"; return; }
  seedtree() { log "$n: $(al 200 python3 seed.py "$SEEDDIR" "$M" 2>&1 | tail -1), $(df -h "$M" | tail -1 | awk '{print $3}')"; }
  shot() { sync; k=$((k+1)); cp -c "$I" "/tmp/img/$n-$(printf %03d $k).img"; }
  case "$4" in
    empty) shot;;
    template) seedtree; shot; rm -rf "$M/Library/LaunchDaemons"; shot;;
    nodirs) mkdir "$M/Library"; shot;;
    *) mkdir -p "$M/Library/LaunchDaemons" "$M/Library/Preferences"; chown -R root:wheel "$M/Library"; [ $((s % 3)) = 0 ] && seedtree;;
  esac
  for r in $(seq 1 "$ROUNDS"); do al 60 python3 churn.py "$M" $((s * 1000 + r)) $((RANDOM % 60 + 5 + (r % 8 == 0 ? 1500 : 0))) "$4"; shot; done
  sync; umount "$M" || diskutil unmount force "$V" >/dev/null
  k=998; shot; hdiutil detach "$D" >/dev/null || hdiutil detach -force "$D" >/dev/null
  log "base $n ($4, sectors of $3): $(ls /tmp/img/$n-*.img | wc -l | tr -d ' ') disks"
}
echo "=== making disks"; date
while read -r a; do [ -n "$a" ] && base $a & while [ $(jobs -r | wc -l) -ge 4 ]; do sleep 1; done; done < bases; ( sleep ${BASETIME:-600}; pkill -f churn.py; log "making disks took too long"; ps ax | grep -v "\[\|ps ax" | tail -30 ) & K=$!; for j in $(jobs -p); do [ $j = $K ] || wait $j; done; kill $K; date
ls /tmp/img/*-*.img | wc -l; df -h /tmp | tail -1
echo "=== interrupted writes on one of them, at every step"
I=$(ls /tmp/img/b*-005.img /tmp/img/b*-999.img | head -4); for i in $I; do for n in $(seq 0 40); do
  cp -c "$i" /tmp/lab/k.img; APFS_DIE_AT=$n ./b/apfs_add /tmp/lab/k.img /Library/LaunchDaemons/com.idream.setup.plist=setup.plist /Library/Preferences/FeatureFlags/Domain/backboardd.plist=ff.plist >/dev/null; r=$?
  [ $r = 0 ] && { echo "$(basename $i): complete after $n steps"; break; }; [ $r = 9 ] || echo "BAD kill rc $r"
  ./b/apfs_add -r /tmp/lab/k.img >/dev/null || echo "BAD recover"; cmp "$i" /tmp/lab/k.img || echo "BAD: not the same after step $n"; done; done; rm -f /tmp/lab/k.img*
echo "=== a file that is there already, written by macOS"
i=$(ls /tmp/img/b1-999.img); cp -c $i /tmp/lab/k.img; D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage /tmp/lab/k.img 2>/dev/null | awk '/GUID_part/{print $1}'); C=$(diskutil list $D | awk '/Apple_APFS/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}' | sed -n 2p)
mkdir -p /tmp/lab/m; mount -t apfs -o nobrowse,owners /dev/${C}s1 /tmp/lab/m; install -o root -g wheel -m 644 setup.plist /tmp/lab/m/Library/LaunchDaemons/com.idream.setup.plist; mkdir -p /tmp/lab/m/Library/Preferences/FeatureFlags/Domain; ditto --hfsCompression ff.plist /tmp/lab/m/Library/Preferences/FeatureFlags/Domain/backboardd.plist; ls -lO /tmp/lab/m/Library/LaunchDaemons/com.idream.setup.plist /tmp/lab/m/Library/Preferences/FeatureFlags/Domain/
umount /tmp/lab/m; hdiutil detach $D >/dev/null; ./b/apfs_add /tmp/lab/k.img /Library/LaunchDaemons/com.idream.setup.plist=setup.plist; ./b/apfs_add /tmp/lab/k.img /Library/LaunchDaemons/com.idream.setup.plist=ff.plist;  ./b/apfs_add /tmp/lab/k.img /Library/LaunchDaemons/com.idream.setup.plist:0600=setup.plist; ./b/apfs_add /tmp/lab/k.img /Library/Preferences/FeatureFlags/Domain/backboardd.plist=ff.plist; rm -f /tmp/lab/k.img*
echo "=== every disk: fsck, add, fsck, mount, compare, use, fsck"; date
ls /tmp/img/*-*.img | while read -r i; do echo "$i"; done | xargs -P ${PAR:-4} -I{} bash -c 'al 700 bash ./one.sh "$1" "$(basename "$1" .img)" mount || echo "SLOW $1 took too long"' _ {} | tee all.txt; date
grep -v "^OK" all.txt | head -60; cut -d' ' -f1 all.txt | grep "^OK\|^BAD\|^REF\|^SKIP" | sort | uniq -c
grep "^OK" all.txt | sed 's/^OK [^ ]* //; s/([0-9]* records, [0-9]* blocks written/(/' | sort | uniq -c | sort -rn | head -40
grep "^BAD" all.txt | awk '{print $2}' | head -${SEND:-0} | while read -r n; do echo "BEGIN64 $n"; gzip -9 -c "/tmp/img/$n.img" | base64 -b 4000 | head -c 3000000; echo; echo "END64 $n"; done
fi
echo "=== disks from our own test's maker, to see what Apple says of them"
mkdir -p /tmp/own; date; for s in $(seq ${OWN0:-1} $((${OWN0:-1} + ${OWN:-10} - 1))); do ./b/test --make /tmp/own/own-$s.img $s >/dev/null
  [ "$(head -c 520 /tmp/own/own-$s.img | tail -c 8)" = "EFI PART" ] || [ "$(dd if=/tmp/own/own-$s.img bs=4096 skip=1 count=1 2>/dev/null | head -c 8)" = "EFI PART" ] || rm /tmp/own/own-$s.img; done # no partition table: only for our own test
ls /tmp/own/*.img | xargs -P ${PAR:-4} -I{} bash -c 'n=$(basename "$1" .img); [ $((${n#own-} % 6)) = 0 ] && m=mount; al 700 bash ./one.sh "$1" "$n" $m || echo "SLOW $n took too long"; rm -f "$1"' _ {} | tee own.txt; date
grep -v "^OK" own.txt | head -40; cut -d' ' -f1 own.txt | grep "^OK\|^BAD\|^REF\|^SKIP" | sort | uniq -c
grep "^OK" own.txt | sed 's/^OK [^ ]* //; s/([0-9]* records, [0-9]* blocks written/(/' | sort | uniq -c | sort -rn | head -40
exit 0
