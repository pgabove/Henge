say "Recipe, run by a root LaunchDaemon under /bin/sh with no privacy grant"
APP=$HOME/Applications/Probe.app; [ -d "$APP" ] || build_probe "$APP" lab.probe
xcrun clang -fobjc-arc -framework AppKit -framework ApplicationServices lab/axdump.m -o /tmp/axdump
sudo mkdir -p /Library/lab; sudo cp lab/recipe.sh /Library/lab/recipe.sh; sudo chown -R root:wheel /Library/lab
# ld LABEL SCRIPT ARGS...: run it as a LaunchDaemon and print its output
ld() { local l=$1; shift; local a=""; for x in "$@"; do a="$a<string>$x</string>"; done
  sudo launchctl bootout system/$l 2>/dev/null; sudo rm -f /tmp/$l.out
  sudo tee /Library/LaunchDaemons/$l.plist >/dev/null <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>$l</string><key>ProgramArguments</key><array><string>/bin/sh</string>$a</array>
<key>RunAtLoad</key><true/><key>StandardOutPath</key><string>/tmp/$l.out</string><key>StandardErrorPath</key><string>/tmp/$l.out</string></dict></plist>
P
  sudo chown root:wheel /Library/LaunchDaemons/$l.plist; sudo launchctl bootstrap system /Library/LaunchDaemons/$l.plist
  for i in $(seq 60); do sleep .5; sudo launchctl print system/$l | grep -q 'state = not running' && break; done
  sed 's/^/   daemon: /' /tmp/$l.out; sudo launchctl bootout system/$l 2>/dev/null; }
R="ld lab.recipe /Library/lab/recipe.sh"
sub "control: is Full Disk Access enforced on this /bin/sh?"
mkdir -p ~/Library/Safari ~/Library/Mail ~/Library/Messages 2>/dev/null
sudo tee /Library/lab/ctl.sh >/dev/null <<'S'
for p in "/Library/Application Support/com.apple.TCC" "/Library/Application Support/com.apple.TCC/TCC.db" /Users/runner/Library/Safari /Users/runner/Library/Mail /Users/runner/Library/Messages /private/var/db/locationd /private/var/db/locationd/clients.plist /private/var/db/locationd/Library/Preferences/ByHost /private/var/db/timed; do
 if [ -d "$p" ]; then ls "$p" >/dev/null 2>/tmp/ctl.e; else head -c 4 "$p" >/dev/null 2>/tmp/ctl.e; fi && echo "OPEN    $p" || echo "REFUSED $p: $(cat /tmp/ctl.e)"; done
S
ld lab.ctl /Library/lab/ctl.sh
sub "the clock's settings before"; sudo -H -u _timed defaults read com.apple.timed; defaults read /Library/Preferences/com.apple.timezone.auto; ls -l /etc/localtime | sed 's/.*-> //'
$R set 51.4779 -0.0015 30 47
sleep 2; /usr/bin/open -n "$APP" --args 20 /tmp/probe.out; sleep 4; lim 20 osascript /tmp/ui.applescript 2>&1 | grep -E 'CLICKED|texts' ; sleep 17; sed 's/^/   client: /' /tmp/probe.out
ls -l /etc/localtime | sed 's/.*-> /clock now: /'
