say "Apple's own apps"
texts() { lim 30 /tmp/axdump "$1" | sort -u | grep -v -E 'AXButton title=(Close|Minimize)' | cut -c1-200 | head -${2:-45}; }
T0=$(now); /usr/bin/open -a Weather; sleep 9
lim 20 osascript /tmp/ui.applescript 2>&1 | grep -E 'CLICKED|texts'
for b in Continue "Not Now"; do lim 15 /tmp/axdump Weather press "$b" | grep pressed; done; sleep 3
lim 20 osascript /tmp/ui.applescript 2>&1 | grep -E 'CLICKED|texts'; sleep 14
sub "Weather at Greenwich"; texts Weather 60
/usr/bin/open -a Maps; sleep 8; for b in Continue "Not Now"; do lim 15 /tmp/axdump Maps press "$b" | grep pressed; done
lim 20 osascript /tmp/ui.applescript 2>&1 | grep -E 'CLICKED|texts'; sleep 5
lim 20 /tmp/axdump Maps press "Current Location"; lim 20 /tmp/axdump Maps press "Show Current Location"; sleep 6
sub "Maps at Greenwich"; texts Maps 45
sub "who asked locationd"; sudo plutil -p /var/db/locationd/clients.plist | grep -E '=> \{|Authorized|TimeStarted' | sed 's/^  "[0-9A-F-]*:/  "/' | grep -B1 -E 'Authorized|TimeStarted' | head -50
