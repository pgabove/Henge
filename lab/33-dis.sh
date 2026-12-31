say "cfprefsd's checks, instruction by instruction"
cat > /tmp/cf.c <<'C'
#include <CoreFoundation/CoreFoundation.h>
int main(void){ CFPreferencesCopyAppValue(CFSTR("x"),CFSTR("lab.x")); return 0; }
C
xcrun clang -g -framework CoreFoundation /tmp/cf.c -o /tmp/cft
d() { sudo lldb -b -o 'b main' -o run -o 'settings set target.max-string-summary-length 300' -o "disassemble -n '$1'" /tmp/cft 2>&1 | sed -n '/disassemble -n/,$p' | sed -E 's/^CoreFoundation`//; s/^ *0x[0-9a-f]+ //' | cut -c1-210; }
for f in "_CFPrefsSandboxCheck" "-[CFPDSource validateSandboxForWrite:containerPath:]" "-[CFPDSource validateSandboxPermissionsForMessage:containerPath:accessType:]" "-[CFPDSource validateAccessToken:accessType:]" "-[CFPDSource validateSandboxForWrite:containerPath:].cold.1" "-[CFPDSource validateSandboxForWrite:containerPath:].cold.2"; do echo "@@@@ $f"; d "$f" | head -${DISN:-300}; done
