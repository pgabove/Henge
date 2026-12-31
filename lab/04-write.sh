say "Q4 preferences, first method: defaults as _locationd"
W() { sudo -H -u _locationd defaults -currentHost write com.apple.locationd "$@"; }
setpos() { W LocationServicesEnabled -bool true; W AllowSimulatedLocations -bool true; W SimulatedLocationLatitude -float "$1"; W SimulatedLocationLongitude -float "$2"; W SimulatedLocationAccuracy -float 15; W SimulatedLocationAltitude -float 47; W SimulatedLocationType -int 1; }
P0=$(pgrep -x locationd); T0=$(now)
setpos 51.4779 -0.0015; sleep 1
sudo plutil -p $BYHOST/com.apple.locationd.*.plist | grep -i -E 'simul|Enabled'
sub "kill as root"; sudo killall -u _locationd locationd; echo "killall rc=$?"; sleep 4; echo "pid $P0 -> $(pgrep -x locationd)"
sub "client, not yet allowed"; probe 10
locd_log "$T0" 'simul|provider' 40
sub "clients.plist now"; sudo plutil -p /var/db/locationd/clients.plist | grep -n -i -A14 'probe' | head -40
