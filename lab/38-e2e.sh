say "The script's own functions, with the client's file writes refused as SIP refuses them without Full Disk Access"
APP=$HOME/Applications/Probe.app; [ -d "$APP" ] || build_probe "$APP" lab.probe
mkdir -p /private/tmp/emu; cat > /private/tmp/emu/defaults <<'Z'
#!/bin/sh
exec /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny file-write* (subpath "/private/var/db/locationd"))' /usr/bin/defaults "$@"
Z
chmod 755 /private/tmp/emu /private/tmp/emu/defaults
sudo mkdir -p /Library/lab; sudo cp lab/setup-old.sh lab/setup-new.sh lab/e2e.sh /Library/lab/; sudo chown -R root:wheel /Library/lab
sed -n '/^lp() {/,/bootout system.\$l 2>.dev.null; }$/p' lab/16-strict.sh | sed 's/seq 60/seq 160/' > /tmp/lp.sh; . /tmp/lp.sh
V() { sudo -H -u _locationd defaults -currentHost read com.apple.locationd 2>/dev/null | tr -d '\n' | tr -s ' '; echo; }
F() { sudo sh -c 'cat /private/var/db/locationd/Library/Preferences/ByHost/com.apple.locationd.????????-*.plist' | plutil -convert json -o - - ; echo; }
sub "at the start"; V; pgrep -x locationd
sub "old script"; lp lab.old /bin/sh /Library/lab/e2e.sh old set 51.4779 -0.0015; V
sudo rm -rf /private/tmp/state
sub "new script, Greenwich"; lp lab.n1 /bin/sh /Library/lab/e2e.sh new set 51.4779 -0.0015; echo "seen: $(V)"; echo "disk: $(F)"; sudo cat /private/tmp/state/location.before
rm -f /tmp/probe.out; /usr/bin/open -n "$APP" --args 20 /tmp/probe.out; sleep 5; lim 20 osascript /tmp/ui.applescript 2>&1 | grep -E CLICKED; sleep 17; sed 's/^/   client: /' /tmp/probe.out
sub "new script, Paris"; lp lab.n2 /bin/sh /Library/lab/e2e.sh new set 48.8584 2.2945; echo "seen: $(V)"; probe 6 | grep -E 'FIX #1|END'
sub "and back to Greenwich at once"; lp lab.n3 /bin/sh /Library/lab/e2e.sh new set 51.4779 -0.0015; probe 6 | grep -E 'FIX #1|END'
sub "a minute later, both views and the disk"; sleep 45; echo "seen: $(V)"; echo "disk: $(F)"
sub "like a new start: every preferences service and locationd gone at once"; sudo killall cfprefsd locationd; sleep 5; echo "seen: $(V)"; probe 6 | grep -E 'FIX #1|END'
sub "undone"; lp lab.n4 /bin/sh /Library/lab/e2e.sh new back; echo "seen: $(V)"; echo "disk: $(F)"; probe 6 | grep -E 'FIX|END'
