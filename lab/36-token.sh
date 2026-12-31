say "Does the program that writes have to open the file itself?"
D=com.apple.locationd; L='(subpath "/private/var/db/locationd")'
sudo -H -u _locationd defaults -currentHost write $D LabTest -int 1
cat > /tmp/o.d <<'Z'
#pragma D option quiet
syscall::open*:entry,syscall::guarded_open*:entry /execname == "defaults"/ { self->p = probefunc == "open" || probefunc == "open_nocancel" || probefunc == "open_extended" ? arg0 : arg1; self->f = probefunc == "open" || probefunc == "open_nocancel" ? arg1 : arg2; self->on = 1; }
syscall::open*:return,syscall::guarded_open*:return /self->on/ { printf("%d %s flags=%x ret=%d errno=%d %s\n", pid, probefunc, self->f, (int)arg1, errno, copyinstr(self->p)); self->on = 0; }
Z
tr1() { local name=$1; shift; echo "## $name"; sudo rm -f /tmp/o.txt; sudo dtrace -s /tmp/o.d -o /tmp/o.txt 2>/tmp/o.err & sleep 8; "$@"; echo "   rc=$?"; sleep 1.5; sudo pkill -x dtrace; sleep 1; grep -E 'Preferences|locationd' /tmp/o.txt | grep -v -E 'CFUserText|Logging' | cut -c1-220; head -3 /tmp/o.err; }
tr1 "warm up" sudo -H -u _locationd defaults -currentHost read $D LabTest
tr1 "direct form, not sandboxed" sudo -H -u _locationd defaults -currentHost write $D LabTest -int 2
U=$(id -u _locationd)
tr1 "direct form, not sandboxed, again" sudo -H -u _locationd defaults -currentHost write $D LabTest -int 22
tr1 "control: the user, own ordinary domain" defaults write lab.ctl a -int 1
tr1 "control: root, own ordinary domain" sudo defaults write lab.ctl a -int 1
tr1 "asuser form, not sandboxed" sudo launchctl asuser $U sudo -H -u _locationd defaults -currentHost write $D LabTest -int 3
R="(version 1)(allow default)(deny file-write* $L)"
tr1 "direct form, file writes refused" sudo -H -u _locationd sandbox-exec -p "$R" defaults -currentHost write $D LabTest -int 4
tr1 "asuser form, file writes refused" sudo launchctl asuser $U sudo -H -u _locationd sandbox-exec -p "$R" defaults -currentHost write $D LabTest -int 5
sleep 1; echo "now: $(sudo -H -u _locationd defaults -currentHost read $D LabTest) / asuser: $(sudo launchctl asuser $U sudo -H -u _locationd defaults -currentHost read $D LabTest)"; ps -axo user,pid,command | grep '[c]fprefsd'
sudo -H -u _locationd defaults -currentHost delete $D LabTest
