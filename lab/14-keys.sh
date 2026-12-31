say "Which names matter, and which ways of writing them"
K="AllowSimulatedLocations SimulatedLocationLatitude SimulatedLocationLongitude SimulatedLocationAccuracy SimulatedLocationType SimulatedLocationAltitude SimulatedLocationAltitudeAccuracy"
D=com.apple.locationd; W() { sudo -H -u _locationd defaults -currentHost write "$@"; }
wipe() { for k in $K; do sudo -H -u _locationd defaults -currentHost delete $D $k 2>/dev/null; sudo -H -u _locationd defaults -currentHost delete $D.notbackedup $k 2>/dev/null; done; sudo rm -f /Library/Preferences/$D.plist "/Library/Managed Preferences/$D.plist"; }
try() { sudo kill -TERM $(pgrep -x locationd); sleep 3; probe 5 | grep -E 'FIX #1|END' | sed "s/^/ [$1]/"; }
U=$(sudo ls $BYHOST | sed -n 's/com.apple.locationd.\([0-9A-F-]*\).plist/\1/p' | head -1); F=$BYHOST/$D.$U.plist
wipe; try "undone: nothing set"
W $D SimulatedLocationLatitude -float 48.8584; W $D SimulatedLocationLongitude -float 2.2945; try "latitude and longitude alone"
W $D AllowSimulatedLocations -bool false; try "the same, AllowSimulatedLocations false"
W $D SimulatedLocationType -int 4; try "type 4"
W $D SimulatedLocationAltitude -float 35; W $D SimulatedLocationAltitudeAccuracy -float 10; try "altitude and its accuracy"
wipe; W $D.notbackedup SimulatedLocationLatitude -float 48.8584; W $D.notbackedup SimulatedLocationLongitude -float 2.2945; try "notbackedup domain only"
wipe; sudo defaults write /Library/Preferences/$D SimulatedLocationLatitude -float 48.8584; sudo defaults write /Library/Preferences/$D SimulatedLocationLongitude -float 2.2945; try "/Library/Preferences only"
wipe; sudo $PB -c "Add :SimulatedLocationLatitude real 48.8584" -c "Add :SimulatedLocationLongitude real 2.2945" "/Library/Managed Preferences/$D.plist" >/dev/null; sudo killall cfprefsd; try "Managed Preferences only"
wipe; sudo defaults write $BYHOST/$D.$U SimulatedLocationLatitude -float 48.8584; sudo defaults write $BYHOST/$D.$U SimulatedLocationLongitude -float 2.2945; sudo ls -l $F; try "root writes the file by path"
wipe; sleep 1; sudo ls -l $F; sudo $PB -c "Add :SimulatedLocationLatitude real 48.8584" -c "Add :SimulatedLocationLongitude real 2.2945" $F; sudo killall cfprefsd; sudo ls -l $F; try "PlistBuddy, then cfprefsd restarted"
wipe; sudo ls -l $F; sudo -H -u _locationd defaults -currentHost read $D
sub "seven restarts in a row"
for i in 1 2 3 4 5 6 7; do sudo sh /Library/lab/recipe.sh set 51.4779 -0.0015 30 | tail -1; done; probe 6; ls /Library/Logs/DiagnosticReports | grep -i -c locationd
sub "idle for 100 s, then a new client"; sleep 100; probe 6
sub "undo with the recipe"; $R undo; probe 6; sudo -H -u _locationd defaults -currentHost read $D
