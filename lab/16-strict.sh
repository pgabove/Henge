say "The same without the runner's own Full Disk Access"
# /bin/sh becomes /bin/bash, which the runner image gave Full Disk Access; /bin/dash, /bin/cat and /bin/ls have none.
/usr/bin/sudo /usr/bin/sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "select client,auth_value from access where service='kTCCServiceSystemPolicyAllFiles'" | tr '\n' ' '; echo
lp() { local l=$1; shift; local a=""; for x in "$@"; do a="$a<string>$x</string>"; done
  sudo launchctl bootout system/$l 2>/dev/null; sudo rm -f /tmp/$l.out
  sudo tee /Library/LaunchDaemons/$l.plist >/dev/null <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>$l</string><key>ProgramArguments</key><array>$a</array>
<key>RunAtLoad</key><true/><key>StandardOutPath</key><string>/tmp/$l.out</string><key>StandardErrorPath</key><string>/tmp/$l.out</string></dict></plist>
P
  sudo chown root:wheel /Library/LaunchDaemons/$l.plist; sudo launchctl bootstrap system /Library/LaunchDaemons/$l.plist
  for i in $(seq 60); do sleep .5; sudo launchctl print system/$l | grep -q 'state = not running' && break; done
  sed 's/^/   daemon: /' /tmp/$l.out | cut -c1-200 | head -${LPN:-30}; sudo launchctl bootout system/$l 2>/dev/null; }
mkdir -p ~/Library/Mail ~/Library/Messages ~/Library/Safari
T0=$(now)
lp lab.strict /bin/dash /Library/lab/ctl.sh
sudo log show --start "$T0" --info --debug --style compact --predicate 'process == "tccd" OR (process == "kernel" AND sender == "Sandbox")' 2>/dev/null | grep -i -E 'dash|AllFiles' | cut -c1-280 | head -12
sub "the recipe under /bin/dash: no Full Disk Access anywhere in the chain"
lp lab.recipe2 /bin/dash /Library/lab/recipe.sh set 48.8584 2.2945 30 35; sleep 1; probe 6 | grep -E 'FIX #1|END'
sub "the form a SIP-on Mac is reported to accept: launchctl asuser + sudo -u + defaults -currentHost"
sudo tee /Library/lab/as.sh >/dev/null <<'S'
cd /; L=$(id -u _locationd)
for kv in "SimulatedLocationLatitude 51.4779" "SimulatedLocationLongitude -0.0015"; do set -- $kv; launchctl asuser $L sudo -H -u _locationd defaults -currentHost write com.apple.locationd $1 -float "$2"; echo "rc=$?"; done
kill -TERM $(pgrep -x locationd); echo "kill rc=$?"
S
lp lab.as /bin/dash /Library/lab/as.sh; sleep 3; probe 6 | grep -E 'FIX #1|END'
