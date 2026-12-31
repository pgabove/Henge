say "Q4c the clock"
ls /System/Library/LocationBundles | tr '\n' ' '; echo
ls -la /etc/localtime; pgrep -lx timed; sudo launchctl print system/com.apple.timed 2>/dev/null | grep -E 'path|username|state =' | head -4
sudo ls -la /private/var/db/timed /private/var/db/timed/Library/Preferences 2>&1 | head -20
strings -a /usr/libexec/timed | grep -i -E 'zone|locat' | grep -v '^_' | sort -u | head -50
defaults read /Library/Preferences/com.apple.timezone.auto 2>&1
sub "turn the automatic zone on"
T0=$(now)
sudo defaults write /Library/Preferences/com.apple.timezone.auto Active -bool true
sudo -H -u _timed defaults write com.apple.timed TMAutomaticTimeZoneEnabled -bool YES 2>&1; sudo -H -u _timed defaults read com.apple.timed 2>&1 | head -20
sudo killall cfprefsd; sudo killall timed; sleep 20; ls -la /etc/localtime
relocd; sleep 25; ls -la /etc/localtime
sudo log show --start "$T0" --info --debug --style compact --predicate 'process == "timed" OR process == "timezoneupdates" OR process CONTAINS "tz" OR subsystem CONTAINS "timezone" OR subsystem == "com.apple.timed"' 2>/dev/null | grep -i -E 'zone|locat|tz' | cut -c1-300 | head -40
