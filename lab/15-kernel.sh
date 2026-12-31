say "Does the kernel's own sandbox policy name locationd's folder?"
nm -arch arm64e -u /usr/libexec/locationd 2>/dev/null | grep -v '\$s' | grep -i -E 'csr_|os_variant|MGGet|internal|SecTask' | sort -u | tr '\n' ' '; echo
KC=$(ls /System/Volumes/Preboot/*/boot/*/System/Library/Caches/com.apple.kernelcaches/kernelcache 2>/dev/null | head -1); ls -l "$KC"
sudo cat "$KC" > /tmp/kc.im4p
python3 - <<'PY'
b=open('/tmp/kc.im4p','rb').read(); i=min([x for x in (b.find(b'bvx2'),b.find(b'bvxn'),b.find(b'bvx1')) if x>=0] or [-1]); j=b.rfind(b'bvx$'); print('size',len(b),'lzfse at',i,j)
open('/tmp/kc.lzfse','wb').write(b[i:j+4])
PY
compression_tool -decode -a lzfse -i /tmp/kc.lzfse -o /tmp/kc.bin; ls -l /tmp/kc.bin
strings -a -n 5 /tmp/kc.bin > /tmp/kc.txt
grep -i -E 'locationd' /tmp/kc.txt | sort | uniq -c | cut -c1-160 | head -30
sub "control: paths the policy is known to guard"; grep -i -E 'com\.apple\.TCC|db/ConfigurationProfiles|Library/Messages|db/timed|db/dslocal' /tmp/kc.txt | sort | uniq -c | cut -c1-160 | head -20
grep -i -E 'signal' /tmp/kc.txt | grep -i -E 'sandbox|platform|protect|deny|process-info|cs_restrict|csr' | sort -u | cut -c1-160 | head -20
sub "sandbox profile rules about these preferences"; grep -n -i -E 'signal|db/locationd|SystemPolicy' /System/Library/Sandbox/Profiles/system.sb /System/Library/Sandbox/Profiles/com.apple.locationd.sb 2>/dev/null | head -12
