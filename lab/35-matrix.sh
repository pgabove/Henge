say "Client refusals again, one at a time, with cfprefsd's own words"
sed -n "/^cat > .tmp.sc.c/,/^xcrun clang/p" lab/32-matrix.sh > /tmp/mk.sh; . /tmp/mk.sh
D=com.apple.locationd; P() { sudo -H -u _locationd defaults -currentHost "$@"; }
P write $D LabTest -int 1
BH=/private$(sudo find /var/db/locationd/Library/Preferences/ByHost -name 'com.apple.locationd.*.plist' | grep -v notback | head -1)
L='(subpath "/private/var/db/locationd")'; W='(preference-domain "com.apple.locationd")'
CH="file-write-data 1 $BH user-preference-write 6 $D"
one() { local name=$1 prof=$2 n=$RANDOM t0 r; t0=$(now); echo "## $name"
  sudo -H -u _locationd sandbox-exec -p "(version 1)(allow default)$prof" /tmp/sc $CH | tail -2 | sed 's#/private/var/db/locationd/Library/Preferences/ByHost/##' | cut -c1-140
  sudo -H -u _locationd sandbox-exec -p "(version 1)(allow default)$prof" defaults -currentHost write $D LabTest -int $n; echo "   write rc=$?"
  sleep 1; r=$(P read $D LabTest 2>/dev/null); [ "$r" = $n ] && echo "   RESULT taken" || echo "   RESULT not taken (now '$r', wanted $n)"
  sudo log show --start "$t0" --info --debug --style compact --predicate '(process == "cfprefsd" OR process == "defaults" OR (process == "kernel" AND sender == "Sandbox")) AND (eventMessage CONTAINS "locationd" OR eventMessage CONTAINS "reject" OR eventMessage CONTAINS "sandbox access")' 2>/dev/null | grep -v -E 'system-info|Sandbox apply|^Timestamp' | cut -c1-420 | tail -5; }
one "file-write-data only" "(deny file-write-data $L)"
one "file-write* " "(deny file-write* $L)"
one "file-write-data and file-write-create" "(deny file-write-data $L)(deny file-write-create $L)"
one "domain only" "(deny user-preference-write $W)"
one "domain and file-write-data" "(deny user-preference-write $W)(deny file-write-data $L)"
one "file-read-data only" "(deny file-read-data $L)"
sub "the same with no value there before"; P delete $D LabTest; one "file-write*, new key" "(deny file-write* $L)"
sub "an ordinary domain of the user's, as a control"; defaults write lab.ctl a -int 1; sleep 1
sandbox-exec -p '(version 1)(allow default)(deny file-write* (subpath "/Users/runner/Library/Preferences"))' defaults write lab.ctl a -int 2; echo "rc=$? value $(defaults read lab.ctl a)"
sandbox-exec -p '(version 1)(allow default)(deny file-write* (subpath "/Users/runner/Library/Preferences"))' defaults write lab.new a -int 2; echo "new domain rc=$? value $(defaults read lab.new a)"
P delete $D LabTest
