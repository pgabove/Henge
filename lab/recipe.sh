#!/bin/sh
# recipe.sh set LAT LON [ACCURACY_M] [ALTITUDE_M]  |  recipe.sh undo
# Root only. Gives macOS's own location service a position through its own preferences, then restarts it.
PATH=/usr/bin:/bin:/usr/sbin:/sbin; cd /
D=com.apple.locationd
p() { sudo -n -H -u _locationd defaults -currentHost "$@"; }
restart() {
  old=$(pgrep -x locationd)
  if [ -n "$old" ]; then kill -TERM $old || killall locationd || { echo "REFUSED: could not signal locationd ($old)"; return 1; }; fi
  i=0; while [ $i -lt 40 ]; do
    new=$(pgrep -x locationd); [ -n "$new" ] && [ "$new" != "$old" ] && { echo "locationd $old -> $new"; return 0; }
    [ $i = 20 ] && launchctl kickstart system/$D
    sleep 0.25; i=$((i+1))
  done; echo "locationd did not come back"; return 1
}
case $1 in
set)
  p write $D LocationServicesEnabled -bool true &&
  p write $D AllowSimulatedLocations -bool true &&
  p write $D SimulatedLocationLatitude -float "$2" &&
  p write $D SimulatedLocationLongitude -float "$3" &&
  p write $D SimulatedLocationAccuracy -float "${4:-30}" &&
  p write $D SimulatedLocationType -int 1 || { echo "REFUSED: preferences"; exit 1; }
  if [ -n "$5" ]; then p write $D SimulatedLocationAltitude -float "$5"; p write $D SimulatedLocationAltitudeAccuracy -float 10; fi
  echo "stored $(p read $D SimulatedLocationLatitude),$(p read $D SimulatedLocationLongitude)"; restart;;
undo)
  for k in AllowSimulatedLocations SimulatedLocationLatitude SimulatedLocationLongitude SimulatedLocationAccuracy SimulatedLocationType SimulatedLocationAltitude SimulatedLocationAltitudeAccuracy; do p delete $D $k 2>/dev/null; done
  restart;;
esac
