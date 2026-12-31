say "Q1 environment"
sw_vers; csrutil status; csrutil authenticated-root status; sysctl kern.hv_vmm_present hw.model kern.bootargs kern.osvariant_status 2>&1
id; launchctl managername; stat -f 'console=%Su' /dev/console
networksetup -listallhardwareports | head -30
lim 20 system_profiler SPAirPortDataType 2>/dev/null | head -8
nvram -p 2>/dev/null | grep -i csr
say "locationd paths"
sudo ls -ldeO@ /private/var/db/locationd /private/var/db/locationd/Library /private/var/db/locationd/Library/Preferences $BYHOST
sudo ls -leO@ /private/var/db/locationd | head -40
sudo ls -leO@ /private/var/db/locationd/Library/Preferences $BYHOST
sub "rootless.conf"
grep -n -i -E 'locationd|cfprefs|/private/var/db/?$|Managed Preferences|timed' /System/Library/Sandbox/rootless.conf
ls /System/Library/Sandbox/ | head -40
sub "sandbox profiles naming locationd's folder"
sudo grep -l -r -i 'db/locationd' /System/Library/Sandbox/Profiles 2>/dev/null | head
sub "as root from this shell"
for f in $(sudo ls $BYHOST); do echo "$f"; sudo plutil -p "$BYHOST/$f" | head -40; done
sudo plutil -p /private/var/db/locationd/Library/Preferences/com.apple.locationd.plist 2>&1 | head -20
for d in com.apple.locationd com.apple.locationd.notbackedup; do echo "[$d as _locationd -currentHost]"; sudo -H -u _locationd defaults -currentHost read $d 2>&1 | head -30; done
ls -la /Library/Preferences/com.apple.locationd* "/Library/Managed Preferences" 2>&1
sub "from a LaunchDaemon with nothing granted"
sudo tee /Library/LaunchDaemons/lab.reach.plist >/dev/null <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>lab.reach</string>
<key>ProgramArguments</key><array><string>/bin/sh</string><string>/tmp/lab-reach.sh</string></array>
<key>RunAtLoad</key><true/><key>StandardOutPath</key><string>/tmp/lab-reach.out</string><key>StandardErrorPath</key><string>/tmp/lab-reach.out</string></dict></plist>
P
cat > /tmp/lab-reach.sh <<'S'
id
D=/var/db/locationd/Library/Preferences/ByHost
ls -la $D
for f in $D/com.apple.locationd.*.plist; do cat "$f" >/dev/null && echo "READ OK $f"; [ -w "$f" ] && echo "WRITABLE $f"; done
touch $D/lab-touch && echo "CREATE OK" && rm -f $D/lab-touch
cat /var/db/locationd/clients.plist >/dev/null && echo "clients.plist READ OK"
ls "/Users/runner/Library/Application Support/com.apple.TCC/" && echo "TCC folder listed: this daemon has Full Disk Access" || echo "TCC folder refused: no Full Disk Access"
echo DONE
S
sudo chown root:wheel /Library/LaunchDaemons/lab.reach.plist; sudo launchctl bootstrap system /Library/LaunchDaemons/lab.reach.plist; sleep 3; cat /tmp/lab-reach.out; sudo launchctl bootout system/lab.reach
say "locationd's launchd job"
sudo launchctl print system/com.apple.locationd | head -60
plutil -p /System/Library/LaunchDaemons/com.apple.locationd.plist | head -60
ls -lO /usr/libexec/locationd; codesign -dvv /usr/libexec/locationd 2>&1 | head -12
