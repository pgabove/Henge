say "Loose ends"
K="SimulatedLocationLatitude SimulatedLocationLongitude"; D=com.apple.locationd
U=$(sudo ls $BYHOST | sed -n 's/com.apple.locationd.\([0-9A-F-]*\).plist/\1/p' | head -1)
again() { sudo kill -TERM $(pgrep -x locationd); sleep 3; echo "[$1]"; probe 5 | grep -E 'FIX #1|END'; }
sudo /bin/sh /Library/lab/recipe.sh undo
sudo defaults write /Library/Preferences/$D SimulatedLocationLatitude -float 48.8584; sudo defaults write /Library/Preferences/$D SimulatedLocationLongitude -float 2.2945; again "/Library/Preferences only"; sudo rm -f /Library/Preferences/$D.plist; sudo killall cfprefsd
sudo defaults write $BYHOST/$D.$U SimulatedLocationLatitude -float 48.8584; echo "rc=$?"; sudo defaults write $BYHOST/$D.$U SimulatedLocationLongitude -float 2.2945; sleep 1; sudo killall cfprefsd; sleep 1; sudo ls -l $BYHOST/$D.$U.plist; again "root writes the file by path, then cfprefsd restarted"
sudo /bin/sh /Library/lab/recipe.sh undo
sub "clock: is the switch noticed without restarting timed?"
sudo -H -u _timed defaults read com.apple.timed TMAutomaticTimeZoneEnabled; ls -l /etc/localtime | sed 's/.*-> /clock now: /'
sudo -H -u _timed defaults write com.apple.timed TMAutomaticTimeZoneEnabled -bool true
sudo /bin/sh /Library/lab/recipe.sh set 48.8584 2.2945 30; for i in 1 2 3; do sleep 6; ls -l /etc/localtime | sed 's/.*-> /clock now: /'; done
P0=$(pgrep -x timed); sudo kill -TERM $P0; for i in 1 2 3; do sleep 5; ls -l /etc/localtime | sed 's/.*-> /after restarting timed: /'; done; echo "timed $P0 -> $(pgrep -x timed)"
sudo /bin/sh /Library/lab/recipe.sh set 51.4779 -0.0015 30; for i in 1 2 3; do sleep 5; ls -l /etc/localtime | sed 's/.*-> /moved, clock now: /'; done
sub "Maps, tracking pressed"; pkill -x Maps; /usr/bin/open -a Maps; sleep 8; for x in "Not Now" Continue; do lim 15 /tmp/axdump Maps press "$x" | grep pressed; done; lim 20 osascript /tmp/ui.applescript 2>&1 | grep CLICKED; sleep 3
lim 20 /tmp/axdump Maps press Tracking | grep pressed; sleep 9; lim 30 /tmp/axdump Maps | grep -E 'Tracking|desc=' | sort -u | cut -c1-120 | head -40
