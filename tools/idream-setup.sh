#!/bin/sh
# Sets macOS up for iDream on a virtual Mac, so that nobody has to type anything into Terminal.
#
#   curl -fsS http://10.0.2.4/.idream/setup | sudo sh                do it now (a new Mac does it by itself)
#   sh "/Library/Application Support/iDream/idream-setup.sh" check   how it stands
#   sudo sh "/Library/Application Support/iDream/idream-setup.sh" undo
#
# A LaunchDaemon (com.idream.setup, host/share.c has it) fetches this from the app at every start of the Mac and runs
# it as "boot". That does what is still to do and then waits for news from the app, with one request at a time that
# the app leaves open for up to five minutes:
#
#   timezone   the iPad's, whenever that is another one than last time; a zone picked on the Mac itself stays
#   updates    macOS doesn't look for updates of itself: inside iDream they don't end well
#   agent      tools/henge-agent.m for everyone who logs in: the clipboard and the shared folder
#   touch      tools/native-touch.sh, which ties the touchscreen to the display after each login
#   location   where the iPad is
#
# What came of each goes to the app (/.idream/setup-status) and to the log, /Users/Shared/idream-setup.log.
# Setup Assistant undoes some of it, so all of it counts only from the first login on.

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

DIR="/Library/Application Support/iDream"
SELF="$DIR/idream-setup.sh"
STATE="$DIR/setup" # what was done last, and what was there before (*.before, for undo)
PLIST="/Library/LaunchDaemons/com.idream.setup.plist"
AGENT="$DIR/henge-agent"
AGENT_PLIST="/Library/LaunchAgents/com.henge.agent.plist"
TOUCH="$DIR/native-touch.sh"
TOUCH_PLIST="/Library/LaunchDaemons/com.idream.nativetouch.plist"
TOUCH_LOG="/Users/Shared/idream-native-touch.log"
FLAGS="/Library/Preferences/FeatureFlags/Domain/backboardd.plist"
ZONES="/var/db/timezone/zoneinfo"
AUTO_ZONE="/Library/Preferences/com.apple.timezone.auto"
UPDATE="/Library/Preferences/com.apple.SoftwareUpdate"
STORE="/Library/Preferences/com.apple.commerce"
LOG="/Users/Shared/idream-setup.log"
IDREAM="http://10.0.2.4/.idream"
QUIET=""

say() {
    [ -n "$QUIET" ] || echo "$*"
    echo "[$(date '+%m-%d %H:%M:%S')] $*" >>"$LOG" 2>/dev/null
}

need_root() {
    [ "$(id -u)" = 0 ] && return 0
    echo "Put sudo in front of this command, and type your Mac password when it asks."
    exit 1
}

new_log() {
    rm -f "$LOG"
    true >"$LOG" # not ":", which ends sh when the folder isn't there yet
    chmod 644 "$LOG"
}

# ---- iDream ----

# The keepalive is for a Mac that was paused and goes on in another run of the app, which knows nothing of the request.
ask() { curl -fs --connect-timeout 5 --keepalive-time 20 -m "${2:-20}" "$IDREAM/$1"; }

fetch() { # what, to where: whole or not at all
    curl -fs --connect-timeout 5 -m 60 -o "$2" "$IDREAM/$1" && [ -s "$2" ] && return 0
    rm -f "$2"
    return 1
}

SEQ="" ZONE="" UPDATES="" LOCATION="" AGENT_SUM="" TOUCH_SUM="" SETUP_SUM=""

read_settings() { # 1: no answer, and the last ones stay
    text="$(ask settings)" || return 1
    SEQ="" ZONE="" UPDATES="" LOCATION="" AGENT_SUM="" TOUCH_SUM="" SETUP_SUM=""
    while IFS='=' read -r key value; do
        case "$key" in
        seq) SEQ="$value" ;;
        timezone) ZONE="$value" ;;
        updates) UPDATES="$value" ;;
        location) LOCATION="$value" ;;
        agent) AGENT_SUM="$value" ;;
        native-touch) TOUCH_SUM="$value" ;;
        setup) SETUP_SUM="$value" ;;
        esac
    done <<EOF
$text
EOF
}

# Waits up to $1 seconds for news. NEWS: "settings", "location" (LAT, LON, ACC), or nothing. 1: iDream is away.
follow() {
    NEWS=""
    text="$(ask "location?wait=$1&settings=${SEQ:-0}${AT:+&from=$AT}" $(($1 + 20)))" || return 1
    case "$text" in
    *'"settings"'*) NEWS=settings ;;
    *'"latitude"'*)
        LAT="$(number latitude)" LON="$(number longitude)" ACC="$(number horizontalAccuracy)"
        [ -n "$LAT" ] && [ -n "$LON" ] && NEWS=location
        ;;
    esac
    return 0
}
number() { echo "$text" | sed -n 's/.*"'"$1"'":\(-\{0,1\}[0-9][0-9.]*\).*/\1/p'; }

# As the app has them in its settings.
sum_of() {
    [ -f "$1" ] || return 0
    cksum <"$1" | awk '{ print $1 "-" $2 }'
}

# What came of a step: ok, wait, restart or bad, and in words.
ALL="timezone updates agent touch location"
HOW_touch="" SAID_location=""
note() {
    was=""
    eval "HOW_$1=\$2 was=\${SAID_$1:-}"
    [ "$was" = "$3" ] && return 0
    eval "SAID_$1=\$3"
    say "$1: $3"
}

SUMMARY=""
sum_up() {
    bad="" restart="" wait=""
    for step in $ALL; do
        how=""
        eval "how=\${HOW_$step:-}"
        case "$how" in
        bad) bad="$bad $step" ;;
        restart) restart=1 ;;
        "" | wait) wait=1 ;;
        esac
    done
    if [ -n "$bad" ]; then SUMMARY="problem with$bad"
    elif [ -n "$restart" ]; then SUMMARY="restart the Mac once"
    elif [ -z "$USED" ]; then SUMMARY="waiting for someone to log in"
    elif [ -n "$wait" ]; then SUMMARY="working"
    else SUMMARY="done"
    fi
}

TOLD=""
tell() { # only when it is another report than the last
    sum_up
    report="setup: $SUMMARY
macos: $VERSION"
    for step in $ALL; do
        said=""
        eval "said=\${SAID_$step:-}"
        report="$report
$step: $said"
    done
    [ "$report" = "$TOLD" ] && return 0
    echo "$report" | curl -fs --connect-timeout 5 -m 20 -X PUT --data-binary @- "$IDREAM/setup-status" && TOLD="$report"
}

# ---- the Mac ----

console_user() { stat -f %Su /dev/console 2>/dev/null; }

# Someone who uses this Mac, with their desktop there: Setup Assistant is over then, its last pages too.
logged_in() {
    who="$(console_user)"
    case "$who" in root | _* | loginwindow | "") return 1 ;; esac
    pgrep -x Dock >/dev/null
}

# launchctl refuses for a moment after it stopped the same job.
start_job() { # domain, file
    for _ in 1 2 3 4 5; do
        launchctl bootstrap "$1" "$2" 2>/dev/null && return 0
        sleep 1
    done
    return 1
}

# Settings as they were before the first change, a "name value" line each ("-": it wasn't set), to go back to.
keep_before() { # file, command that prints a setting, names
    [ -f "$STATE/$1.before" ] && return 0
    file="$STATE/$1.before" read_one="$2"
    shift 2
    for name in "$@"; do
        old="$($read_one "$name" 2>/dev/null)" || old="-"
        echo "$name ${old:--}"
    done >"$file.new" && mv "$file.new" "$file"
}

# ---- the time zone ----

zone_now() { link="$(readlink /etc/localtime)" && echo "${link##*/zoneinfo/}"; }

# macOS has two switches for a zone that goes by where the Mac is: the one that System Settings shows, and the one that
# timed goes by, which otherwise sets its own idea of the zone at the next start of the Mac.
AUTO_KEYS="Active TMAutomaticTimeZoneEnabled"
auto_key() { if [ "$1" = Active ]; then defaults read "$AUTO_ZONE" "$1"; else timed_settings read com.apple.timed "$1"; fi; }
timed_settings() { sudo -H -u _timed defaults "$@"; }

auto_zone_off() {
    defaults write "$AUTO_ZONE" Active -bool false
    [ "$(auto_key TMAutomaticTimeZoneEnabled 2>/dev/null)" = 1 ] || return 0
    timed_settings write com.apple.timed TMAutomaticTimeZoneEnabled -bool false
    killall timed 2>/dev/null # it reads that when it starts, and launchd starts it again
}

auto_zone_back() {
    [ -f "$STATE/timezone.before" ] || return 0
    while read -r key old; do
        case "$old $key" in
        "1 Active") defaults write "$AUTO_ZONE" Active -bool true ;;
        "- Active") defaults delete "$AUTO_ZONE" Active ;;
        "1 TM"*) timed_settings write com.apple.timed "$key" -bool true; killall timed ;;
        esac
    done <"$STATE/timezone.before" >/dev/null 2>&1
    rm -f "$STATE/timezone.before"
}

# systemsetup knows only some zones, and is back before it has set one. So look, and do it by hand otherwise.
set_zone() {
    case "$1" in "" | /* | *[!A-Za-z0-9_/+-]*) return 1 ;; esac
    [ -f "$ZONES/$1" ] || return 1
    auto_zone_off
    if systemsetup -settimezone "$1" >/dev/null 2>&1; then
        for _ in 1 2 3 4 5 6; do [ "$(zone_now)" = "$1" ] && break; sleep 1; done
    fi
    [ "$(zone_now)" = "$1" ] || ln -sfn "$ZONES/$1" /etc/localtime
    notifyutil -p com.apple.system.timezone >/dev/null 2>&1 # for the apps that are open
    [ "$(zone_now)" = "$1" ]
}

# NEW_MAC: nobody has used the Mac before this start. What Setup Assistant set then is nobody's choice (without
# Wi-Fi it takes the Mac to be in California), and it may still come in a little after the login.
step_timezone() {
    had="$(cat "$STATE/timezone" 2>/dev/null)" now="$(zone_now)"
    if [ -z "$ZONE" ]; then
        note timezone ok "$now"
        return
    fi
    # shellcheck disable=SC2086
    keep_before timezone auto_key $AUTO_KEYS
    if [ "$ZONE" != "$had" ]; then
        if [ -z "$USED$had" ]; then
            [ "$now" = "$ZONE" ] || set_zone "$ZONE"
        elif set_zone "$ZONE"; then
            echo "$ZONE" >"$STATE/timezone"
            had="$ZONE"
        fi
    elif [ -n "$NEW_MAC" ] && [ "$now" != "$ZONE" ]; then
        set_zone "$ZONE"
    fi
    now="$(zone_now)"
    if [ "$now" = "$ZONE" ]; then note timezone ok "$now"
    elif [ "$ZONE" = "$had" ]; then note timezone ok "$now, picked on the Mac"
    else note timezone bad "$now, because macOS did not take $ZONE"
    fi
}

# ---- macOS's updates ----

# macOS 27 throws the first of these away within seconds and goes on looking for updates, but the others stay, so it
# doesn't download or install any.
UPDATE_KEYS="AutomaticCheckEnabled AutomaticDownload AutomaticallyInstallMacOSUpdates ConfigDataInstall CriticalUpdateInstall SplatEnabled"

update_key() { if [ "$1" = AutoUpdate ]; then defaults read "$STORE" "$1"; else defaults read "$UPDATE" "$1"; fi; }

updates_off() { # 1 as long as one of them is on
    all="$(defaults read "$UPDATE" 2>/dev/null)"
    for key in $UPDATE_KEYS; do
        case "$key $all" in
        *"$key = 0;"*) ;;
        "AutomaticCheckEnabled "*"$key = 1;"*) return 1 ;;
        "AutomaticCheckEnabled "*) ;;
        *) return 1 ;;
        esac
    done
    [ "$(defaults read "$STORE" AutoUpdate 2>/dev/null)" = 0 ]
}

step_updates() {
    if [ "$UPDATES" = keep ]; then
        updates_back
        note updates ok "as macOS has them"
        return
    fi
    # shellcheck disable=SC2086
    keep_before updates update_key $UPDATE_KEYS AutoUpdate
    if ! updates_off; then
        for key in $UPDATE_KEYS; do defaults write "$UPDATE" "$key" -bool false; done
        defaults write "$STORE" AutoUpdate -bool false
    fi
    if updates_off; then note updates ok "off"; else note updates bad "could not turn them off"; fi
}

updates_back() {
    [ -f "$STATE/updates.before" ] || return 0
    while read -r key old; do
        domain="$UPDATE"
        [ "$key" = AutoUpdate ] && domain="$STORE"
        case "$old" in
        -) defaults delete "$domain" "$key" ;;
        0) defaults write "$domain" "$key" -bool false ;;
        *) defaults write "$domain" "$key" -bool true ;;
        esac
    done <"$STATE/updates.before" >/dev/null 2>&1
    rm -f "$STATE/updates.before"
}

# ---- the clipboard and the shared folder ----

agent_files() { # 1: iDream didn't hand it over whole
    if ! fetch agent "$AGENT.new.gz" || ! gunzip -f "$AGENT.new.gz"; then
        rm -f "$AGENT.new.gz" "$AGENT.new"
        return 1
    fi
    chown root:wheel "$AGENT.new"
    chmod 755 "$AGENT.new"
    mv -f "$AGENT.new" "$AGENT"
    mkdir -p "${AGENT_PLIST%/*}"
    cat >"$AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.henge.agent</string>
<key>ProgramArguments</key><array><string>$AGENT</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>ProcessType</key><string>Background</string>
</dict></plist>
EOF
    chown root:wheel "$AGENT_PLIST"
    chmod 644 "$AGENT_PLIST"
}

# The agents that people set up for themselves with an earlier iDream. launchd takes only one with this name.
drop_own_agents() {
    for own in /Users/*/Library/LaunchAgents/com.henge.agent.plist; do
        [ -f "$own" ] || continue
        home="${own%/Library/LaunchAgents/*}"
        launchctl bootout "gui/$(stat -f %u "$home")/com.henge.agent" 2>/dev/null
        rm -f "$own" "$home/Library/Application Support/Henge/henge-agent"
        rmdir "$home/Library/Application Support/Henge" 2>/dev/null
        say "Removed the sharing helper of an earlier iDream from $home."
    done
}

# Everyone gets it at their login. Whoever is logged in now gets it here.
run_agent() { # uid, not empty when there is a new one
    job="gui/$1/com.henge.agent"
    case "$(launchctl print "$job" 2>/dev/null)" in
    *"$AGENT"*) [ -z "$2" ] || launchctl kickstart -k "$job" >/dev/null 2>&1 ;;
    "") start_job "gui/$1" "$AGENT_PLIST" ;;
    *) launchctl bootout "$job" 2>/dev/null; start_job "gui/$1" "$AGENT_PLIST" ;;
    esac
    for _ in 1 2 3 4 5 6 7 8; do
        pgrep -u "$1" -x henge-agent >/dev/null && return 0
        sleep 1
    done
    return 1
}

step_agent() {
    new=""
    if [ -n "$AGENT_SUM" ] && { [ "$AGENT_SUM" != "$(cat "$STATE/agent" 2>/dev/null)" ] || [ ! -x "$AGENT" ] || [ ! -f "$AGENT_PLIST" ]; }; then
        if agent_files; then
            echo "$AGENT_SUM" >"$STATE/agent"
            new=1
        fi
    fi
    if [ ! -x "$AGENT" ]; then
        note agent bad "iDream did not hand it over"
        return
    fi
    drop_own_agents
    if ! logged_in; then note agent ok "ready for the next login"
    elif run_agent "$(id -u "$who")" "$new"; then note agent ok "running"
    else note agent bad "macOS does not start it"
    fi
}

# ---- touch ----

flag_is_on() { [ "$(/usr/libexec/PlistBuddy -c 'Print :SupportExternalTouchscreen:Enabled' "$FLAGS" 2>/dev/null)" = true ]; }

# This start of the Mac and this run of the window server, which reads that flag only when it starts.
this_window_server() {
    server="$(pgrep -x WindowServer | head -n 1)"
    [ -n "$server" ] && echo "$(sysctl -n kern.bootsessionuuid) $server"
}

step_touch() {
    had="$(cat "$STATE/touch" 2>/dev/null)"
    if [ -n "$had" ] && [ ! -f "$TOUCH" ]; then
        note touch ok "taken out on the Mac"
        return
    fi
    if [ -n "$TOUCH_SUM" ] && { [ "$TOUCH_SUM" != "$had" ] || ! flag_is_on; }; then
        if [ "$(sum_of "$TOUCH")" != "$TOUCH_SUM" ] || [ ! -f "$TOUCH_PLIST" ] || ! flag_is_on; then
            on=""
            flag_is_on && on=1
            launchctl bootout system/com.idream.nativetouch 2>/dev/null &&
                curl -s -m 10 -X POST "$IDREAM/touch-plug" >/dev/null 2>&1 # it may just have had the touchscreen out
            if ! fetch native-touch "$DIR/native-touch.new" || ! sh "$DIR/native-touch.new" install >/dev/null 2>&1; then
                rm -f "$DIR/native-touch.new"
                note touch bad "could not put it in place"
                return
            fi
            rm -f "$DIR/native-touch.new" "$STATE/restart"
            [ -n "$on" ] || this_window_server >"$STATE/restart"
            start_job system "$TOUCH_PLIST"
        fi
        echo "$TOUCH_SUM" >"$STATE/touch"
    fi
    [ -n "$TOUCH_SUM$had" ] || note touch bad "iDream did not hand it over"
    look_at_touch
}

look_at_touch() { # the last word in native-touch.sh's log, which it starts anew at every start of the Mac
    [ -f "$STATE/touch" ] && [ -f "$TOUCH" ] || return 0
    if [ -z "$USED" ]; then
        note touch wait "waiting for someone to log in"
        return
    fi
    word="$(sed -n 's/^.*RESULT: //p' "$TOUCH_LOG" 2>/dev/null | tail -n 1 | cut -c1-100)"
    if [ "$word" != PASS ] && [ -s "$STATE/restart" ] && [ "$(cat "$STATE/restart")" = "$(this_window_server)" ]; then
        note touch restart "restart once"
        return
    fi
    case "$word" in
    PASS* | UNSURE*) note touch ok "$word" ;;
    "waiting for"*) note touch wait "$word" ;; # someone was, and logged out
    "") if [ $settled = 0 ]; then note touch bad "no answer"; else note touch wait "working"; fi ;;
    *) note touch bad "$word" ;;
    esac
}

# ---- where the iPad is ----

# macOS has a simulated position of its own (for testers): locationd reads it from its settings when it starts, and
# hands it to every app as the Mac's place. set_location and what it uses are all there is to that recipe.
LOCATION_KEYS="LocationServicesEnabled AllowSimulatedLocations SimulatedLocationLatitude SimulatedLocationLongitude SimulatedLocationAccuracy SimulatedLocationType"

# They are locationd's own, not root's, and the folder they are in is one that macOS guards. Only its preferences
# service writes there, and it takes them from the session of locationd's user. In the system's session it wants the
# one who writes to have the file open, which macOS refuses to all without Full Disk Access: the way for a Terminal
# that has it, should a macOS not take them in that session.
change_location() {
    launchctl asuser "$(id -u _locationd)" sudo -H -u _locationd defaults -currentHost "$@" 2>/dev/null ||
        sudo -H -u _locationd defaults -currentHost "$@"
}
location_settings() { sudo -H -u _locationd defaults -currentHost read com.apple.locationd "$@"; } # as locationd sees them
location_key() { location_settings "$1"; }

# The system's preferences service, which locationd asks, notices what that session's has written, or else starts anew.
location_seen() {
    for turn in 1 2 3 4 5 6 7 8; do
        [ "$(location_settings 2>/dev/null)" != "$(change_location read com.apple.locationd 2>/dev/null)" ] || return 0
        [ $turn != 4 ] || killall -u root cfprefsd 2>/dev/null
        sleep 1
    done
    return 1
}

restart_locationd() { # it starts again by itself, at the latest when an app asks where the Mac is
    old="$(pgrep -x locationd)"
    [ -n "$old" ] || return 0
    killall locationd 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sleep 1
        [ "$(pgrep -x locationd)" = "$old" ] || return 0
    done
    return 1
}

set_location() { # latitude, longitude, metres of accuracy
    # shellcheck disable=SC2086
    keep_before location location_key $LOCATION_KEYS
    change_location write com.apple.locationd LocationServicesEnabled -bool true &&
        change_location write com.apple.locationd AllowSimulatedLocations -bool true &&
        change_location write com.apple.locationd SimulatedLocationLatitude -float "$1" &&
        change_location write com.apple.locationd SimulatedLocationLongitude -float "$2" &&
        change_location write com.apple.locationd SimulatedLocationAccuracy -float "$3" &&
        change_location write com.apple.locationd SimulatedLocationType -int 1 &&
        location_seen || return 1
    restart_locationd || return 2
}

# locationd's own word that it goes by that position, in the last minutes.
location_in_use() {
    log show --last 3m --info --style compact --predicate 'process == "locationd" AND eventMessage CONTAINS "simulated location from defaults"' 2>/dev/null |
        grep -v 'eventMessage CONTAINS' | grep -q 'simulated location from defaults'
}

# Those settings lie where macOS's privacy protection wants Full Disk Access from whoever writes there itself. Where
# it wants that of this script too, the list of such grants, which is guarded the same way, can't be read either.
full_disk_access() { head -c 1 "/Library/Application Support/com.apple.TCC/TCC.db" >/dev/null 2>&1; }

location_back() {
    [ -f "$STATE/location.before" ] || return 0
    while read -r key old; do
        case "$old $key" in
        "- "*) change_location delete com.apple.locationd "$key" ;;
        "0 LocationServicesEnabled" | "0 AllowSimulatedLocations") change_location write com.apple.locationd "$key" -bool false ;;
        *" LocationServicesEnabled" | *" AllowSimulatedLocations") change_location write com.apple.locationd "$key" -bool true ;;
        *" SimulatedLocationType") change_location write com.apple.locationd "$key" -int "$old" ;;
        *) change_location write com.apple.locationd "$key" -float "$old" ;;
        esac
    done <"$STATE/location.before" >/dev/null 2>&1
    rm -f "$STATE/location.before" "$STATE/location"
    location_seen
    restart_locationd
}

AT=""     # where macOS has been told that it is, "LAT,LON": iDream says when the iPad is 500 m away from there
AT_TIME=0 # and when

step_location() {
    AT="$(cat "$STATE/location" 2>/dev/null)"
    if [ "$LOCATION" = off ]; then
        location_back
        AT=""
        note location ok "off on the iPad"
        return
    fi
    if [ -n "$AT" ]; then
        all="$(location_settings 2>/dev/null)"
        case "$all" in
        *"LocationServicesEnabled = 0;"*) note location ok "off in System Settings"; return ;;
        *"AllowSimulatedLocations = 1;"*)
            [ "$SAID_location" = "restart once" ] || note location ok "set"
            return
            ;;
        esac
        AT="" # an update of macOS may have thrown it away
    fi
    note location ok "waiting for the iPad"
}

take_location() { # LAT, LON and ACC, from follow
    # Switched off since: that is someone's choice. The first time it isn't, a new Mac just hasn't got it on.
    if [ -s "$STATE/location" ] && [ "$(location_key LocationServicesEnabled 2>/dev/null)" = 0 ]; then
        AT="$LAT,$LON"
        note location ok "off in System Settings"
        return
    fi
    gap=$((AT_TIME + 120 - $(date +%s))) # on the move: not again and again
    if [ $gap -gt 0 ] && [ $gap -le 120 ]; then
        sleep $gap
        return
    fi
    AT="$LAT,$LON" AT_TIME="$(date +%s)"
    set_location "$LAT" "$LON" "${ACC:-50}"
    case $? in
    0)
        (umask 077 && echo "$AT" >"$STATE/location")
        sleep 5
        if location_in_use; then note location ok "in use"; else note location ok "set"; fi
        ;;
    2) # it is there for locationd's next start, which is the Mac's
        (umask 077 && echo "$AT" >"$STATE/location")
        note location restart "restart once"
        ;;
    *) if full_disk_access; then note location bad "macOS did not take it"; else note location bad "needs Full Disk Access"; fi ;;
    esac
}

# ---- all of it ----

steps() {
    mkdir -p "$STATE"
    step_timezone
    step_updates
    step_agent
    step_touch
    step_location
}

# A newer app than the one that this script came from: the Mac went on where it was, and only the app is another.
renew() {
    [ -n "$SETUP_SUM" ] && [ "$SETUP_SUM" != "$(sum_of "$SELF")" ] && [ "$SETUP_SUM" != "${IDREAM_SETUP_TRIED:-}" ] || return 0
    fetch setup "$SELF.new" || return 0
    chown root:wheel "$SELF.new"
    mv -f "$SELF.new" "$SELF"
    say "iDream has another version of this script. Going on with that one."
    IDREAM_SETUP_TRIED="$SETUP_SUM" exec /bin/sh "$SELF" boot
}

USED="" NEW_MAC=""
settled=1 # 0: some minutes have gone by since the login, and touch should have said something
VERSION="$(sw_vers -productVersion 2>/dev/null)"

# For as long as the Mac runs.
at_boot() {
    need_root
    QUIET=1
    [ -n "${IDREAM_SETUP_TRIED:-}" ] || new_log
    say "iDream setup, start of the Mac. macOS $VERSION."
    [ -f "$STATE/used" ] || NEW_MAC=1
    due=1 looks=0
    while :; do
        if [ -z "$USED" ] && logged_in; then
            say "Someone is logged in."
            USED=1 due=1 settled=$(($(date +%s) + 300))
        fi
        if [ -n "$due" ]; then
            if ! read_settings; then
                sleep 10
                continue
            fi
            due=""
            renew
            steps
            [ -z "$USED" ] || true >"$STATE/used"
            TOLD="" # this may be another run of the app, which hasn't heard any of it
        elif [ -n "$USED" ]; then
            look_at_touch
            if [ $settled != 0 ]; then # touch takes its time, and Setup Assistant isn't always done yet
                step_timezone
                if [ "$(date +%s)" -gt $settled ] || { [ "$HOW_touch" != wait ] && [ -z "$NEW_MAC" ]; }; then
                    [ -z "$NEW_MAC" ] || auto_zone_off
                    settled=0 NEW_MAC=""
                fi
            fi
        fi
        tell
        if [ -z "$USED" ]; then
            sleep 5
            looks=$((looks + 1))
            [ $((looks % 12)) = 0 ] || continue
            known="$SEQ"
            read_settings && [ "$SEQ" = "$known" ] || due=1
        else
            if [ $settled = 0 ]; then follow 300; else follow 10; fi || due=1
            case "$NEWS" in
            settings) due=1 ;;
            location) take_location ;;
            esac
            sleep 2 # whatever iDream answers, never in a hurry
        fi
    done
}

# From Terminal, with someone looking on.
set_up() {
    need_root
    launchctl bootout system/com.idream.setup 2>/dev/null
    new_log
    say "iDream setup. macOS $VERSION."
    mkdir -p "$STATE"
    chown root:wheel "$DIR" "$STATE"
    if ! read_settings || ! fetch setup "$SELF.new" || ! fetch setup-daemon "$PLIST.new"; then
        rm -f "$SELF.new" "$PLIST.new"
        say "RESULT: NO ANSWER from iDream. Update iDream on the iPad, restart the Mac, and try this again."
        exit 1
    fi
    mv -f "$SELF.new" "$SELF"
    mv -f "$PLIST.new" "$PLIST"
    chown root:wheel "$SELF" "$PLIST"
    chmod 644 "$PLIST"
    [ -f "$TOUCH" ] || rm -f "$STATE/touch" # taken out earlier; this command means all of it
    rm -f "$STATE/timezone"
    logged_in && USED=1 && true >"$STATE/used"
    steps
    if [ "$LOCATION" != off ] && follow 5 && [ "$NEWS" = location ]; then take_location; fi
    if [ "$HOW_touch" = wait ] && [ -n "$USED" ]; then
        echo "Tying the touchscreen to the screen. This takes up to two minutes."
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do
            sleep 5
            look_at_touch
            [ "$HOW_touch" = wait ] || break
        done
    fi
    [ "$SAID_location" != "needs Full Disk Access" ] ||
        say "For location: turn on Terminal in System Settings > Privacy & Security > Full Disk Access, quit Terminal, and run this once more."
    tell
    start_job system "$PLIST" || say "macOS did not start the part that keeps this up to date. It starts with the Mac."
    case "$SUMMARY" in
    done | "waiting for"*) say "RESULT: DONE." ;;
    restart*) say "RESULT: DONE. Restart the Mac once for touch." ;;
    working) say "RESULT: DONE, but touch is not ready yet. Look again in a minute: sh \"$SELF\" check" ;;
    *) say "RESULT: PARTLY DONE, $SUMMARY. The lines above say more." ;;
    esac
}

check() {
    echo "--- log ---"
    tail -n 30 "$LOG" 2>/dev/null | cut -c1-200
    echo "--- now ---"
    echo "timezone: $(zone_now), automatic: $(auto_key Active 2>/dev/null || echo "not set")"
    if updates_off; then echo "updates: off"; else echo "updates: on"; fi
    if pgrep -x henge-agent >/dev/null; then echo "agent: running"; else echo "agent: not running"; fi
    if flag_is_on; then echo "touch: macOS's switch is on"; else echo "touch: macOS's switch is off"; fi
    echo "touch: $(sed -n 's/^.*RESULT: //p' "$TOUCH_LOG" 2>/dev/null | tail -n 1)"
    if launchctl print system/com.idream.setup >/dev/null 2>&1; then echo "setup: runs"; else echo "setup: does not run"; fi
}

undo() {
    need_root
    launchctl bootout system/com.idream.setup 2>/dev/null
    rm -f "$PLIST"
    location_back
    updates_back
    auto_zone_back
    for home in /Users/*; do
        launchctl bootout "gui/$(stat -f %u "$home")/com.henge.agent" 2>/dev/null
        umount "$home/iDream" 2>/dev/null
    done
    rm -f "$AGENT_PLIST" "$AGENT"
    [ -f "$TOUCH" ] && sh "$TOUCH" undo >/dev/null 2>&1
    rm -rf "$STATE"
    rm -f "$SELF" "$LOG"
    rmdir "$DIR" 2>/dev/null
    echo "iDream's setup is taken out, and macOS's own settings are back. Restart the virtual Mac to finish."
}

main() {
    case "${1:-}" in
    "") set_up ;;
    boot) at_boot ;;
    check) check ;;
    undo) undo ;;
    *) echo "usage: idream-setup.sh [check | undo]"; exit 2 ;;
    esac
}

main "$@"
