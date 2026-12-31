say "Move to Paris with the apps open; the clock"
/usr/bin/open -n "$APP" --args 40 /tmp/probe.out; sleep 3
$R set 48.8584 2.2945 30 35; sleep 25
sub "client"; sed 's/^/   client: /' /tmp/probe.out; ls -l /etc/localtime | sed 's/.*-> /clock now: /'
sub "Weather in Paris, app left open"; texts Weather 25
pkill -x Weather; sleep 2; /usr/bin/open -a Weather; sleep 14; sub "Weather reopened"; texts Weather 30
sub "clock: automatic zone on through timed's own preference"
sudo -H -u _timed defaults write com.apple.timed TMAutomaticTimeZoneEnabled -bool true; sudo killall timed; sleep 12; ls -l /etc/localtime | sed 's/.*-> /clock now: /'
$R set 51.4779 -0.0015 30 47; for i in 1 2 3 4 5 6; do sleep 5; ls -l /etc/localtime | sed 's/.*-> /clock now: /'; done
