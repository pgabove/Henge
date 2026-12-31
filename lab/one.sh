#!/bin/bash
# Lab: one disk image through the whole test. usage: one.sh IMAGE NAME [mount]   (as root; prints one line)
L="$(cd "$(dirname "$0")" && pwd)"; I="$1"; N="$2"; W="/tmp/lab/$N"; mkdir -p "$W/m"; A="$L/b/apfs_add"
SP=/Library/LaunchDaemons/com.idream.setup.plist; FF=/Library/Preferences/FeatureFlags/Domain/backboardd.plist
at() { D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage ${BSZ:+-blocksize $BSZ} "$1" 2>/dev/null | awk '/GUID_partition_scheme/{print $1}'); C=""; V=""
  [ -n "$D" ] || return 1; for i in 1 2 3 4 5 6; do for P in $(diskutil list "$D" 2>/dev/null | awk '/Apple_APFS/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}'); do
    if diskutil apfs list "$P" 2>/dev/null | grep -q "(Data)"; then C=$P; V=$(diskutil apfs list "$P" | sed -n 's/.*APFS Volume Disk (Role): *\([a-z0-9]*\) *(Data).*/\1/p' | head -1); fi; done; [ -n "$V" ] && return 0; sleep 0.5; done; return 1; }
de() { for i in 1 2 3 4 5; do hdiutil detach "$D" >/dev/null 2>&1 && return; sleep 0.5; done; hdiutil detach -force "$D" >/dev/null 2>&1; }
fs() { fsck_apfs -n "/dev/r$C" > "$W/$1.txt" 2>&1; local r=$?; grep -vi "^\*\* Checking\|^   Checking\|^\*\* Verifying\|appears to be OK\|formatted by\|^$" "$W/$1.txt" > "$W/$1.odd"; [ $r = 0 ] && grep -q "The container .* appears to be OK" "$W/$1.txt" && [ ! -s "$W/$1.odd" ]; }
mnt() { mount -t apfs -o nobrowse,owners "/dev/$V" "$W/m" 2>"$W/mount.err"; }
out() { echo "$1 $N $2"; [ "$1" = OK ] || { cat "$W"/*.odd "$W"/mount.err "$W/add.txt" 2>/dev/null | head -20; }; umount "$W/m" 2>/dev/null; rm -rf "/tmp/lab/$N"; exit; }
BSZ=; [ "$(dd if="$I" bs=4096 skip=1 count=1 2>/dev/null | head -c 8)" = "EFI PART" ] && BSZ=4096
cp -c "$I" "$W/a.img" || cp "$I" "$W/a.img"
at "$W/a.img" || { [ -n "$SHOW" ] && { echo "$N: disk $D"; hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage ${BSZ:+-blocksize $BSZ} "$W/a.img" 2>&1; diskutil list $D 2>&1; fsck_apfs -n "$W/a.img" 2>&1 | head -20; }; de; out SKIP "no Data volume attached"; }
PRE=clean; fs pre || PRE="odd($(head -1 "$W/pre.odd" | cut -c1-90))"
if [ "$3" = mount ]; then mnt && { python3 "$L/manifest.py" "$W/m" > "$W/man1"; umount "$W/m"; }; fi
de; [ "$3" = mount ] && cp -c "$I" "$W/a.img" 2>/dev/null
R=$("$A" "$W/a.img" "$SP=$L/setup.plist" "$FF=$L/ff.plist"); [ $? = 0 ] || { echo "$R" > "$W/add.txt"; out REFUSED "$PRE: $R"; }
at "$W/a.img" || out BAD "does not attach after the add"
fs post || { [ "$PRE" = clean ] && { D1=$D; de; out BAD "fsck after: $R"; }; }
if [ "$3" = mount ]; then
  mnt || { de; out BAD "does not mount"; }
  python3 "$L/manifest.py" "$W/m" > "$W/man2"
  for k in 1 2; do grep -v "'/Library'\|LaunchDaemons' \|/Preferences' \|FeatureFlags' \|/Domain' \|^$" "$W/man$k" > "$W/x$k"; done
  diff "$W/x1" "$W/x2" > "$W/files.odd" || { umount "$W/m"; de; out BAD "other files changed"; }; rm "$W/files.odd"
  cmp "$W/m$SP" "$L/setup.plist" && cmp "$W/m$FF" "$L/ff.plist" && plutil -lint -s "$W/m$SP" && plutil -lint -s "$W/m$FF" || { umount "$W/m"; de; out BAD "contents"; }
  S=$(stat -f '%u:%g:%Lp:%Sf' "$W/m$SP" "$W/m$FF" | tr '\n' ' '); [ "$S" = "0:0:644:compressed 0:0:644:compressed " ] || { umount "$W/m"; de; out BAD "owner or mode $S"; }
  for i in $(seq 1 40); do echo "$i" > "$W/m/Library/LaunchDaemons/n$i"; echo "$i" > "$W/m/Library/Preferences/FeatureFlags/Domain/n$i"; done
  rm "$W/m/Library/LaunchDaemons/"n*[02468]; echo "<!-- more -->" >> "$W/m$FF"; cat "$L/ff.plist" <(echo "<!-- more -->") | cmp - "$W/m$FF" || { umount "$W/m"; de; out BAD "append"; }
  [ $((RANDOM % 2)) = 0 ] && rm "$W/m$SP"; mkdir "$W/m/Library/Preferences/FeatureFlags/more"; mv "$W/m/Library/Preferences/FeatureFlags/Domain/n1" "$W/m/Library/Preferences/FeatureFlags/more/"
  sync; umount "$W/m" || diskutil unmount force "$V" >/dev/null
  fs after || { [ "$PRE" = clean ] && { de; out BAD "fsck after use"; }; }
fi
de; out OK "$PRE; ${R#done }"
