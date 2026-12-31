say "Q2 what this locationd knows"
B=/usr/libexec/locationd
otool -L $B | awk '{print $1}' | grep -i -E 'locat|geo|gnss|wifi' | head -30
strings -a $B > /tmp/ls.txt; wc -l /tmp/ls.txt
sub "simulated"; grep -i -E 'simulat' /tmp/ls.txt | sort -u | cut -c1-200 | head -120
sub "internal variant"; grep -i -E 'internal_content|InternalInstall|internal_diag|osvariant|os_variant' /tmp/ls.txt | sort -u | head
sub "provider classes"; grep -o -E 'CL[A-Za-z]*(Provider|LocationSource)[A-Za-z]*' /tmp/ls.txt | sort -u | tr '\n' ' ' | fold -w 220 | head -60
echo; sub "other sources"; grep -i -E 'from defaults|ethernet|ip.?geo|geoip|accessor|leech|static.?location|fallback|CompanionLocation|RemoteLocation|fixed.?location|iPhone' /tmp/ls.txt | sort -u | cut -c1-160 | head -90
sub "entitlements"; codesign -d --entitlements - --xml $B 2>/dev/null | plutil -p - 2>/dev/null | cut -c1-140 | head -90
sub "entitlements it asks of others"; grep -E '^com\.apple\.[a-z.]*(locationd|simulat)[A-Za-z._-]*$' /tmp/ls.txt | sort -u | head -60
