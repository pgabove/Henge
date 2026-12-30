#!/bin/sh
# Native touch inside macOS on an iDream virtual Mac, with macOS's own tools and its protections left on.
#
#   sudo sh native-touch.sh          try it, and set it up if macOS takes it
#   sh native-touch.sh check         what macOS did with the touchscreen since the last start
#   sudo sh native-touch.sh undo     take everything out again
#
# macOS 27 lets a USB touchscreen touch only a display that its HID service names in a "displayUUID" string.
# WindowServer looks once, when the service appears, and logs "digitizer service has no usable displayUUID
# property" otherwise. iDream's touchscreen (1209:4854) can't bring that string along over USB, so this puts it on
# the service with Apple's hidutil and has WindowServer look again. It also turns on macOS's own switch for
# touchscreens that Apple didn't build in (the backboardd feature flag SupportExternalTouchscreen, off by default).
#
# The tag is gone after every restart of the virtual Mac, so a LaunchDaemon (com.idream.nativetouch) puts it back
# at the login screen and restarts WindowServer there, before anyone is logged in. If the window server keeps
# restarting after that, it takes the tag off. If nobody gets past the login screen two starts in a row, it stays
# off. Turning iDream's Settings > macOS Touchscreen > Give the Mac a Touchscreen off also stops all of it.
#
# No entitlement, no virtual device, nothing that needs System Integrity Protection off.
# Log: /Users/Shared/idream-native-touch.log

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

DIR="/Library/Application Support/iDream"
SELF="$DIR/native-touch.sh"
UUID_FILE="$DIR/display-uuid"
PENDING="$DIR/native-touch.pending"
PLIST="/Library/LaunchDaemons/com.idream.nativetouch.plist"
FLAGS="/Library/Preferences/FeatureFlags/Domain/backboardd.plist"
LOG="${IDREAM_TOUCH_LOG:-/Users/Shared/idream-native-touch.log}"
MATCH='{"VendorID":4617,"ProductID":18516}'

say() {
    echo "$*"
    echo "[$(date '+%m-%d %H:%M:%S')] $*" >>"$LOG" 2>/dev/null
}

need_root() {
    [ "$(id -u)" = 0 ] && return 0
    echo "Put sudo in front of this command, and type your Mac password when it asks."
    exit 1
}

is_uuid() { echo "$1" | grep -Eq '^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$'; }

panel_there() { ioreg -l -w0 2>/dev/null | grep -q '"iDream Touchscreen"'; }

# What counts is the kernel's copy: WindowServer's own is gone when it restarts.
stored() {
    { ioreg -l -w0 -r -c IOHIDDevice; ioreg -l -w0 -r -c IOHIDEventService; } 2>/dev/null | grep displayUUID | grep -q "$1"
}

console_user() { stat -f %Su /dev/console 2>/dev/null; }

# Runs JavaScript from stdin as the logged-in user, who has a window server session.
as_console_user() {
    u="$(console_user)"
    if [ "$(id -u)" = 0 ] && [ -n "$u" ] && [ "$u" != root ]; then
        launchctl asuser "$(id -u "$u")" sudo -u "$u" osascript -l JavaScript
    else
        osascript -l JavaScript
    fi
}

# The main display's UUID, asked for in more than one way: which of them JavaScript can still reach on this macOS
# is not certain.
display_uuid() {
    x="$(as_console_user 2>>"$LOG" <<'JS'
ObjC.import('AppKit');
ObjC.bindFunction('CGMainDisplayID', ['unsigned int', []]);
ObjC.bindFunction('CGDisplayCreateUUIDFromDisplayID', ['id', ['unsigned int']]);
ObjC.bindFunction('CFUUIDCreateString', ['id', ['void *', 'id']]);
ObjC.unwrap($.CFUUIDCreateString($(), $.CGDisplayCreateUUIDFromDisplayID($.CGMainDisplayID())));
JS
)"
    is_uuid "$x" && { echo "$x"; return 0; }
    x="$(as_console_user 2>>"$LOG" <<'JS'
ObjC.import('AppKit');
ObjC.unwrap($.NSScreen.screens.objectAtIndex(0).performSelector('_UUIDString'));
JS
)"
    is_uuid "$x" && { echo "$x"; return 0; }
    return 1
}

# Straight to the kernel objects of iDream's touchscreen, if hidutil's way left nothing there.
write_registry() {
    U="$1" osascript -l JavaScript 2>&1 <<'JS'
ObjC.import('AppKit');
ObjC.bindFunction('IOServiceMatching', ['id', ['char *']]);
ObjC.bindFunction('IOServiceGetMatchingService', ['unsigned int', ['unsigned int', 'id']]);
ObjC.bindFunction('IORegistryEntrySetCFProperty', ['int', ['unsigned int', 'id', 'id']]);
var uuid = $.NSProcessInfo.processInfo.environment.objectForKey('U');
var want = $.NSMutableDictionary.alloc.init;
[['VendorID', 4617], ['ProductID', 18516]].forEach(function (p) {
  want.setObjectForKey($.NSNumber.numberWithInt(p[1]), $(p[0]));
});
['IOHIDEventService', 'IOHIDDevice'].map(function (cls) {
  var m = $.IOServiceMatching(cls);
  m.setObjectForKey(want, $('IOPropertyMatch'));
  var e = $.IOServiceGetMatchingService(0, m);
  if (e == 0) return cls + ': not found';
  return cls + ': write returned ' + $.IORegistryEntrySetCFProperty(e, $('displayUUID'), uuid);
}).join(', ');
JS
}

tag() {
    hidutil property --matching "$MATCH" --set "{\"displayUUID\":\"$1\"}" >>"$LOG" 2>&1
    if stored "$1"; then say "Tag stored (hidutil)."; return 0; fi
    say "hidutil left no tag. Writing it directly: $(write_registry "$1")"
    if stored "$1"; then say "Tag stored (direct)."; return 0; fi
    return 1
}

untag() {
    hidutil property --matching "$MATCH" --set '{"displayUUID":""}' >>"$LOG" 2>&1
    write_registry "" >>"$LOG" 2>&1
}

flag_on() {
    mkdir -p "$(dirname "$FLAGS")"
    /usr/libexec/PlistBuddy -c 'Add :SupportExternalTouchscreen dict' "$FLAGS" >/dev/null 2>&1
    /usr/libexec/PlistBuddy -c 'Add :SupportExternalTouchscreen:Enabled bool true' "$FLAGS" >/dev/null 2>&1 ||
        /usr/libexec/PlistBuddy -c 'Set :SupportExternalTouchscreen:Enabled true' "$FLAGS" >/dev/null 2>&1
    chmod 644 "$FLAGS" 2>/dev/null
    [ "$(/usr/libexec/PlistBuddy -c 'Print :SupportExternalTouchscreen:Enabled' "$FLAGS" 2>/dev/null)" = true ]
}

# The earlier helpers: idream-touch needs a permission only Apple gives, so macOS stops it every time it starts, and
# idream-touchmode set something that this touchscreen doesn't have.
drop_old_helper() {
    launchctl bootout system/com.idream.touchmode 2>/dev/null
    rm -f /Library/LaunchDaemons/com.idream.touchmode.plist "$DIR/idream-touchmode"
    u="$(console_user)"
    [ -n "$u" ] && [ "$u" != root ] || return 0
    h="$(dscl . -read "/Users/$u" NFSHomeDirectory 2>/dev/null | sed 's/^NFSHomeDirectory: //')"
    [ -n "$h" ] && [ -f "$h/Library/LaunchAgents/com.idream.touch.plist" ] || return 0
    launchctl bootout "gui/$(id -u "$u")/com.idream.touch" 2>/dev/null
    rm -f "$h/Library/LaunchAgents/com.idream.touch.plist" "$h/Library/Application Support/Henge/idream-touch"
    say "Removed the old touch helper that macOS kept stopping."
}

set_up() {
    need_root
    : >"$LOG" 2>/dev/null
    chmod 666 "$LOG" 2>/dev/null
    say "iDream native touch, setup. macOS $(sw_vers -productVersion). $(csrutil status 2>/dev/null)"
    if ! panel_there; then
        say "RESULT: NO TOUCHSCREEN. In iDream: Settings > macOS Touchscreen > Give the Mac a Touchscreen, on. Then restart the Mac and run this again."
        exit 1
    fi
    uuid="$(display_uuid)"
    if ! is_uuid "$uuid"; then
        say "RESULT: NO DISPLAY ID. Nothing was changed. Send a picture of this window."
        tail -n 6 "$LOG"
        exit 1
    fi
    say "Display: $uuid"
    if ! tag "$uuid"; then
        say "RESULT: NOT STORED. macOS did not keep the tag. Nothing was set up. Send a picture of this window."
        hidutil list --matching "$MATCH" 2>&1 | tail -n 6
        hidutil property --matching "$MATCH" --get displayUUID 2>&1 | tail -n 4
        exit 1
    fi
    flag_on || say "Could not turn on macOS's switch for external touchscreens; going on without it."
    drop_old_helper
    mkdir -p "$DIR"
    [ "$0" -ef "$SELF" ] || cp "$0" "$SELF" || { say "RESULT: could not copy the files to $DIR."; exit 1; }
    echo "$uuid" >"$UUID_FILE"
    chown root:wheel "$DIR" "$SELF" "$UUID_FILE"
    chmod 755 "$DIR" "$SELF"
    rm -f "$PENDING"
    cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.idream.nativetouch</string>
<key>ProgramArguments</key><array><string>/bin/sh</string><string>$SELF</string><string>boot</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
EOF
    chown root:wheel "$PLIST"
    chmod 644 "$PLIST"
    echo "To take it out later: sudo sh \"$SELF\" undo"
    echo "If the login screen ever misbehaves: turn Give the Mac a Touchscreen off in iDream's Settings and start the Mac again."
    say "RESULT: STORED. Restart the virtual Mac now (Apple menu > Restart)."
}

window_server() { pgrep -x WindowServer | head -n 1; }

at_boot() {
    need_root
    : >"$LOG" 2>/dev/null
    chmod 666 "$LOG" 2>/dev/null
    say "iDream native touch, start of the Mac."
    # How many starts in a row have tagged the touchscreen without anyone getting past the login screen since.
    tries="$(cat "$PENDING" 2>/dev/null)"
    case "$tries" in "" | *[!0-9]*) tries=0 ;; esac
    if [ "$tries" -ge 2 ]; then
        say "RESULT: OFF. The last starts did not get past the login screen. Run the setup command again to retry."
        exit 0
    fi
    uuid="$(cat "$UUID_FILE" 2>/dev/null)"
    is_uuid "$uuid" || { say "RESULT: no display ID saved. Run the setup command again."; exit 0; }
    n=0
    until panel_there && [ -n "$(window_server)" ]; do
        n=$((n + 1))
        [ $n -gt 90 ] && { say "RESULT: iDream's touchscreen did not come up. Is Give the Mac a Touchscreen on?"; exit 0; }
        sleep 2
    done
    sleep 3
    echo $((tries + 1)) >"$PENDING"
    sync
    if ! tag "$uuid"; then
        rm -f "$PENDING"
        say "RESULT: NOT STORED at start-up."
        exit 0
    fi
    case "$(console_user)" in
    root | _windowserver | loginwindow | "")
        say "Restarting the login screen so that macOS looks at the touchscreen again."
        killall -HUP WindowServer
        ;;
    *)
        say "Someone is logged in already: log out and back in once, and macOS looks at the touchscreen again."
        ;;
    esac
    # Someone logged in is the proof that the login screen works. Until then: a window server that keeps restarting
    # doesn't like the tag, so take it off, and stay off.
    last="" changes=0 n=0
    while :; do
        case "$(console_user)" in root | _windowserver | loginwindow | "") ;; *) break ;; esac
        now="$(window_server)"
        if [ -n "$now" ] && [ "$now" != "$last" ]; then changes=$((changes + 1)); last="$now"; fi
        if [ $changes -gt 4 ] && [ $n -lt 300 ]; then
            echo 9 >"$PENDING"
            untag
            killall -HUP WindowServer
            say "RESULT: OFF. The window server kept restarting, so the tag was taken off."
            exit 0
        fi
        n=$((n + 1))
        if [ $n -lt 300 ]; then sleep 1; else sleep 10; fi
    done
    rm -f "$PENDING"
    sleep 5
    verdict
}

# The last word WindowServer had on the touchscreen since this start of the Mac.
verdict() {
    lines="$(log show --last boot --info --style compact --predicate 'process == "WindowServer" AND eventMessage CONTAINS[c] "digitizer"' 2>/dev/null | grep -i digitizer | grep -v 'eventMessage CONTAINS')"
    [ -n "$lines" ] && echo "$lines" | tail -n 12 | cut -c1-300 >>"$LOG" 2>/dev/null
    word="$(echo "$lines" | grep -E 'digitizer added for display|no usable displayUUID' | tail -n 1)"
    case "$word" in
    *"digitizer added for display"*) say "RESULT: PASS. macOS took iDream's touchscreen for the Mac's screen." ;;
    *"no usable displayUUID"*) say "RESULT: FAIL. macOS still ignores iDream's touchscreen." ;;
    *) say "RESULT: UNKNOWN. macOS said nothing about a touchscreen." ;;
    esac
}

check() {
    echo "--- start-up log ---"
    tail -n 25 "$LOG" 2>/dev/null
    echo "--- now ---"
    LOG=/dev/null
    if panel_there; then echo "iDream's touchscreen: there"; else echo "iDream's touchscreen: NOT there"; fi
    u="$(cat "$UUID_FILE" 2>/dev/null)"
    if [ -n "$u" ] && stored "$u"; then echo "Tag: there ($u)"; else echo "Tag: NOT there"; fi
    verdict
}

undo() {
    need_root
    launchctl bootout system/com.idream.nativetouch 2>/dev/null
    drop_old_helper
    rm -f "$PLIST" "$SELF" "$UUID_FILE" "$PENDING"
    rmdir "$DIR" 2>/dev/null
    /usr/libexec/PlistBuddy -c 'Delete :SupportExternalTouchscreen' "$FLAGS" >/dev/null 2>&1
    say "Native touch is taken out. Restart the virtual Mac to finish."
}

main() {
    case "${1:-}" in
    "") set_up ;;
    boot) at_boot ;;
    check) check ;;
    undo) undo ;;
    *) echo "usage: native-touch.sh [check | undo]"; exit 2 ;;
    esac
}

main "$@"
