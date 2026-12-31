#!/bin/bash
# Makes small APFS disks the way a restored Mac's is laid out, with our own made-up files only.
set -x
cd "$(dirname "$0")"; mkdir -p out
sw_vers; csrutil status; df -h / | tail -1; diskutil list internal | head -40; diskutil apfs list | head -80
stat -f 'flags=%Xf mode=%Sp %Su:%Sg %N' /System/Volumes/Data /System/Volumes/Data/Library /System/Volumes/Data/Library/LaunchDaemons /System/Volumes/Data/Library/Preferences /System/Volumes/Data/Library/Preferences/FeatureFlags /System/Volumes/Data/Library/Preferences/FeatureFlags/Domain
ls -lOd /System/Volumes/Data/Library /System/Volumes/Data/Library/LaunchDaemons /System/Volumes/Data/Library/Preferences
ls -lO /Library/LaunchDaemons | head; ls -ld@ /Library/LaunchDaemons /Library/Preferences
mk() { # name size
  truncate -s "$2" "$1.img"
  D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage "$1.img" | head -1 | awk '{print $1}')
  sudo diskutil partitionDisk "$D" GPT APFS A 30m APFS B 100m APFS C R
  diskutil list "$D"
}
mk one 200m
B=$(diskutil list "$D" | awk '/Apple_APFS/{print $NF}' | sed -n 2p); diskutil apfs list
C=$(diskutil info "$B" | awk -F: '/APFS Container:/{gsub(/ /,"",$2);print $2}'); [ -z "$C" ] && C=$(diskutil info -plist "$B" | plutil -extract APFSContainerReference raw -)
echo "part $B container $C"
sudo diskutil apfs addVolume "$C" APFS DataV -role D -mountpoint /tmp/dv || sudo diskutil apfs addVolume "$C" APFS DataV -role D
diskutil list "$D"; diskutil apfs list "$C"
V=$(diskutil list "$C" | awk '/DataV/{print $NF}'); M=$(diskutil info "$V" | awk -F': *' '/Mount Point/{print $2}'); echo "vol $V at $M"
sudo diskutil enableOwnership "$V"
sudo mkdir -p "$M/Library/LaunchDaemons" "$M/Library/Preferences"
sudo chown -R root:wheel "$M/Library"
printf '<plist>small test file with some content that is not Apple own %s</plist>\n' "$(seq 1 60)" > t.plist
sudo cp -X t.plist "$M/Library/LaunchDaemons/plain.plist"
sudo ditto --hfsCompression t.plist "$M/Library/LaunchDaemons/comp.plist"
head -c 300 /dev/urandom > r.bin; sudo ditto --hfsCompression r.bin "$M/Library/LaunchDaemons/rand.plist"
sudo touch "$M/Library/empty"
sudo ln -s /etc "$M/Library/lnk"
for i in $(seq 1 300); do echo "$i" | sudo tee "$M/Library/Preferences/f$i.txt" >/dev/null; done
ls -lO "$M/Library/LaunchDaemons"
sync; sudo cp one.img one-mounted.img
diskutil unmount "$V"; sudo fsck_apfs -n "/dev/r$V"; sudo fsck_apfs -n "/dev/r$C"
hdiutil detach "$D" || diskutil eject "$D"
gzip -9 -c one.img > out/one.img.gz; gzip -9 -c one-mounted.img > out/one-mounted.img.gz
ls -l out
man fsck_apfs | col -b | head -80
diskutil image 2>&1 | head -30
exit 0
