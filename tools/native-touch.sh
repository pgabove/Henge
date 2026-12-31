#!/bin/sh
# Native touch inside macOS on an iDream virtual Mac, with macOS's own tools and its protections left on.
#
#   sudo sh native-touch.sh          try it, and set it up if macOS takes it
#   sh native-touch.sh check         what macOS did with the touchscreen, and how it stands
#   sudo sh native-touch.sh undo     take everything out again
#   sudo sh native-touch.sh install  put it in place without trying it first (for idream-setup.sh)
#
# macOS 27 lets a USB touchscreen touch only a display that its HID service names in a "displayUUID" string.
# WindowServer looks once, when the service appears, and logs "digitizer service has no usable displayUUID
# property" otherwise. iDream's touchscreen (1209:4854) can't bring that string along over USB. So this has macOS set
# the touchscreen up afresh, as if its cable came out and went back in, and writes the main display's UUID on the new
# HID device the moment it exists, before WindowServer looks. iDream pulls the cable when it can (/.idream/touch-unplug
# and touch-plug); under an older iDream, Apple's IOUSBHost framework takes the USB device from its drivers and gives
# it back, which it allows root to do. Nobody is logged out, and nothing restarts. It also turns on macOS's own switch
# for touchscreens that Apple didn't build in (the backboardd feature flag SupportExternalTouchscreen, off by default).
#
# The display of a virtual Mac can get another UUID whenever the Mac or its window server starts, and the tag goes
# with the touchscreen's device. So a LaunchDaemon (com.idream.nativetouch) does this again after every login. If the
# window server goes down soon after, it points the tag at no display, and after the second time it stays off.
# Turning iDream's Settings > macOS Touchscreen > Give the Mac a Touchscreen off also stops all of it.
#
# No entitlement, no virtual device, nothing that needs System Integrity Protection off.
# Log: /Users/Shared/idream-native-touch.log

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

DIR="/Library/Application Support/iDream"
SELF="$DIR/native-touch.sh"
CRASHES="$DIR/native-touch.crashes"
PLIST="/Library/LaunchDaemons/com.idream.nativetouch.plist"
FLAGS="/Library/Preferences/FeatureFlags/Domain/backboardd.plist"
LOG="${IDREAM_TOUCH_LOG:-/Users/Shared/idream-native-touch.log}"
IDREAM="http://10.0.2.4/.idream"
NO_DISPLAY="00000000-0000-4000-8000-000000000000" # well formed (macOS insists on that), and nobody's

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

panel_there() { [ -n "$(panel_tree)" ]; }

# From the touchscreen's HID device down, as the kernel has it.
panel_tree() {
    ioreg -l -w0 -r -c IOHIDDevice 2>/dev/null | awk '
        function done_with() { if (ours) printf "%s", kept; kept = ""; ours = 0 }
        /^\+-o / { done_with() }
        /iDream Touchscreen/ { ours = 1 }
        { if (length($0) > 400) $0 = substr($0, 1, 400); kept = kept $0 "\n" }
        END { done_with() }'
}

stored() { panel_tree | grep '"displayUUID"' | grep -qi "$1"; }

# The registry ID of its event service, the thing that WindowServer sees.
service_id() { panel_tree | sed -n 's/.*<class [A-Za-z]*HIDEventService, id \(0x[0-9a-f]*\),.*/\1/p' | head -n 1; }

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

# The work on the kernel's objects, in JavaScript. What it does goes by MODE:
#   tag      write the display's UUID (U) on the touchscreen's HID device that is there now
#   watch    say "ready", wait for the touchscreen's next HID device, and write U on it at once
#   capture  take the USB device from its drivers, give it back, and then as watch
# Every step says what came of it. The last line starts with "done" or "failed".
kernel_js() {
    U="$1" MODE="$2" osascript -l JavaScript 2>&1 <<'JS'
ObjC.import('AppKit');

var t0 = Date.now(), keep = [], captured = 0;
function say(s) { console.log('  [' + Math.round(Date.now() - t0) + ' ms] ' + s); }
function hex(n) { return '0x' + ((Number(n) >>> 0).toString(16)); }
function nil(o) { return !o || (typeof o.isNil === 'function' && o.isNil()); }
function text(o) { return nil(o) ? '' : String(ObjC.unwrap(o)); }
function env(k) { return text($.NSProcessInfo.processInfo.environment.objectForKey(k)); }
function nap(ms) { $.usleep(ms * 1000); }
// One step. Whatever goes wrong is said, and the script goes on with `other`.
function step(name, f, other) {
  try { return f(); } catch (e) { say(name + ': ' + e); return other; }
}

[
  ['IOServiceMatching', 'id', ['char *']],
  ['IOServiceGetMatchingService', 'unsigned int', ['unsigned int', 'id']],
  ['IORegistryEntrySetCFProperty', 'int', ['unsigned int', 'id', 'id']],
  ['IORegistryEntryGetRegistryEntryID', 'int', ['unsigned int', 'long']],
  ['IOServiceGetBusyState', 'int', ['unsigned int', 'long']],
  ['IOObjectRelease', 'int', ['unsigned int']],
  ['IONotificationPortCreate', 'long', ['unsigned int']],
  ['IOServiceAddMatchingNotification', 'int', ['long', 'char *', 'id', 'long', 'long', 'long']],
  ['IOIteratorNext', 'unsigned int', ['unsigned int']],
  ['CFRetain', 'void', ['id']],
  ['usleep', 'int', ['unsigned int']],
  ['labs', 'long', ['void *']],
  ['dlopen', 'void *', ['char *', 'int']],
  ['objc_getClass', 'long', ['char *']],
  ['sel_registerName', 'SEL', ['char *']]
].forEach(function (b) {
  step('bind ' + b[0], function () { ObjC.bindFunction(b[0], [b[1], b[2]]); });
});
// objc_msgSend, bound anew for each signature.
function msg(ret, args) { ObjC.bindFunction('objc_msgSend', [ret, args]); return $.objc_msgSend; }
function sel(name) { return $.sel_registerName(name); }

// Zeroed bytes for a C function to write its answer into, and the first `count` of them, highest first, as hex.
function box() {
  var d = $.NSMutableData.dataWithLength(64);
  keep.push(d);
  return { data: d, at: Number($.labs(d.mutableBytes)) };
}
function boxHex(b, count) {
  var abc = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var s = text(b.data.base64EncodedStringWithOptions(0)), bits = 0, n = 0, out = [];
  for (var i = 0; i < s.length && out.length < count; i++) {
    bits = (bits << 6) | abc.indexOf(s.charAt(i));
    n += 6;
    if (n >= 8) { n -= 8; out.push((bits >> n) & 255); bits &= (1 << n) - 1; }
  }
  return out.reverse().map(function (v) { return ('0' + v.toString(16)).slice(-2); }).join('');
}

// A new dictionary each time: the call it goes to releases it. One retain more, since nothing says how JavaScript
// counts it, and some lost bytes beat a crash.
function matching(cls) {
  var ids = cls === 'IOUSBHostDevice' ? ['idVendor', 'idProduct'] : ['VendorID', 'ProductID'];
  var want = $.NSMutableDictionary.alloc.init;
  want.setObjectForKey($.NSNumber.numberWithInt(4617), $(ids[0]));
  want.setObjectForKey($.NSNumber.numberWithInt(18516), $(ids[1]));
  var m = $.IOServiceMatching(cls);
  m.setObjectForKey(want, $('IOPropertyMatch'));
  try { $.CFRetain(m); } catch (e) {}
  return m;
}
function lookup(cls) { return Number($.IOServiceGetMatchingService(0, matching(cls))); }
function release(e) { if (e) step('release', function () { $.IOObjectRelease(e); }); }
function entryID(e) {
  if (!e) return '';
  return step('entry ID', function () {
    var b = box();
    return Number($.IORegistryEntryGetRegistryEntryID(e, b.at)) === 0 ? boxHex(b, 8).replace(/^0+/, '') : '';
  }, '');
}
function busy(e) {
  return step('busy state', function () {
    var b = box();
    return Number($.IOServiceGetBusyState(e, b.at)) === 0 ? parseInt(boxHex(b, 4), 16) : -1;
  }, -1);
}
function write(e, uuid) { return Number($.IORegistryEntrySetCFProperty(e, $('displayUUID'), $(uuid))); }

// HID devices from the instant they are published, before macOS matches a driver to them. 0: watch() has to look
// for itself.
function publishes() {
  return step('iterator', function () {
    var port = Number($.IONotificationPortCreate(0)), b = box();
    if (!port) { say('iterator: no notification port'); return 0; }
    var kr = Number($.IOServiceAddMatchingNotification(port, 'IOServiceFirstPublish', matching('IOHIDDevice'), 0, 0, b.at));
    var it = kr === 0 ? parseInt(boxHex(b, 4), 16) : 0;
    say('iterator: ' + hex(kr) + (it ? ', ready' : ', none'));
    return it;
  }, 0);
}
// What is there already. Emptying it also arms the iterator.
function drain(it) {
  for (var n = 0, e; it && n < 64 && (e = Number($.IOIteratorNext(it))); n++) release(e);
}
// Waits for a HID device other than `old` (null: any), a millisecond between looks, and tags it.
function tagNext(it, old, uuid, ms) {
  for (var round = 1, until = Date.now() + ms; Date.now() < until; round++) {
    var e = it ? Number($.IOIteratorNext(it)) : 0;
    if (!e && (!it || round % 50 === 0)) {
      e = lookup('IOHIDDevice');
      if (e && old !== null && entryID(e) === old) { release(e); e = 0; }
    }
    if (e) {
      var kr = write(e, uuid);
      say('new HID device ' + entryID(e) + ', tag: ' + hex(kr));
      release(e);
      return kr === 0 ? 'done' : 'failed: the new HID device refused the tag';
    }
    nap(1);
  }
  return 'failed: no new HID device';
}

function loadClass() {
  var ways = [
    ['dlopen', function () { $.dlopen('/System/Library/Frameworks/IOUSBHost.framework/IOUSBHost', 1); }],
    ['NSBundle', function () { $.NSBundle.bundleWithPath('/System/Library/Frameworks/IOUSBHost.framework').load; }]
  ];
  for (var i = 0; i < ways.length; i++) {
    step(ways[i][0], ways[i][1]);
    var c = step('objc_getClass', function () { return Number($.objc_getClass('IOUSBHostDevice')); }, 0);
    if (c) { say('IOUSBHost: loaded by ' + ways[i][0]); return c; }
  }
  return 0;
}
// Option 1 = IOUSBHostObjectInitOptionsDeviceCapture. Object, queue and block go as integers, so that queue and
// block really are 0: as a plain call, JavaScript makes a missing block into one that crashes.
function take(cls, usb) {
  var err = Ref(), obj = Number(msg('long', ['long', 'SEL'])(cls, sel('alloc')));
  if (!obj) return 'alloc returned 0';
  var init = msg('long', ['long', 'SEL', 'unsigned int', 'long', 'long', 'id *', 'long']);
  captured = Number(init(obj, sel('initWithIOService:options:queue:error:interestHandler:'), usb, 1, 0, err, 0)) || 0;
  if (captured) return '';
  return step('error', function () {
    return nil(err[0]) ? 'refused, no reason given' : hex(err[0].code) + ' ' + text(err[0].localizedDescription);
  }, 'refused');
}
// Always, whatever happened before: without it the touchscreen stays without a driver.
function giveBack() {
  var o = captured;
  captured = 0;
  if (!o) return;
  ['destroy', 'release'].forEach(function (how) {
    step(how, function () { msg('void', ['long', 'SEL'])(o, sel(how)); });
  });
}

function capture(uuid) {
  var usb = lookup('IOUSBHostDevice'), hid = lookup('IOHIDDevice'), old = entryID(hid), i;
  release(hid);
  if (!usb) return 'failed: the USB device is not there';
  var cls = loadClass();
  if (!cls) return 'failed: no IOUSBHost framework';
  // Not while its drivers are still starting. That is known to bring macOS down.
  for (var quiet = 0, state = busy(usb), i = 0; quiet < 20 && i < 90; i++) {
    if (state < 0) { nap(4000); break; }
    quiet = busy(usb) === 0 ? quiet + 1 : 0;
    nap(100);
  }
  if (state >= 0 && quiet < 20) return 'failed: the USB device does not get quiet. Nothing was changed';
  var it = publishes();
  drain(it);
  for (var why = 'not tried', last = '', end = Date.now() + 3000; why && Date.now() < end;) {
    why = step('take', function () { return take(cls, usb); }, 'exception');
    if (why && why !== last) say('taking the USB device: ' + why);
    last = why;
    if (why === 'exception') break;
    if (why) nap(200);
  }
  if (why) return 'failed: macOS does not give the USB device out (' + why + ')';
  // Its drivers end a little later. Give it back only when they are gone.
  for (var gone = false, until = Date.now() + 4000; !gone && Date.now() < until;) {
    hid = lookup('IOHIDDevice');
    gone = !hid || (old !== '' && entryID(hid) !== old);
    release(hid);
    if (!gone) nap(20);
  }
  say('taken; the old HID device is ' + (gone ? 'gone' : 'STILL THERE'));
  for (i = 0; i < 20 && busy(usb) > 0; i++) nap(50);
  drain(it);
  // In a thread of its own, so that this one can watch while the device is reset.
  var o = captured;
  step('giving it back', function () {
    msg('void', ['long', 'SEL', 'SEL', 'long'])(o, sel('performSelectorInBackground:withObject:'), sel('destroy'), 0);
    return true;
  }, false) || giveBack();
  return tagNext(it, gone ? null : old, uuid, 10000);
}

function main() {
  var uuid = env('U'), mode = env('MODE');
  try {
    if (mode === 'capture') return capture(uuid);
    if (mode === 'watch') {
      var there = lookup('IOHIDDevice'), it = publishes();
      drain(it);
      say('ready');
      return tagNext(it, there ? entryID(there) : null, uuid, 15000);
    }
    var hid = lookup('IOHIDDevice');
    if (!hid) return 'failed: no HID device';
    return write(hid, uuid) === 0 ? 'done' : 'failed: refused';
  } catch (e) {
    return 'failed: ' + e;
  } finally {
    giveBack();
  }
}
main();
JS
}

wait_until() { # seconds, command: 0 once the command says yes
    left="$1"
    shift
    until "$@"; do
        left=$((left - 1))
        [ "$left" -gt 0 ] || return 1
        sleep 1
    done
}
panel_gone() { ! panel_there; }

# macOS sets the touchscreen up afresh, and the new one gets the tag. What happened goes to OUT.
OUT=""
afresh() {
    work="$(mktemp /tmp/idream-touch.XXXXXX)" || return 1
    if [ "$(curl -s -m 10 -X POST "$IDREAM/touch-unplug" 2>/dev/null)" = unplugged ]; then
        echo "iDream took the touchscreen out." >>"$LOG"
        wait_until 15 panel_gone || echo "macOS still shows it." >>"$LOG"
        kernel_js "$1" watch >"$work" 2>&1 &
        job=$!
        wait_until 15 grep -q ready "$work"
        curl -s -m 10 -X POST "$IDREAM/touch-plug${IDREAM_TOUCH_PLAIN:+-plain}" >>"$LOG" 2>&1
    else
        kernel_js "$1" capture >"$work" 2>&1 &
        job=$!
    fi
    ended() { tail -n 1 "$work" | grep -Eq '^(done|failed)' || ! kill -0 "$job" 2>/dev/null; }
    if ! wait_until 60 ended; then
        pkill -P "$job" # osascript, which runs under that shell
        kill "$job" 2>/dev/null
        echo "failed: it took too long" >>"$work"
    fi
    wait "$job" 2>/dev/null
    cat "$work" >>"$LOG"
    OUT="$(tail -n 1 "$work")"
    rm -f "$work"
    case "$OUT" in done*) return 0 ;; esac
    return 1
}

new_service() { now="$(service_id)"; [ -n "$now" ] && [ "$now" != "$before" ]; }

# Ties the touchscreen to the display with this UUID. 0: done, and WORD says what macOS made of it. 1: macOS doesn't
# let it be set up afresh (OUT says why). 2: the touchscreen didn't come back.
SINCE=""
WORD=""
tie() {
    try=1
    while :; do
        before="$(service_id)"
        SINCE="$(date '+%Y-%m-%d %H:%M:%S')"
        afresh "$1" || { say "Setting the touchscreen up afresh: $OUT"; new_service || [ "$now" = "$before" ] || return 2; return 1; }
        wait_until 20 new_service || { say "Event service before: ${before:-none}, now: ${now:-none}"; return 2; }
        say "Event service before: ${before:-none}, now: $now"
        stored "$1" || say "The tag is not there."
        sleep 4
        verdict
        [ "$WORD" = FAIL ] && [ $try -lt 3 ] || return 0
        say "macOS looked before the tag was there. Once more."
        try=$((try + 1))
    done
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

install_daemon() {
    mkdir -p "$DIR"
    [ "$0" -ef "$SELF" ] || cp "$0" "$SELF" || return 1
    chown root:wheel "$DIR" "$SELF"
    chmod 755 "$DIR" "$SELF"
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
}

set_up() {
    need_root
    launchctl bootout system/com.idream.nativetouch 2>/dev/null
    rm -f "$PLIST" "$CRASHES" "$DIR/display-uuid" "$DIR/native-touch.pending" # the last two are from an older version
    true >"$LOG" 2>/dev/null # not ":", which ends sh when the folder isn't there
    chmod 666 "$LOG" 2>/dev/null
    say "iDream native touch, setup. macOS $(sw_vers -productVersion). $(csrutil status 2>/dev/null)"
    if ! panel_there; then
        finish "NO TOUCHSCREEN. In iDream: Settings > macOS Touchscreen > Give the Mac a Touchscreen, on. Then restart the Mac and run this again."
        exit 1
    fi
    drop_old_helper
    old="$(/usr/libexec/PlistBuddy -c 'Print :SupportExternalTouchscreen:Enabled' "$FLAGS" 2>/dev/null)"
    flag_on || say "Could not turn on macOS's switch for external touchscreens; going on without it."
    uuid="$(display_uuid)"
    if ! is_uuid "$uuid"; then
        finish "NO DISPLAY ID. macOS did not say which screen it has."
        exit 1
    fi
    say "Display: $uuid"
    echo "Giving macOS the touchscreen again. This takes up to two minutes."
    tie "$uuid"
    case $? in
    1) finish "NOT TAGGED. $OUT. Nothing stays set up."; exit 1 ;;
    2) finish "TOUCHSCREEN GONE. It did not come back after macOS let go of it. Restart the Mac to get it back. Nothing stays set up."; exit 1 ;;
    esac
    if [ "$WORD" = FAIL ]; then
        finish "FAIL. macOS looked again and still ignores iDream's touchscreen. Nothing stays set up."
        exit 1
    fi
    install_daemon || { finish "could not copy the files to $DIR."; exit 1; }
    echo "To take it out later: sudo sh \"$SELF\" undo"
    if [ "$WORD" = PASS ]; then
        finish "PASS. macOS took iDream's touchscreen for the Mac's screen."
    elif [ "$old" = true ]; then
        finish "UNSURE. macOS looked again and did not complain, but it did not say yes either."
    else
        finish "UNSURE. macOS's switch for external touchscreens was off until now. Restart the Mac once to use it."
    fi
}

# What set_up leaves behind, for a Mac where nobody is there to watch it being tried. Whoever calls starts the daemon.
put_in_place() {
    need_root
    rm -f "$CRASHES"
    drop_old_helper
    flag_on || say "Could not turn on macOS's switch for external touchscreens; going on without it."
    install_daemon
}

# The last line, and the details on the clipboard, to paste to Claude.
finish() {
    say "RESULT: $1"
    details="/tmp/idream-touch-details.$$"
    {
        echo "iDream native touch details, $(date '+%m-%d %H:%M')"
        cut -c1-330 "$LOG" | tail -n 60
        echo "-- device"
        panel_tree | grep -E '^ *[| ]*\+-o |"displayUUID"|"DisplayIntegrated"' | cut -c1-200
        echo "-- screens"
        screens
    } >"$details" 2>&1
    u="$(console_user)"
    if [ -n "$u" ] && [ "$u" != root ] && launchctl asuser "$(id -u "$u")" sudo -u "$u" pbcopy <"$details" 2>/dev/null; then
        echo "The details are on the clipboard."
    fi
    rm -f "$details"
}

screens() {
    as_console_user 2>/dev/null <<'JS' | cut -c1-300
ObjC.import('AppKit');
var out = [], s = $.NSScreen.screens;
for (var i = 0; i < s.count; i++) {
  var e = s.objectAtIndex(i), line = 'screen ' + i + ': ' + e.frame.size.width + 'x' + e.frame.size.height;
  try { line += ' ' + ObjC.unwrap(e.performSelector('_UUIDString')); } catch (x) { line += ' (no UUID)'; }
  try { line += ' touch ' + e.valueForKey('touchCapabilities').js; } catch (x) { line += ' touch ?'; }
  out.push(line);
}
out.join('\n');
JS
}

window_server() { pgrep -x WindowServer | head -n 1; }

logged_in() {
    case "$(console_user)" in root | _windowserver | _mbsetupuser | loginwindow | "") return 1 ;; esac
    pgrep -x Dock >/dev/null
}

# How it stands, for idream-setup.sh, which has it from the log and tells iDream. It may be waiting for news from there,
# for minutes: that ends here, and a second time in case it was just about to.
result() {
    say "RESULT: $1"
    for _ in 1 2; do
        pkill -U 0 -f "${IDREAM#http://}/location.wait=" 2>/dev/null
        sleep 3
    done
}

# For as long as the Mac runs: after each login, and for each new window server, tie the touchscreen to the display.
at_boot() {
    need_root
    true >"$LOG" 2>/dev/null # not ":", which ends sh when the folder isn't there
    chmod 666 "$LOG" 2>/dev/null
    say "iDream native touch, start of the Mac."
    seen="" tied=0 misses=0
    while :; do
        # All is well for as long as this window server lives. Looking costs next to nothing.
        if [ -n "$seen" ] && [ $tied = 0 ]; then
            while kill -0 "$seen" 2>/dev/null; do sleep 10; done
            seen="" # logged out: the login window's own may know the display by another UUID, so fingers go back to iDream
            result "waiting for someone to log in"
        fi
        crashes="$(cat "$CRASHES" 2>/dev/null)"
        case "$crashes" in "" | *[!0-9]*) crashes=0 ;; esac
        if [ "$crashes" -ge 2 ]; then
            result "OFF. The window server went down soon after, twice. Run the setup command again to retry."
            exit 0
        fi
        server="$(window_server)"
        if [ $tied -gt 0 ]; then
            if [ -z "$server" ]; then
                : # between two of them, or the Mac is shutting down
            elif [ "$server" != "$seen" ]; then # down within the first minutes: this may be why
                kernel_js "$NO_DISPLAY" tag >>"$LOG" 2>&1
                echo $((crashes + 1)) >"$CRASHES"
                say "The window server restarted soon after. The tag names no display until the next login."
                tied=0
            else
                tied=$((tied - 1))
                [ $tied = 0 ] && rm -f "$CRASHES"
            fi
        elif [ -n "$server" ] && [ "$server" != "$seen" ] && logged_in; then
            sleep 3
            uuid=""
            panel_there && uuid="$(display_uuid)"
            if is_uuid "$uuid"; then
                say "Display: $uuid"
                seen="$server" misses=0
                if tie "$uuid"; then
                    tied=30
                    result "$WORD"
                else
                    result "macOS did not take it this time."
                fi
            else
                misses=$((misses + 1))
                if [ $misses -ge 12 ]; then
                    result "no touchscreen, or no display ID. Trying again at the next login."
                    seen="$server" misses=0
                fi
            fi
        fi
        sleep 5
    done
}

# WORD: what WindowServer made of the touchscreen since tie().
verdict() {
    lines="$(log show --start "$SINCE" --info --style compact --predicate 'process == "WindowServer" AND (eventMessage CONTAINS[c] "digitizer" OR eventMessage CONTAINS "displayUUID" OR eventMessage CONTAINS "DirectTouch")' 2>/dev/null | grep -E '^[0-9]{4}-' | grep -v 'eventMessage CONTAINS')"
    [ -n "$lines" ] && echo "$lines" | head -n 30 | cut -c1-330 >>"$LOG" 2>/dev/null
    touch="$(screens | grep -c 'touch [1-9]')"
    case "$(echo "$lines" | grep -E 'digitizer added for display|(no usable|malformed) displayUUID' | tail -n 1)" in
    *"digitizer added for display"*) WORD=PASS ;;
    *displayUUID*) WORD=FAIL ;;
    *) WORD=UNSURE ;;
    esac
    [ "$touch" -gt 0 ] && WORD=PASS
    :
}

check() {
    echo "--- log ---"
    tail -n 30 "$LOG" 2>/dev/null | cut -c1-200
    echo "--- now ---"
    if panel_there; then echo "iDream's touchscreen: there"; else echo "iDream's touchscreen: NOT there"; fi
    panel_tree | grep '"displayUUID"' || echo "Tag: NOT there"
    screens
}

undo() {
    need_root
    launchctl bootout system/com.idream.nativetouch 2>/dev/null
    drop_old_helper
    rm -f "$PLIST" "$SELF" "$CRASHES" "$DIR/display-uuid" "$DIR/native-touch.pending"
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
    install) put_in_place ;;
    *) echo "usage: native-touch.sh [check | undo]"; exit 2 ;;
    esac
}

main "$@"
