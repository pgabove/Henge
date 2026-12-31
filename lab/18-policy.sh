say "Does the kernel's own sandbox policy name locationd's folder?"
nm -arch arm64e -u /usr/libexec/locationd 2>/dev/null | grep -v '\$s' | grep -i -E 'csr_|os_variant|MGGet|internal|SecTask' | sort -u | tr '\n' ' '; echo
KC=$(ls /System/Volumes/Preboot/*/boot/*/System/Library/Caches/com.apple.kernelcaches/kernelcache 2>/dev/null | head -1); ls -l "$KC"
sudo cat "$KC" > /tmp/kc.im4p
python3 - <<'PY'
b=open('/tmp/kc.im4p','rb').read(); i=min([x for x in (b.find(b'bvx2'),b.find(b'bvxn'),b.find(b'bvx1')) if x>=0] or [-1]); j=b.rfind(b'bvx$'); print('size',len(b),'lzfse at',i,j)
open('/tmp/kc.lzfse','wb').write(b[i:j+4])
PY
compression_tool -decode -a lzfse -i /tmp/kc.lzfse -o /tmp/kc.bin; ls -l /tmp/kc.bin
lim 400 python3 lab/policy.py
