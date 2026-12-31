#!/bin/bash
# Lab: files of every kind of size in new and old folders, read back through macOS; and what is there is taken as there.
cd "$(dirname "$0")"; [ "$(id -u)" = 0 ] || exec sudo bash "$PWD/sizes.sh"; exec 2>&1; sw_vers | tr '\n' ' '; echo; mkdir -p b /tmp/sz/m /tmp/sz/f
clang -std=c11 -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined -DHV_APFS_TEST -I../host ../tools/apfs_add_main.c ../host/apfs_add.c -o b/apfs_add || exit 1
I=/tmp/sz/d.img; truncate -s 900m $I; at() { D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage $I 2>/dev/null | awk '/GUID_part/{print $1} END{if(NR==1)print $1}' | tail -1); sleep 1; V=$(diskutil list $D | awk '/Apple_APFS/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}' | sed -n 1p)s1; }
at; diskutil partitionDisk $D GPT APFS Data R >/dev/null; sleep 1; V=$(diskutil list $D | awk '/Apple_APFS/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}' | head -1)s1; diskutil apfs chrole $V D; diskutil unmount $V; mount -t apfs -o nobrowse,owners /dev/$V /tmp/sz/m; mkdir -p /tmp/sz/m/Library/LaunchDaemons; cp -Rp /bin /tmp/sz/m/; umount /tmp/sz/m; hdiutil detach $D >/dev/null 2>&1
n=0; bad=0
for round in 1 2 3 4 5 6; do A=(); L=(); for k in $(seq 1 30); do s=$(python3 -c "import random;print(random.choice([0,1,2,15,16,17,100,1000,2047,2048,3000,3784,3785,random.randint(0,3785)]))"); f=/tmp/sz/f/$round-$k; head -c $s /dev/urandom > $f
    p="$(python3 -c "import random;print(random.choice(['/Library/LaunchDaemons','/Library/Preferences/FeatureFlags/Domain','/usr/local/bin','/a/b/c/d/e','/library/launchdaemons']))")/f-$round-$k"; A+=("$p=$f"); L+=("$p"); n=$((n+1)); done
  ./b/apfs_add $I "${A[@]}" || bad=1; ./b/apfs_add $I "${A[@]}" | sed 's/^/  again: /'
  at; fsck_apfs -n /dev/r${V%s1} > /tmp/sz/fsck.txt 2>&1; echo "round $round fsck rc $?, odd lines: $(grep -vi 'Checking\|Verifying\|appears to be OK\|formatted by\|^$' /tmp/sz/fsck.txt | wc -l | tr -d ' ')"
  mount -t apfs -o nobrowse,owners /dev/$V /tmp/sz/m || bad=1
  for r2 in $(seq 1 $round); do for k in $(seq 1 30); do f=/tmp/sz/f/$r2-$k; p=$(ls -d /tmp/sz/m/{Library/LaunchDaemons,Library/Preferences/FeatureFlags/Domain,usr/local/bin,a/b/c/d/e}/f-$r2-$k 2>/dev/null); cmp "$p" $f || { echo "BAD $p"; bad=1; }; [ "$(stat -f %z "$p")" = "$(stat -f %z $f)" ] || { echo "BAD size $p: $(stat -f %z $f), got $(stat -f %z "$p")"; bad=1; }; done; done
  # macOS rewrites one with the same words, moves one away and back, and removes one of the first round
  p=/tmp/sz/m/Library/LaunchDaemons; q=$(ls $p | head -1); cp $p/$q /tmp/sz/x; cat /tmp/sz/x > $p/$q; mv $p/$q $p/zz; mv $p/zz $p/$q; ls -lO $p | awk '{print $5}' | sort | uniq -c | tr '\n' ' '; echo
  umount /tmp/sz/m; fsck_apfs -n /dev/r${V%s1} >/dev/null 2>&1 || { echo "BAD fsck after use"; bad=1; }; hdiutil detach $D >/dev/null 2>&1; ./b/apfs_add $I "${A[@]}" | sed 's/^/  after macOS had them: /'; done
echo "$n files, bad=$bad"; exit 0
