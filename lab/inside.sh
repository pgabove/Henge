#!/bin/sh
# Lab: what the Mac started for the first time says of itself, instead of the real setup script.
S=http://10.0.2.4; C="/Library/Application Support/iDream/lab-count"; n=$(( $(cat "$C" 2>/dev/null || echo 0) + 1 )); echo $n > "$C"; D=/System/Volumes/Data
say() { "$@" 2>&1 | sed 's/^/  /'; }
first() { echo "start $n, $(date), up $(uptime)"; say id; say sw_vers; say sysctl kern.boottime; echo "- folders"; say ls -leO@d $D $D/Library $D/Library/LaunchDaemons $D/Library/Preferences $D/Library/Preferences/FeatureFlags $D/Library/Preferences/FeatureFlags/Domain
  echo "- the files"; say ls -leO@ $D/Library/LaunchDaemons $D/Library/Preferences/FeatureFlags/Domain; say plutil -lint /Library/LaunchDaemons/com.idream.setup.plist /Library/Preferences/FeatureFlags/Domain/backboardd.plist; say defaults read /Library/Preferences/FeatureFlags/Domain/backboardd
  say cp /Library/LaunchDaemons/com.idream.setup.plist /tmp/copy.plist; say cmp /Library/LaunchDaemons/com.idream.setup.plist /tmp/copy.plist; echo "- top of Data"; say ls -lO $D; echo "- Library"; say ls -lO $D/Library; echo "- mounts"; say mount; echo "- launchd"; say launchctl print system/com.idream.setup | head -40; echo "- running"; ps axo pid,etime,comm | head -200; }
second() { echo "start $n, later, up $(uptime)"; ps axo pid,etime,comm | grep -i "windowserver\|setup\|loginwindow\|backboard\|dock\|idream\|bootinstall\|mbuser"; echo "- volumes"; say diskutil apfs list; echo "- verify"; say diskutil verifyVolume $D | tail -15; echo "- the files"; say ls -lO@ $D/Library/LaunchDaemons $D/Library/Preferences/FeatureFlags/Domain; ls $D/private/var/db | head -200 | tr '\n' ' '; echo; echo "- log"; log show --last 30m --style compact --predicate 'eventMessage CONTAINS "FeatureFlags" OR eventMessage CONTAINS "com.idream.setup" OR eventMessage CONTAINS "ExternalTouchscreen"' 2>&1 | cut -c1-240 | tail -40; }
put() { for i in 1 2 3 4 5; do curl -fsS -m 60 -T "$1" "$S/$2" && return; sleep 3; done; }
first > /tmp/lab1.txt 2>&1; put /tmp/lab1.txt first-$n.txt
sleep 420; second > /tmp/lab2.txt 2>&1; put /tmp/lab2.txt last-$n.txt; sync; sleep 2; shutdown -h now
