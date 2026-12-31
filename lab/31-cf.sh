say "What cfprefsd asks about the program that wants to write"
cat > /tmp/cf.c <<'C'
#include <CoreFoundation/CoreFoundation.h>
int main(void){ CFPreferencesCopyAppValue(CFSTR("x"),CFSTR("lab.x")); return 0; }
C
xcrun clang -g -framework CoreFoundation /tmp/cf.c -o /tmp/cft
ls /System/Library/Sandbox/Profiles | grep -i -E 'cfpref' ; codesign -d --entitlements - --xml /usr/bin/defaults 2>/dev/null; echo
strings -a /usr/bin/defaults | grep -i -E 'could not|refus|privile|access|exiting|denied|full disk|error' | head -30
echo "--- names"
sudo lldb -b -o 'b main' -o run -o 'image lookup -r -s "(CFPDSource|CFPrefsDaemon).*([Ss]andbox|valid|ccess|ermission|entitle)" CoreFoundation' -o 'image lookup -r -s "^_*CFPref.*([Ss]andbox|ccess|ermission|rrorsAreFatal|ntitle)" CoreFoundation' /tmp/cft > /tmp/names.txt 2>&1
grep -o -E 'CoreFoundation`.*' /tmp/names.txt | sort -u | cut -c1-200 | head -120
