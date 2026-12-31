say "Final: cold start, no Full Disk Access anywhere in the chain (/bin/dash), Location Services off before"
APP=$HOME/Applications/Probe.app; [ -d "$APP" ] || build_probe "$APP" lab.probe
xcrun clang -fobjc-arc -framework AppKit -framework ApplicationServices lab/axdump.m -o /tmp/axdump
sudo mkdir -p /Library/lab; sudo cp lab/recipe.sh /Library/lab/recipe.sh; sudo chown -R root:wheel /Library/lab
sed -n '/^lp() {/,/bootout system.\$l 2>.dev.null; }$/p' lab/16-strict.sh > /tmp/lp.sh; . /tmp/lp.sh; type lp | head -1
sudo -H -u _locationd defaults -currentHost read com.apple.locationd LocationServicesEnabled
lp lab.f1 /bin/dash /Library/lab/recipe.sh clock
lp lab.f2 /bin/dash /Library/lab/recipe.sh set 51.4779 -0.0015 30
ls -l /etc/localtime | sed 's/.*-> /clock now: /'
/usr/bin/open -n "$APP" --args 100 /tmp/probe.out; sleep 5; lim 20 osascript /tmp/ui.applescript 2>&1 | grep -E CLICKED; sleep 3
/usr/bin/open -a Weather; sleep 9; lim 20 osascript /tmp/ui.applescript 2>&1 | grep -E CLICKED; sleep 14; lim 30 /tmp/axdump Weather | grep -i 'my location' | head -2
sub "three moves in a row, apps open"
lp lab.f3 /bin/dash /Library/lab/recipe.sh set 48.8584 2.2945 30 35; sleep 3
lp lab.f4 /bin/dash /Library/lab/recipe.sh set 51.4779 -0.0015 30; sleep 3
lp lab.f5 /bin/dash /Library/lab/recipe.sh set 48.8584 2.2945 30 35; sleep 12
ls -l /etc/localtime | sed 's/.*-> /clock now: /'; lim 30 /tmp/axdump Weather | grep -i 'my location' | head -2
sub "how a new client fares 60 s later, and what locationd costs"; sleep 45; sed 's/^/   client: /' /tmp/probe.out; ps -o pid,etime,time,rss,comm -p $(pgrep -x locationd)
sub "undo"; lp lab.f6 /bin/dash /Library/lab/recipe.sh undo; probe 6 | grep -E 'START|FIX|END'
