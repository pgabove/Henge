#!/bin/bash
# Makes small APFS disks the way a restored Mac's is laid out, with our own made-up files only.
cd "$(dirname "$0")"; mkdir -p out
sw_vers; exec 2>&1
echo "=== how this Mac's own Data volume is laid out (structure only)"
sudo python3 -I ad.py /dev/disk0 -s | cut -c1-900
sudo python3 -I ad.py -live /dev/disk0 /Library /Library/LaunchDaemons /Library/LaunchDaemons/change_hostname.plist /Library/Preferences /private /private/var/db
echo "=== decmpfs plist and launchd"
clang -o mkdec mkdec.c || exit 1
cat > d.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>com.idream.labcheck</string>
<key>ProgramArguments</key><array><string>/bin/sh</string><string>-c</string><string>date > /tmp/labcheck.txt; id >> /tmp/labcheck.txt</string></array>
<key>RunAtLoad</key><true/></dict></plist>
P
F=/Library/LaunchDaemons/com.idream.labcheck.plist
sudo ./mkdec d.plist $F; ls -lO $F; cmp d.plist $F && echo same; plutil -lint $F
sudo launchctl bootstrap system $F; echo "bootstrap rc $?"; sleep 2; cat /tmp/labcheck.txt; sudo launchctl print system/com.idream.labcheck | head -12
echo "=== sample disks"
newfs_apfs 2>&1 | head -30
truncate -s 100m one.img
D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage one.img 2>/dev/null | head -1 | awk '{print $1}')
sudo diskutil partitionDisk "$D" GPT APFS A 30m APFS DataV R | tail -2
C=$(diskutil list "$D" | awk '/Apple_APFS/{print $4}' | sed -n 2p); V=${C}s1
sudo diskutil apfs chrole $V D; diskutil apfs list "$C" | grep -i role
M=$(diskutil info "$V" | awk -F': *' '/Mount Point/{print $2}'); sudo diskutil enableOwnership "$V"; echo "vol $V at $M"
sudo mkdir -p "$M/Library/LaunchDaemons" "$M/Library/Preferences"; sudo chown -R root:wheel "$M/Library"
printf '<plist>small test file with some content that is our own %s</plist>\n' "$(seq 1 60)" > t.plist
sudo cp -X t.plist "$M/Library/LaunchDaemons/plain.plist"
sudo ditto --hfsCompression t.plist "$M/Library/LaunchDaemons/comp.plist"
sudo ./mkdec t.plist "$M/Library/LaunchDaemons/dec.plist"
sudo touch "$M/Library/empty"; sudo ln -s /etc "$M/Library/lnk"
sudo bash -c "for i in \$(seq 1 200); do echo \$i > '$M/Library/Preferences/f'\$i.txt; done"
ls -lO "$M/Library/LaunchDaemons"
sync; sleep 1; cp one.img one-mounted.img
sudo diskutil unmount "$V"; sudo fsck_apfs -n "/dev/r$V"; echo "rc $?"; sudo fsck_apfs -n "/dev/r$C"; echo "rc $?"
hdiutil detach "$D"
python3 -I ad.py one.img -t -n | cut -c1-600 | head -150
cp one.img two.img
D=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage two.img 2>/dev/null | head -1 | awk '{print $1}')
C=$(diskutil list "$D" | awk '/Apple_APFS/{print $4}' | sed -n 2p); V=${C}s1
sudo diskutil mount $V; M=$(diskutil info "$V" | awk -F': *' '/Mount Point/{print $2}'); sudo diskutil enableOwnership "$V"
sudo mkdir -p "$M/Library/Preferences/FeatureFlags/Domain"; sudo diskutil unmount $V; hdiutil detach "$D"
for i in one one-mounted two; do echo "BEGIN64 $i"; gzip -9 -c $i.img | base64 -b 4000; echo "END64 $i"; done
exit 0
