say "Q2b the code that reads the preferences (calls and names only)"
B=/usr/libexec/locationd
sub "preference names"; strings -a $B | grep -E '^(SimulatedLocation|AllowSimulated|Simulation|Spoof|Static|Fixed|Overrid|Force|Fake|Mock|Default(Lat|Lon)|EnableHarvestingForLocationSim)' | sort -u | tr '\n' ' '; echo
sub "imports that could gate it"; nm -arch arm64e -u $B 2>/dev/null | grep -i -E 'csr_|os_variant|MGGet|MobileGestalt|internal|sandbox|SecTask' | sort -u | head -40
thin=/tmp/locd.arm64e; lipo $B -thin arm64e -output $thin 2>&1
( lim 400 otool -tV $thin > /tmp/dis.txt ) 2>/dev/null; wc -l /tmp/dis.txt
python3 - <<'PY'
import re
L=open('/tmp/dis.txt',errors='replace').read().split('\n')
# function starts: labels, pacibsp
starts=[i for i,l in enumerate(L) if 'pacibsp' in l or (l.endswith(':') and not l.startswith('0'))]
import bisect
def fn(i):
    k=bisect.bisect_right(starts,i)-1
    s=starts[k]; e=starts[k+1] if k+1<len(starts) else len(L)
    return s,e
def show(tag,pat,limit=3,maxlines=90):
    hits=[i for i,l in enumerate(L) if re.search(pat,l)]
    print('=== %s: %d reference(s)'%(tag,len(hits)))
    seen=set(); n=0
    for h in hits:
        s,e=fn(h)
        if s in seen: continue
        seen.add(s); n+=1
        if n>limit: break
        lab=next((L[j] for j in range(s,max(0,s-4),-1) if L[j].endswith(':')),'?')
        print('--- function near',L[s].split('\t')[0],lab[:120],'lines',e-s)
        c=0
        for l in L[s:e]:
            m=re.search(r'\bbl\w*\t(?!x\d)(.*)|;\s*(literal pool for:.*|Objc.*|0x.*)',l)
            if m:
                t=(m.group(1) or m.group(2)).strip()
                if t.startswith('0x') and 'literal' not in t and 'symbol' not in t: 
                    t='call '+t[:60]
                print('   ',t[:170]); c+=1
                if c>=maxlines: print('    ...'); break
show('Using simulated location from defaults','Using simulated location from defaults')
show('SimulatedLocationLatitude','SimulatedLocationLatitude',4)
show('AllowSimulatedLocations','literal pool for: "AllowSimulatedLocations"',4,60)
show('No location provider found','Defaulting to SimulatedLocationProvider',2,60)
PY
strings -a $B | grep -E 'com.apple.locationd/(Prefs|.*)' | sort -u | head
