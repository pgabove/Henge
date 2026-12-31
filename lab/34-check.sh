say "sandbox_check with the right arguments"
grep -q sc.c /tmp/none 2>/dev/null; sed -n "/^cat > .tmp.sc.c/,/^xcrun clang/p" lab/32-matrix.sh > /tmp/mk.sh; . /tmp/mk.sh
sudo -H -u _locationd defaults -currentHost read com.apple.locationd
BH=$(sudo find /var/db/locationd/Library/Preferences/ByHost -name 'com.apple.locationd.*.plist' | grep -v notback | head -1); BH=/private$BH; sudo ls -la "$BH"
sudo touch /private/var/db/lab.x; sudo chown _locationd /private/var/db/lab.x; touch /Users/runner/Library/Mail/x 2>/dev/null; mkdir -p /Users/runner/Library/Mail; touch /Users/runner/Library/Mail/x
CH="file-write-data 1 $BH file-read-data 1 $BH file-write-data 1 /private/var/db/locationd file-write-data 1 /private/var/db/locationd/nope file-write-data 1 /private/var/db/lab.x file-write-data 1 /private/var/db/nope file-write-data 1 /private/tmp/nope file-write-data 1 /Users/runner/Library/Mail/x file-read-data 1 /Users/runner/Library/Mail/x file-write-data 1 /System/Library/x file-write-data 1 /System/Library/CoreServices/SystemVersion.plist user-preference-write 2 com.apple.locationd"
sub "as _locationd, from this shell"; sudo -H -u _locationd /tmp/sc $CH
sub "as root"; sudo /tmp/sc $CH
sub "as the user"; /tmp/sc $CH
sudo mkdir -p /Library/lab; echo "cd /; sudo -H -u _locationd /tmp/sc $CH" | sudo tee /Library/lab/ck.sh >/dev/null
sed -n '/^lp() {/,/bootout system.\$l 2>.dev.null; }$/p' lab/16-strict.sh > /tmp/lp.sh; . /tmp/lp.sh
sub "as _locationd, from a LaunchDaemon under /bin/dash"; lp lab.ck /bin/dash /Library/lab/ck.sh
sudo rm -f /private/var/db/lab.x
