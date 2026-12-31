# Shared by the lab steps.
PB=/usr/libexec/PlistBuddy
BYHOST=/var/db/locationd/Library/Preferences/ByHost
say() { echo; echo "=================== $*"; }
sub() { echo "--- $*"; }
now() { date '+%Y-%m-%d %H:%M:%S'; }
# lim SECONDS CMD...: run with a time limit
lim() { local s=$1; shift; perl -e 'alarm shift; exec @ARGV' "$s" "$@"; }
build_probe() {
  local app=$1 id=$2
  mkdir -p "$app/Contents/MacOS"
  cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string><key>CFBundleExecutable</key><string>Probe</string>
<key>CFBundleName</key><string>Probe</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string>
<key>NSLocationUsageDescription</key><string>Lab test</string>
<key>NSLocationWhenInUseUsageDescription</key><string>Lab test</string>
<key>NSLocationAlwaysAndWhenInUseUsageDescription</key><string>Lab test</string>
</dict></plist>
P
  xcrun clang -fobjc-arc -Wno-deprecated-declarations -framework AppKit -framework CoreLocation lab/probe.m -o "$app/Contents/MacOS/Probe" && codesign -f -s - "$app"
}
# probe SECONDS: run the client as the logged-in user and print what it got
probe() {
  rm -f /tmp/probe.out; /usr/bin/open -n "$APP" --args "$1" /tmp/probe.out || echo "open failed"
  sleep $(( $1 + 2 )); sed 's/^/   client: /' /tmp/probe.out
}
# locd_log START [REGEX]: locationd's log since START, short
locd_log() {
  sudo log show --start "$1" --info --debug --style compact --predicate 'process == "locationd"' 2>/dev/null > /tmp/locd.log
  echo "   (locationd log lines: $(wc -l < /tmp/locd.log))"
  grep -i -E "${2:-simulat}" /tmp/locd.log | cut -c1-330 | head -${3:-25}
}
