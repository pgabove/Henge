say "Policy: rules on preference domains and signals, in full"
if [ ! -s /tmp/kc.bin ]; then
KC=$(ls /System/Volumes/Preboot/*/boot/*/System/Library/Caches/com.apple.kernelcaches/kernelcache 2>/dev/null | head -1)
sudo cat "$KC" > /tmp/kc.im4p
python3 - <<'PY'
b=open('/tmp/kc.im4p','rb').read(); i=min([x for x in (b.find(b'bvx2'),b.find(b'bvxn'),b.find(b'bvx1')) if x>=0] or [-1]); j=b.rfind(b'bvx$')
open('/tmp/kc.lzfse','wb').write(b[i:j+4])
PY
compression_tool -decode -a lzfse -i /tmp/kc.lzfse -o /tmp/kc.bin; fi
lim 200 python3 lab/policy2.py
