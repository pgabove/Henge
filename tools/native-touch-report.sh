#!/bin/sh
# What macOS on an iDream virtual Mac makes of iDream's touchscreen, as text to send. It reads only and changes nothing.
#
#   sh native-touch-report.sh
#
# The report goes to the clipboard and to native-touch-report.txt in the home folder.

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
OUT="$HOME/native-touch-report.txt"
MATCH='{"VendorID":4617,"ProductID":18516}'

part() { echo; echo "== $*"; }

report() {
    echo "iDream native touch report, $(date '+%m-%d %H:%M')"
    echo "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)). $(csrutil status 2>/dev/null)"

    part "setup log"
    tail -n 16 /Users/Shared/idream-native-touch.log 2>&1 | cut -c1-220
    ls "/Library/Application Support/iDream" /Library/LaunchDaemons/com.idream.nativetouch.plist 2>&1 | cut -c1-120
    echo "flag: $(/usr/libexec/PlistBuddy -c Print /Library/Preferences/FeatureFlags/Domain/backboardd.plist 2>&1 | tr -d '\n' | cut -c1-200)"

    part "hidutil"
    hidutil list --matching "$MATCH" 2>&1 | grep -v '^$' | cut -c1-200 | head -n 12
    for k in displayUUID DisplayIntegrated PrimaryUsage; do hidutil property --matching "$MATCH" --get "$k" 2>&1 | sed 1d | head -n 3; done

    part "registry"
    ioreg -l -w0 -r -c IOHIDDevice 2>/dev/null | awk '
        function flush_node() { if (ours) printf "%s", kept; kept = ""; ours = 0 }
        /\+-o / { flush_node(); kept = substr($0, 1, 140) "\n" }
        /iDream Touchscreen/ { ours = 1 }
        /displayUUID|DisplayIntegrated|"PrimaryUsage"|HIDEventServiceProperties/ { kept = kept substr($0, 1, 260) "\n" }
        END { flush_node() }' | head -n 24

    part "displays"
    osascript -l JavaScript 2>&1 <<'JS' | cut -c1-300
ObjC.import('AppKit');
var out = [];
var s = $.NSScreen.screens;
for (var i = 0; i < s.count; i++) {
  var e = s.objectAtIndex(i), line = 'screen ' + i + ': ' + e.frame.size.width + 'x' + e.frame.size.height;
  try { line += ' ' + ObjC.unwrap(e.performSelector('_UUIDString')); } catch (x) { line += ' (no UUID: ' + x.message + ')'; }
  try { line += ' touch ' + e.valueForKey('touchCapabilities').js; } catch (x) { line += ' touch ?'; }
  out.push(line);
}
out.join('\n');
JS

    part "what WindowServer said (last 3 hours)"
    log show --last 3h --info --style compact --predicate 'process == "WindowServer" AND (eventMessage CONTAINS[c] "digitizer" OR eventMessage CONTAINS[c] "displayUUID" OR eventMessage CONTAINS[c] "touchscreen" OR eventMessage CONTAINS[c] "ExternalTouch")' 2>/dev/null |
        grep -v 'eventMessage CONTAINS' | cut -c1-330 >"/tmp/ntr.$$"
    echo "$(wc -l <"/tmp/ntr.$$" | tr -d ' ') lines"
    # The same thing said again and again counts once: the first of each kind, then the newest.
    awk '{k=$0; sub(/^[^ ]+ +[^ ]+ +/,"",k); gsub(/[0-9a-fx]+/,"#",k); if (!(k in seen)) {seen[k]=1; print}}' "/tmp/ntr.$$" | head -n 25
    echo "-- newest"
    tail -n 12 "/tmp/ntr.$$"
    rm -f "/tmp/ntr.$$"

    part "restarts of WindowServer"
    ls -t /Library/Logs/DiagnosticReports 2>/dev/null | grep -i windowserver | head -n 4

    part "Apple's own bridge"
    ls -l /usr/libexec/AppleVirtualPlatformHIDBridge 2>&1 | cut -c1-140
    pgrep -l AppleVirtualPlatformHIDBridge || echo "not running"
}

main() {
    echo "Reading what macOS knows about the touchscreen. This can take a few minutes."
    report >"$OUT" 2>&1
    pbcopy <"$OUT"
    echo "RESULT: COPIED ($(wc -c <"$OUT" | tr -d ' ') characters). Paste it to Claude, or send the file native-touch-report.txt from your home folder."
}

main
