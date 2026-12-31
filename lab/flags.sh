#!/bin/bash
# Lab: does macOS's own feature flag reader take the switch from a file stored the way host/apfs_add.c stores it?
cd "$(dirname "$0")/.."; exec 2>&1; [ "$(id -u)" = 0 ] || exec sudo bash "$PWD/lab/flags.sh"; sw_vers | tr '\n' ' '; echo; csrutil status; W=/tmp/fl; mkdir -p $W/m
clang -std=c11 -O2 -DHV_APFS_TEST -Ihost tools/apfs_add_main.c host/apfs_add.c -o $W/add || exit 1
make build/test_share_setup 2>&1 | grep -i error; build/test_share_setup flag > $W/ff.plist; build/test_share_setup daemon > $W/setup.plist
cat > $W/f.c <<'C'
#include <stdio.h>
#include <stdbool.h>
#include <dlfcn.h>
int main(int c, char **v) { bool (*f)(const char *, const char *) = (bool (*)(const char *, const char *))dlsym(RTLD_DEFAULT, "_os_feature_enabled_impl"); if (!f) { puts("no such function"); return 1; }
  for (int i = 1; i + 1 < c; i += 2) printf("%s/%s=%d ", v[i], v[i + 1], f(v[i], v[i + 1])); puts(""); return 0; }
C
clang $W/f.c -o $W/f; D=/Library/Preferences/FeatureFlags/Domain; F=$D/backboardd.plist; ls -la $D 2>&1; ask() { echo "$1: $($W/f backboardd SupportExternalTouchscreen idreamlab Nothing)"; }
truncate -s 600m $W/d.img; at() { K=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage $W/d.img 2>/dev/null | awk '/GUID_part/{print $1} END{if(NR==1)print $1}' | tail -1); sleep 2; V=$(diskutil list $K | awk '/Apple_APFS/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}' | head -1)s1; }
at; diskutil partitionDisk $K GPT APFS Data R >/dev/null; sleep 1; at; V=$(diskutil list $K | awk '/Apple_APFS/{for(i=1;i<=NF;i++)if($i=="Container")print $(i+1)}' | head -1)s1; diskutil apfs chrole $V D; diskutil unmount $V; mount -t apfs -o nobrowse,owners /dev/$V $W/m; mkdir -p $W/m/Library/LaunchDaemons; umount $W/m; hdiutil detach $K
$W/add $W/d.img $F=$W/ff.plist /Library/LaunchDaemons/com.idream.setup.plist=$W/setup.plist; at; mount -t apfs -o nobrowse,owners /dev/$V $W/m; ls -lO $W/m$F
ask "without the file"; mkdir -p $D; cp $W/ff.plist $F; chmod 644 $F; ls -lO $F; ask "plain file"; rm $F; ask "gone again"
ditto $W/m$F $F; ls -lO $F; ask "stored as we do"; defaults read $D/backboardd; plutil -extract SupportExternalTouchscreen.Enabled raw $F; rm $F
sed 's/<true/<false/' $W/ff.plist > $W/no.plist; cp $W/no.plist $F; ask "switched off"; rm $F
# the whole folder from that volume in place of the real one, the way it is on a new Mac
mv $D $D.old; ln -s $W/m$D $D; ask "straight from the volume"; rm $D; mv $D.old $D
echo "=== readers"; for t in "cat" "/usr/bin/plutil -p" "md5" "cp /dev/stdin /tmp/fl/x <"; do :; done; cp $W/m/Library/LaunchDaemons/com.idream.setup.plist $W/c1; cmp $W/c1 $W/setup.plist && echo "cp right"; cat $W/m/Library/LaunchDaemons/com.idream.setup.plist | cmp - $W/setup.plist && echo "cat right"
python3 -c "import mmap,sys; f=open(sys.argv[1],'rb'); m=mmap.mmap(f.fileno(),0,prot=mmap.PROT_READ); print('mmap right' if m[:]==open(sys.argv[2],'rb').read() else 'mmap WRONG')" $W/m/Library/LaunchDaemons/com.idream.setup.plist $W/setup.plist
tar -cf - -C $W/m/Library LaunchDaemons | tar -xOf - LaunchDaemons/com.idream.setup.plist | cmp - $W/setup.plist && echo "tar right"; umount $W/m; hdiutil detach $K; exit 0
