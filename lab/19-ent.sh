say "Which running system programs refuse signals"
for f in /usr/libexec/locationd /usr/libexec/timed /usr/sbin/cfprefsd /usr/sbin/coreaudiod /sbin/launchd; do echo "$f: $(codesign -d --entitlements - --xml $f 2>/dev/null | plutil -convert json -o - - 2>/dev/null | grep -o -E 'com\.apple\.(rootless\.critical|private\.security\.signal-exempt|private\.security\.storage[A-Za-z._-]*)' | sort -u | tr '\n' ' ')"; done
cat > /tmp/show.txt <<'S'
S
