say "Q3b/Q4b the permission prompt, answered the way a person does"
APP=$HOME/Applications/Probe.app; [ -d "$APP" ] || build_probe "$APP" lab.probe
W() { sudo -H -u _locationd defaults -currentHost write com.apple.locationd "$@"; }
setpos() { W LocationServicesEnabled -bool true; W AllowSimulatedLocations -bool true; W SimulatedLocationLatitude -float "$1"; W SimulatedLocationLongitude -float "$2"; W SimulatedLocationAccuracy -float 15; W SimulatedLocationAltitude -float 47; W SimulatedLocationType -int 1; }
relocd() { P0=$(pgrep -x locationd); sudo killall -u _locationd locationd; for i in $(seq 40); do sleep .25; P1=$(pgrep -x locationd); [ -n "$P1" ] && [ "$P1" != "$P0" ] && break; done; echo "locationd $P0 -> $P1 after about $((i*250)) ms"; }
setpos 51.4779 -0.0015; relocd; sleep 2
/usr/bin/open -n "$APP" --args 45 /tmp/probe.out; sleep 5
ps -axo pid,user,comm | grep -i -E 'CoreLocationAgent|UserNotificationCenter|universalAccessAuth|CoreServicesUIAgent' | grep -v grep
cat > /tmp/ui.applescript <<'A'
on run
 set out to ""
 tell application "System Events"
  repeat with pn in {"CoreLocationAgent", "UserNotificationCenter", "CoreServicesUIAgent", "NotificationCenter", "Probe"}
   if exists process pn then
    tell process pn
     set out to out & pn & " windows=" & (count of windows) & linefeed
     repeat with w in windows
      try
       set bn to ""
       repeat with b in (every button of w)
        set bn to bn & "[" & (name of b as text) & "/" & (description of b as text) & "]"
       end repeat
       set out to out & "  buttons " & bn & linefeed
       set out to out & "  texts " & ((value of every static text of w) as text) & linefeed
      end try
      try
       click button "Allow" of w
       set out to out & "  CLICKED Allow" & linefeed
      end try
     end repeat
    end tell
   end if
  end repeat
 end tell
 return out
end run
A
lim 25 osascript /tmp/ui.applescript 2>&1 | head -40
sleep 12; sed 's/^/   client: /' /tmp/probe.out
sudo plutil -p /var/db/locationd/clients.plist | grep -A12 'ilab.probe' | grep -v Token
