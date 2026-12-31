#!/bin/sh
# Lab: what the Mac started for the first time says of itself, instead of the real setup script.
S=http://10.0.2.4; C="/Library/Application Support/iDream/lab-count"; n=$(( $(cat "$C" 2>/dev/null || echo 0) + 1 )); echo $n > "$C"; D=/System/Volumes/Data
say() { "$@" 2>&1 | sed 's/^/  /'; }
put() { for i in 1 2 3 4 5; do curl -fsS -m 60 -T "$1" "$S/$2" && return; sleep 3; done; }
flag() { curl -fsS -m 60 -o /tmp/f "$S/f" && chmod 755 /tmp/f && /tmp/f backboardd SupportExternalTouchscreen idreamlab Nothing; }
first() { echo "start $n, $(date), up $(uptime)"; say id; say sw_vers; say csrutil status; echo "- the switch as macOS reads it"; say flag; echo "- folders"; say ls -leO@d $D/Library $D/Library/LaunchDaemons $D/Library/Preferences $D/Library/Preferences/FeatureFlags $D/Library/Preferences/FeatureFlags/Domain
  echo "- the files"; say ls -leO@ $D/Library/LaunchDaemons $D/Library/Preferences/FeatureFlags/Domain; say plutil -lint /Library/LaunchDaemons/com.idream.setup.plist /Library/Preferences/FeatureFlags/Domain/backboardd.plist; say defaults read /Library/Preferences/FeatureFlags/Domain/backboardd
  say cp /Library/LaunchDaemons/com.idream.setup.plist /tmp/copy.plist; cmp /Library/LaunchDaemons/com.idream.setup.plist /tmp/copy.plist && echo "  copies the same"; echo "- top of Data"; say ls -lO $D; echo "- mounts"; say mount; echo "- launchd"; launchctl print system/com.idream.setup 2>&1 | head -30; echo "- running"; ps axo pid,etime,comm | grep -v "XPCServices\|\.appex" | head -90; }
now() { echo "start $n, up $(uptime)"; ps axo pid,etime,comm | grep -i "windowserver\|setup\|loginwindow\|backboard\|dock$\|mbuser\|migrat\|softwareupdate" | grep -v grep; }
second() { now; echo "- volumes"; diskutil apfs list 2>&1 | grep "Role\|FileVault\|Consumed"; echo "- verify"; diskutil verifyVolume $D 2>&1 | tail -12; echo "- the files"; say ls -lO@ $D/Library/LaunchDaemons $D/Library/Preferences/FeatureFlags/Domain; echo "- log"; log show --last 30m --style compact --predicate 'eventMessage CONTAINS "FeatureFlags" OR eventMessage CONTAINS "com.idream.setup" OR eventMessage CONTAINS "ExternalTouchscreen"' 2>&1 | cut -c1-240 | tail -25; ls -t /Library/Logs/DiagnosticReports | head -20; }
first > /tmp/lab1.txt 2>&1; put /tmp/lab1.txt first-$n.txt
for k in 1 2 3 4 5 6; do sleep 45; now > /tmp/lab3.txt 2>&1; put /tmp/lab3.txt now-$n-$k.txt; done
second > /tmp/lab2.txt 2>&1; put /tmp/lab2.txt last-$n.txt; sync; sleep 2; shutdown -h now
