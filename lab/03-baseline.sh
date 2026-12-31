say "Q3 baseline: nothing changed"
APP=$HOME/Applications/Probe.app; build_probe "$APP" lab.probe
pgrep -lx locationd; T0=$(now); probe 12
sudo -H -u _locationd defaults -currentHost read com.apple.locationd LocationServicesEnabled
sub "the client's entry in clients.plist"
sudo plutil -p /var/db/locationd/clients.plist | grep -n -i -A12 'probe' | head -40
sudo plutil -p /var/db/locationd/clients.plist | wc -l
locd_log "$T0" 'provider|lab.probe|LocationServicesEnabled|wifi.*avail|denied|authoriz' 40
