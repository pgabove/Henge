say "The one line for the real Mac"
sudo sh -c 'a="launchctl asuser 205 sudo -H -u _locationd defaults -currentHost"; k="com.apple.locationd LabTest"; $a write $k -int 7; sleep 1; [ "$(sudo -H -u _locationd defaults -currentHost read $k)" = 7 ] && killall locationd && echo "RESULT: YES" || echo "RESULT: NO"; $a delete $k'
sleep 3; pgrep -x locationd; sudo -H -u _locationd defaults -currentHost read com.apple.locationd
