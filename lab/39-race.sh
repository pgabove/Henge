say "How soon the system's preferences service sees what the session's wrote"
A() { sudo launchctl asuser 205 sudo -H -u _locationd defaults -currentHost "$@"; }; R() { sudo -H -u _locationd defaults -currentHost read com.apple.locationd LabTest 2>/dev/null; }
id -u _locationd
for n in 1 2 3 4 5; do R >/dev/null; A write com.apple.locationd LabTest -int $n; t=$(perl -MTime::HiRes=time -e 'print time'); for i in $(seq 60); do [ "$(R)" = $n ] && break; sleep .1; done; perl -MTime::HiRes=time -e 'printf "write %d seen: %s after %.1f s\n", $ARGV[0], $ARGV[1], time-$ARGV[2]' $n "$(R)" $t; done
A delete com.apple.locationd LabTest
