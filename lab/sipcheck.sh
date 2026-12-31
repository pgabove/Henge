#!/bin/sh
# For the real virtual Mac, SIP on: sudo sh sipcheck.sh. Writes and removes one harmless key, restarts locationd once.
cd /; csrutil status; sw_vers -productVersion
p() { sudo -n -H -u _locationd defaults -currentHost "$@"; }
p write com.apple.locationd LabTest -int 1; echo "write rc=$?"; sleep 2
grep -l LabTest /var/db/locationd/Library/Preferences/ByHost/com.apple.locationd.*.plist && echo "ON DISK yes" || echo "ON DISK no"
p delete com.apple.locationd LabTest
o=$(pgrep -x locationd); kill -TERM $o; echo "kill rc=$?"; sleep 4; echo "locationd $o -> $(pgrep -x locationd)"
