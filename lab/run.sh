#!/bin/bash
# What the setup does on a real macOS 27, with share.c itself as the host at 10.0.2.4 port 80.
cd "$(dirname "$0")/.." || exit 1
h() { echo; echo "=================== $*"; }
D="/Library/Application Support/iDream"

h environment
sw_vers; csrutil status; id -un; stat -f %Su /dev/console; curl --version | head -1
ps -axo pid,lstart,comm | grep -E 'WindowServer|Dock$|cfprefsd|locationd|timed' | head -20
sysctl kern.bootsessionuuid

h "compiles for the iPad"
for f in host/share.c ios/Henge/Native/henge-vm.c; do xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -std=c11 -Wall -Wextra -Icore -Ihost -Idevices -Iios/Henge/Native -fsyntax-only $f && echo "ok $f"; done
h "the tests with stand-ins, here"
make test-setup 2>&1 | grep -vE '^hengevm: share|^clang' | tail -60

h build
clang -std=c11 -Wall -Wextra -O1 -g -Ihost -fsanitize=address,undefined tests/test_share_setup.c host/share.c -o /tmp/tss && /tmp/tss
/tmp/tss daemon >/tmp/com.idream.setup.plist; /tmp/tss flag >/tmp/flag.plist; plutil -lint /tmp/com.idream.setup.plist /tmp/flag.plist
clang -std=c11 -Wall -Wextra -O1 -g -Ihost tests/share_host.c host/share.c -o /tmp/share_host || exit 1
make -s build/henge-agent.gz || exit 1
mkdir -p /tmp/app /tmp/folder; cp build/henge-agent.gz tools/native-touch.sh tools/idream-setup.sh /tmp/app/; ls -l /tmp/app
otool -L build/henge-agent | head; echo hello >/tmp/folder/hello.txt

host_up() { # the app starts
  rm -f /tmp/cmd; mkfifo /tmp/cmd; sudo HV_SHARE_LOG=1 /tmp/share_host 10.0.2.4 80 /tmp/folder /tmp/app/henge-agent.gz </tmp/cmd >>/tmp/host.out 2>>/tmp/host.err & exec 3>/tmp/cmd; sleep 1
}
tell() { echo "$*" >&3; sleep 0.3; }
status() { : >/tmp/host.out; tell status; cat /tmp/host.out; }
host_down() { tell quit; exec 3>&-; sleep 1; }
look() {
  echo "-- $1"; status
  echo "timed $(sudo -H -u _timed defaults read com.apple.timed TMAutomaticTimeZoneEnabled 2>&1 | tail -1) $(pgrep -x timed)"
  echo "zone $(readlink /etc/localtime) auto $(defaults read /Library/Preferences/com.apple.timezone.auto Active 2>&1 | tail -1)"
  launchctl print gui/501/com.henge.agent 2>&1 | grep -E 'state =|program =|path =|pid =' ; pgrep -lx henge-agent
  mount | grep iDream; ls -l "$HOME/iDream" 2>&1 | head -3
}
sudo ifconfig lo0 alias 10.0.2.4; echo "alias $?"

h "an agent from an earlier iDream, set up by hand"
host_up
curl -s http://10.0.2.4/.idream/install | sh; sleep 4; look "by hand"; ls -l ~/Library/LaunchAgents

h "the daemon, exactly as the app writes it"
sudo -H -u _timed defaults write com.apple.timed TMAutomaticTimeZoneEnabled -bool true; sudo defaults write /Library/Preferences/com.apple.timezone.auto Active -bool true; sudo killall timed
tell zone America/New_York; tell location 51.4779 -0.0015 20
sudo mkdir -p /Library/Preferences/FeatureFlags/Domain
sudo cp /tmp/com.idream.setup.plist /Library/LaunchDaemons/; sudo chown root:wheel /Library/LaunchDaemons/com.idream.setup.plist; sudo chmod 644 /Library/LaunchDaemons/com.idream.setup.plist
pgrep -x locationd
sudo launchctl bootstrap system /Library/LaunchDaemons/com.idream.setup.plist; echo "bootstrap $?"
sleep 45; look "after 45 s"; cat /Users/Shared/idream-setup.log; ls -lR "$D"
sudo launchctl print system/com.idream.setup | grep -E 'state|pid|exit'
ls -l /Library/LaunchDaemons /Library/LaunchAgents /Library/Preferences/FeatureFlags/Domain; cat /Library/Preferences/FeatureFlags/Domain/backboardd.plist
defaults read /Library/Preferences/com.apple.SoftwareUpdate; defaults read /Library/Preferences/com.apple.commerce
softwareupdate --schedule
pgrep -x locationd; sudo sh -c 'plutil -p /var/db/locationd/Library/Preferences/ByHost/com.apple.locationd.*.plist'; sudo cat "$D/setup/location.before" "$D/setup/updates.before" "$D/setup/timezone.before"
sudo log show --last 2m --info --predicate 'process == "locationd" AND eventMessage CONTAINS[c] "simulated"' --style compact | cut -c1-300 | tail -8
cat ~/Library/Logs/henge-agent.log | tail -5
echo copied from the Mac | pbcopy; sleep 3; tell clip fromipad; sleep 2; pbpaste; echo

h "the iPad's zone changes, then a zone picked on the Mac"
tell zone Asia/Kolkata; sleep 15; look "Kolkata"
sudo systemsetup -settimezone Europe/Paris >/dev/null 2>&1; sudo launchctl kickstart -k system/com.idream.setup; sleep 25; look "Paris picked, next start"

h "timed starts again, as with the Mac: the zone stays"
sudo killall timed; sleep 20; readlink /etc/localtime
sudo log show --last 3m --info --predicate 'process == "locationd" AND eventMessage CONTAINS[c] "from defaults"' --style compact | cut -c1-300 | tail -3

h "the agent as Setup Assistant's user"
sudo -u _mbsetupuser "$D/henge-agent" & sleep 4; P=$(pgrep -u _mbsetupuser -x henge-agent); ps -o pid,uid,state,time,command -p "$P"; sudo lsof -nP -p "$P" | grep -c TCP; sudo kill "$P"

h "another run of the app, with another agent"
sleep 1; host_down; sleep 3
(gunzip -c /tmp/app/henge-agent.gz; echo) | gzip -9 -n >/tmp/app/n.gz; mv /tmp/app/n.gz /tmp/app/henge-agent.gz
echo "# another version" >>/tmp/app/idream-setup.sh
A=$(pgrep -x henge-agent)
host_up; tell zone Asia/Kolkata; tell location 51.478 -0.0016 20; sleep 40; look "new app"; echo "agent was $A"; cat /Users/Shared/idream-setup.log
sudo cksum "$D/idream-setup.sh" /tmp/app/idream-setup.sh

h "touch: its own log"
sleep 45; cat /Users/Shared/idream-native-touch.log; status

h "idle: processes started in 60 s, and requests"
wc -l </tmp/host.err; sudo log show --last 1m --predicate 'process == "kernel"' >/dev/null 2>&1; sleep 60; wc -l </tmp/host.err; tail -3 /tmp/host.err
ps -axo pid,ppid,time,command | grep -E 'idream|share_host' | grep -v grep

h "undo"
sh "$D/idream-setup.sh" check
sudo sh "$D/idream-setup.sh" undo; echo "undo $?"; ls -la "$D" /Library/LaunchDaemons /Library/LaunchAgents 2>&1; pgrep -lx henge-agent
sudo sh -c 'plutil -p /var/db/locationd/Library/Preferences/ByHost/com.apple.locationd.*.plist'; defaults read /Library/Preferences/com.apple.SoftwareUpdate; defaults read /Library/Preferences/com.apple.timezone.auto

h "from Terminal"
time (curl -fsS http://10.0.2.4/.idream/setup | sudo sh); echo "exit $?"
look "from Terminal"; sudo launchctl print system/com.idream.setup | grep -E 'state|pid'
curl -s http://10.0.2.4/.idream/install | sh; pgrep -lx henge-agent; ls ~/Library/LaunchAgents
sudo sh "$D/idream-setup.sh" undo; look "undone"
sudo -H -u _locationd defaults -currentHost read com.apple.locationd
exit 0
