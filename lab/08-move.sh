say "Q5 moving, with the client left open"
/usr/bin/open -n "$APP" --args 48 /tmp/probe.out; sleep 6
T0=$(now)
sub "A: new numbers only, no restart, then each notification"
setpos 48.8584 2.2945; sleep 5; sed 's/^/   client: /' /tmp/probe.out | tail -2
sudo notifyutil -p com.apple.locationd/Prefs; sleep 5; echo "after com.apple.locationd/Prefs:"; tail -1 /tmp/probe.out
sub "B: restart with killall"; relocd; sleep 7; tail -4 /tmp/probe.out
sub "C: back to the first place, restart with launchctl kickstart -k"; setpos 51.4779 -0.0015; P0=$(pgrep -x locationd); sudo launchctl kickstart -k system/com.apple.locationd; echo "rc=$?"; sleep 6; echo "$P0 -> $(pgrep -x locationd)"; tail -3 /tmp/probe.out
sleep 12; sub "whole client log"; sed 's/^/   client: /' /tmp/probe.out
sub "restart again, nothing written: does it keep the position?"; relocd; sleep 2; probe 8
sub "launchctl kill"; P0=$(pgrep -x locationd); sudo launchctl kill SIGTERM system/com.apple.locationd; echo "rc=$?"; sleep 5; echo "$P0 -> $(pgrep -x locationd)"
sub "crash reports"; ls -la /Library/Logs/DiagnosticReports 2>/dev/null | grep -i locationd; sudo launchctl print system/com.apple.locationd | grep -E 'runs|last exit|state'
