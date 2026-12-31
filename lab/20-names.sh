say "Apple's names for the process attributes"
xcrun clang -w -arch arm64 lab/sbx.c -o /tmp/sbx && lim 60 /tmp/sbx | head -90
