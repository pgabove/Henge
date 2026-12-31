say "A client that the policy refuses: which refusal does cfprefsd go by?"
cat > /tmp/sc.c <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <mach/mach.h>
#include <bsm/libbsm.h>
int sandbox_check(pid_t, const char *, int, ...); int sandbox_check_by_audit_token(audit_token_t, const char *, int, ...);
extern const int SANDBOX_CHECK_NO_REPORT;
int main(int c, char **v) { audit_token_t t; mach_msg_type_number_t n = TASK_AUDIT_TOKEN_COUNT; task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&t, &n);
 printf("  uid %d euid %d sandboxed=%d\n", getuid(), geteuid(), sandbox_check(getpid(), NULL, 0));
 for (int i = 1; i + 2 < c; i += 3) { int f = atoi(v[i+1]); errno = 0; int r = sandbox_check_by_audit_token(t, v[i], f | SANDBOX_CHECK_NO_REPORT, v[i+2]); printf("  %-22s filter %-3d %-90s -> %d errno %d\n", v[i], f, v[i+2], r, errno); }
 return 0; }
C
xcrun clang -w /tmp/sc.c -lbsm -o /tmp/sc || xcrun clang -w /tmp/sc.c -lbsm -framework Security -o /tmp/sc
BH=$(sudo ls -d $BYHOST/com.apple.locationd.*.plist | grep -v notbacked | head -1); echo "$BH"
CH="file-write-data 1 $BH file-read-data 1 $BH user-preference-write 2 com.apple.locationd user-preference-read 2 com.apple.locationd user-preference-write 2 com.apple.universalaccess user-preference-write 2 com.apple.mail-shared user-preference-write 6 com.apple.universalaccess user-preference-write 6 com.apple.locationd file-write-data 1 /Users/runner/Library/Mail/x file-read-data 1 /Users/runner/Library/Mail"
sub "sandbox_check, no profile"; sudo -H -u _locationd /tmp/sc $CH
L='(subpath "/private/var/db/locationd")'
one() { local name=$1 prof=$2 n=$RANDOM t0; t0=$(now); echo "## $name"
  sudo -H -u _locationd sandbox-exec -p "(version 1)(allow default)$prof" /tmp/sc $CH | grep -E 'locationd' 
  sudo -H -u _locationd sandbox-exec -p "(version 1)(allow default)$prof" defaults -currentHost write com.apple.locationd LabTest -int $n; echo "   write rc=$?"
  echo "   from inside: $(sudo -H -u _locationd sandbox-exec -p "(version 1)(allow default)$prof" defaults -currentHost read com.apple.locationd LabTest 2>&1 | tr '\n' ' ')"
  local r; r=$(sudo -H -u _locationd defaults -currentHost read com.apple.locationd LabTest 2>/dev/null); [ "$r" = $n ] && echo "   RESULT taken" || echo "   RESULT not taken (now '$r', wanted $n)"
  sleep 1; sudo log show --start "$t0" --info --debug --style compact --predicate 'process == "cfprefsd" OR process == "defaults" OR (process == "kernel" AND sender == "Sandbox")' 2>/dev/null | grep -i -E 'locationd|reject|refus|sandbox|access' | cut -c1-420 | tail -5
}
one "nothing refused" ""
one "files: write refused (what SIP does to a program without Full Disk Access)" "(deny file-write* $L)"
one "files: write and read refused" "(deny file-write* $L)(deny file-read* $L)"
one "preference domain: write refused" "(deny user-preference-write (preference-domain \"com.apple.locationd\"))"
one "both writes refused" "(deny file-write* $L)(deny user-preference-write (preference-domain \"com.apple.locationd\"))"
sudo -H -u _locationd defaults -currentHost delete com.apple.locationd LabTest
sub "a domain that the policy names: com.apple.universalaccess, as the user, from a LaunchDaemon, under /bin/dash"
sudo mkdir -p /Library/lab; sudo tee /Library/lab/ua.sh >/dev/null <<'Z'
cd /; sudo -H -u runner defaults write com.apple.universalaccess LabTest -int 1; echo "universalaccess rc=$?"
sudo -H -u runner defaults write com.apple.mail-shared LabTest -int 1; echo "mail-shared rc=$?"
sudo -H -u _locationd /tmp/sc file-write-data 1 /private/var/db/locationd/x user-preference-write 2 com.apple.locationd user-preference-write 2 com.apple.universalaccess user-preference-write 2 com.apple.mail-shared
Z
sed -n '/^lp() {/,/bootout system.\$l 2>.dev.null; }$/p' lab/16-strict.sh > /tmp/lp.sh; . /tmp/lp.sh; lp lab.ua /bin/dash /Library/lab/ua.sh
