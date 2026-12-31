say "Q1b what SIP would add"
python3 - <<'PY'
import plistlib
d=plistlib.load(open('/System/Library/Sandbox/com.apple.xpc.launchd.rootless.plist','rb'))
def walk(x,p=''):
    if isinstance(x,dict):
        for k,v in x.items(): walk(v,p+'/'+str(k))
    elif isinstance(x,list): print(p,len(x),'items; naming location/time:',[i for i in x if 'locat' in str(i).lower() or 'timed' in str(i).lower()])
    elif 'locat' in p.lower() or 'timed' in p.lower(): print(p,x)
print(list(d.keys())); walk(d)
PY
grep -n -E '/private/var/db|/var/db|/private/var' /System/Library/Sandbox/rootless.conf | head -40
sub "is Full Disk Access enforced here at all? (control for the reach test)"
cat > /tmp/lab-ctl.sh <<'S'
for p in "/Library/Application Support/com.apple.TCC/TCC.db" /Users/runner/Library/Safari /Users/runner/Library/Mail /Users/runner/Library/Messages /Users/runner/Library/Suggestions /var/db/locationd/clients.plist /var/db/timed; do
 if [ -d "$p" ]; then ls "$p" >/dev/null 2>/tmp/e && echo "OPEN    $p" || echo "REFUSED $p $(cat /tmp/e)"; else head -c 4 "$p" >/dev/null 2>/tmp/e && echo "OPEN    $p" || echo "REFUSED $p $(cat /tmp/e)"; fi; done
echo DONE
S
mkdir -p ~/Library/Safari ~/Library/Mail ~/Library/Messages 2>/dev/null
sudo sed -e 's/lab.reach/lab.ctl/;s#/tmp/lab-reach.sh#/tmp/lab-ctl.sh#;s#/tmp/lab-reach.out#/tmp/lab-ctl.out#g' /Library/LaunchDaemons/lab.reach.plist | sudo tee /Library/LaunchDaemons/lab.ctl.plist >/dev/null
sudo chown root:wheel /Library/LaunchDaemons/lab.ctl.plist; T0=$(now); sudo launchctl bootstrap system /Library/LaunchDaemons/lab.ctl.plist; sleep 4; cat /tmp/lab-ctl.out
sudo log show --start "$T0" --info --debug --style compact --predicate 'process == "tccd" OR process == "sandboxd" OR sender == "Sandbox"' 2>/dev/null | grep -i -E 'lab-ctl|/bin/sh|AllFiles|deny|locationd' | cut -c1-260 | head -20
sub "TCC grants the runner image made"; sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "select service,client,auth_value from access" 2>&1 | grep -i -E 'AllFiles|Access|/bin/' | head -30
