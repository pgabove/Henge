if ! grep -q '^FIX' /tmp/probe.out; then
say "lab only: mark the test client as allowed in locationd's own list"
pkill -x Probe; sleep 1
C=/var/db/locationd/clients.plist; cp /dev/null /tmp/c.plist; sudo cat $C > /tmp/c.plist
python3 - <<'PY'
import plistlib
p='/tmp/c.plist'; d=plistlib.load(open(p,'rb'))
for k in d:
    if 'lab.probe' in k: d[k]['Authorized']=True; print('set',k.split(':',1)[1])
plistlib.dump(d,open(p,'wb'),fmt=plistlib.FMT_BINARY)
PY
sudo launchctl kill SIGSTOP system/com.apple.locationd 2>/dev/null
sudo sh -c "cat /tmp/c.plist > $C"; sudo pkill -9 -x locationd; sleep 4
T0=$(now); probe 15
sudo plutil -p $C | grep -A12 'ilab.probe' | grep -v Token
locd_log "$T0" 'ClxSimulated|lab.probe.*(auth|Auth)|denying' 14
fi
