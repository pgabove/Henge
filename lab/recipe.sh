#!/bin/sh
# recipe.sh set LAT LON [ACCURACY_M] [ALTITUDE_M]  |  recipe.sh undo  |  recipe.sh clock
# Root only, from a LaunchDaemon. Gives macOS's own location service a position through its own preferences,
# then restarts it. SIP stays on: "defaults" goes through cfprefsd, which the kernel's policy lets write this
# folder, and a plain kill is allowed for locationd (launchctl kill and kickstart -k are not).
PATH=/usr/bin:/bin:/usr/sbin:/sbin; cd /
D=com.apple.locationd
p() { sudo -n -H -u _locationd defaults -currentHost "$@"; }
restart() {
  old=$(pgrep -x locationd)
  if [ -n "$old" ]; then kill -TERM $old || { echo "RESULT stored, not live yet: could not signal locationd; it takes effect at the next start of the Mac"; return 1; }; fi
  i=0; while [ $i -lt 40 ]; do
    new=$(pgrep -x locationd); [ -n "$new" ] && [ "$new" != "$old" ] && break
    [ $i = 20 ] && launchctl kickstart system/$D
    sleep 0.25; i=$((i+1))
  done
  [ -n "$new" ] && [ "$new" != "$old" ] || { echo "RESULT locationd did not come back"; return 1; }
  echo "locationd $old -> $new"
}
live() { # locationd says itself when it takes a position from its preferences
  i=0; while [ $i -lt 8 ]; do sleep 1
    log show --last 20s --style compact --predicate "process == \"locationd\" AND processID == $new AND eventMessage CONTAINS \"Using simulated location from defaults\"" 2>/dev/null | grep -q "from defaults" && { echo "RESULT live"; return 0; }
    i=$((i+1)); done; echo "RESULT restarted, but locationd did not say it uses the position"; return 1
}
case $1 in
set)
  p write $D LocationServicesEnabled -bool true &&
  p write $D AllowSimulatedLocations -bool true &&
  p write $D SimulatedLocationLatitude -float "$2" &&
  p write $D SimulatedLocationLongitude -float "$3" &&
  p write $D SimulatedLocationAccuracy -float "${4:-30}" || { echo "RESULT refused: preferences"; exit 1; }
  if [ -n "$5" ]; then p write $D SimulatedLocationAltitude -float "$5"; p write $D SimulatedLocationAltitudeAccuracy -float 10
  else p delete $D SimulatedLocationAltitude 2>/dev/null; p delete $D SimulatedLocationAltitudeAccuracy 2>/dev/null; fi
  echo "stored $(p read $D SimulatedLocationLatitude),$(p read $D SimulatedLocationLongitude)"; restart && live;;
undo)
  for k in AllowSimulatedLocations SimulatedLocationLatitude SimulatedLocationLongitude SimulatedLocationAccuracy SimulatedLocationAltitude SimulatedLocationAltitudeAccuracy; do p delete $D $k 2>/dev/null; done
  restart;;
clock) sudo -n -H -u _timed defaults write com.apple.timed TMAutomaticTimeZoneEnabled -bool true && echo "clock follows the position";;
esac
