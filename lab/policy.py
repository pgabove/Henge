# Reads the kernel's own sandbox policy (the "platform" one that SIP switches on) and answers two questions in words:
# is there any rule on sending signals, and on which operations does the storage class "locationd" matter?
import struct,sys,array,collections
b=open('/tmp/kc.bin','rb').read()
ncmds=struct.unpack_from('<I',b,16)[0]; o=32; segs=[]
for _ in range(ncmds):
    c,s=struct.unpack_from('<II',b,o)
    if c==0x19: segs.append(struct.unpack_from('<QQQQ',b,o+24)+(b[o+8:o+24].rstrip(b'\0').decode(),))
    o+=s
base=min(v for v,vs,fo,fs,n in segs if fs)
def f2v(f): return next((v+f-fo-base for v,vs,fo,fs,n in segs if fo<=f<fo+fs),None)
def v2f(x): return next((fo+x+base-v for v,vs,fo,fs,n in segs if v<=x+base<v+fs),None)
def cstr(f): e=b.find(b'\0',f); return b[f:e]
q=array.array('Q'); q.frombytes(b[:len(b)//8*8])
names=None
i=-1
while names is None:
    i=b.find(b'\0authorization-right-obtain\0',i+1)
    if i<0: break
    t=f2v(i+1)
    for k,v in enumerate(q):
        if v&0x3fffffff==t:
            def at(j):
                f=v2f(q[j]&0x3fffffff); s=cstr(f)[:80] if f else b''
                return s.decode() if s and all(33<=c<127 for c in s) else None
            a=k
            while a>0 and at(a) not in (None,'default') and k-a<20: a-=1
            if at(a)=='default':
                z=k
                while at(z): z+=1
                names=[at(j) for j in range(a,z)]; break
if not names: print('operation names not found'); sys.exit()
# the list may be followed by other strings: cut after the last known operation
last=max(names.index(n) for n in names if n.startswith(('user-preference','volume-','system-','syscall','sysctl')))
print('operations:',len(names),'up to',names[last],last+1,'; signal is number',names.index('signal') if 'signal' in names else None)
def tryat(o):
    cnt=struct.unpack_from('<H',b,o+2)[0]; N=b[o+4]
    if not (last+1<=N<=len(names)+3) or not 200<cnt: return None
    for t in range(o+8,o+0x3000,2):
        op=struct.unpack_from('<%dH'%N,b,t)
        if max(op)>=cnt: continue
        for nb in {(t+2*N+7)&~7,(t+2*N-o+7&~7)+o}:
            if all(b[nb+8*x] in (0,1) for x in range(0,cnt)) and b[nb+8*op[0]]==1: return t,nb,N,cnt,op
found=[]
probe=b.find(b'db/locationd'); places=[]
while probe>=0: places.append(probe); probe=b.find(b'db/locationd',probe+1)
print('places naming db/locationd:',[hex(p) for p in places])
lo=max(0,min(places)-0x600000); hi=min(len(b),max(places)+0x600000)
for o in range(lo&~7,hi,8):
    if b[o]==0 and b[o+1]==0 and last+1<=b[o+4]<=len(names)+3:
        r=tryat(o)
        if r: found.append((o,)+r)
print('policies found:',[(hex(f[0]),'ops %d nodes %d'%(f[3],f[4])) for f in found][:8])
for o,t,nb,N,cnt,op in found[:4]:
    print('== policy at',hex(o),'header',b[o:o+24].hex())
    def node(i): 
        p=nb+8*i; return b[p:p+8]
    def lit(a):
        for basep in (nb,nb+8*cnt,o):
            p=basep+8*a
            if p+2<len(b):
                n=struct.unpack_from('<H',b,p)[0]
                s=b[p+2:p+2+n]
                if 2<n<200 and s.rstrip(b'\0') and all(32<=c<127 for c in s.rstrip(b'\0')): return s.rstrip(b'\0').decode()
        return None
    def reach(i):
        seen={};st=[i]
        while st:
            x=st.pop()
            if x in seen or x>=cnt: continue
            n=node(x); seen[x]=n
            if n[0]==0: st+=struct.unpack_from('<HH',n,4)
        return seen
    d=op[0]; print('default ->',d,node(d).hex())
    for name in ('signal','process-info-setcontrol','boot-arg-set','file-read-data','file-write-data','file-write-create','user-preference-write','user-preference-read','mach-lookup','system-kill','process-exec*','nvram-set'):
        if name in names and names.index(name)<N:
            i=op[names.index(name)]; g=reach(i); print(' %-26s node %d%s, %d nodes reachable'%(name,i,' = the default (no rule at all)' if i==d else '',len(g)))
    if 'signal' in names:
        g=reach(op[names.index('signal')])
        for x,n in sorted(g.items())[:40]:
            if n[0]: print('    ',x,'end, action',n[2:].hex())
            else: 
                f,a,m,u=n[1],*struct.unpack_from('<HHH',n,2); print('    ',x,'test',f,'arg',hex(a),lit(a) or '','yes->',m,'no->',u)
    hits=collections.defaultdict(list)
    for x in range(cnt):
        n=node(x)
        if n[0]==0:
            a=struct.unpack_from('<H',n,2)[0]; s=lit(a)
            if s and 'locationd' in s: hits[s].append((x,n[1],struct.unpack_from('<HH',n,4)))
    for s,h in hits.items(): print('  text',s,'used by',len(h),'tests; kinds',sorted({k for _,k,_ in h}),[y for y in h][:4])
    want={x for h in hits.values() for x,_,_ in h}
    if want:
        for name,i in zip(names[:N],op):
            g=reach(i); w=sorted(set(g)&want)
            if w: print('   operation',name,'consults',w[:8])
        for x in sorted(want)[:6]:
            line=[]; 
            for tag,y in zip(('yes','no'),struct.unpack_from('<HH',node(x),4)):
                n=node(y); line.append('%s-> %d %s'%(tag,y,'end action '+n[2:].hex() if n[0] else 'test %d %s'%(n[1],lit(struct.unpack_from('<H',n,2)[0]) or n[2:4].hex())))
            print('   ',x,*line)

print('\n===== the rules in question, followed test by test')
o,t,nb,N,cnt,op=found[0]
def raw(a,n=140): return b[nb+8*cnt+8*a:nb+8*cnt+8*a+n]
def show(s): return ''.join(chr(c) if 32<=c<127 else '.' for c in s)
OPS=names[:N]; print('names with storage/preference:',[n for n in names if 'storage' in n or 'preference' in n])
def txt(n):
    f,a,m,u=n[1],*struct.unpack_from('<HHH',n,2); return 'test %d %s'%(f,lit(a) or hex(a))
for name in ('signal','boot-arg-set'):
    g=reach(op[OPS.index(name)])
    print('--',name); [print('   ',x,g[x].hex(),'' if g[x][0] else txt(g[x])) for x in sorted(g)]
print('-- the signal rule\'s test 53, raw text:',show(raw(0xebf,(0xecd-0xebf)*8)))
print('kinds of end:',collections.Counter(node(x).hex()[:8] for x in range(cnt) if node(x)[0]==1))
# who is asked about a path under /private/var/db/locationd
NONE=set()
CFPREFSD={'com.apple.private.security.storage.CoreRoutine','com.apple.private.security.storage.preferences'}
LOCATIOND={'com.apple.private.security.storage.locationd','com.apple.private.security.storage.containers','com.apple.private.security.daemon-container','com.apple.security.system-container'}
def run(name,cls,ents,sip43):
    x=op[OPS.index(name)]; tr=[]; k=0
    while k<4000:
        k+=1; n=node(x)
        if n[0]: return n,tr
        f,a,m,u=n[1],*struct.unpack_from('<HHH',n,2); s=lit(a)
        if f==58: r=(s==cls)
        elif f==87: r=s in ents
        elif f==43: r=sip43
        else: r=False
        tr.append((x,f,s or hex(a),r)); x=m if r else u
    return None,tr
for name in ('file-read-data','file-write-data','file-write-create','file-write-unlink','file-write-owner','user-preference-read','user-preference-write'):
    if name not in OPS: continue
    for who,ents in (('no entitlement',NONE),('cfprefsd',CFPREFSD),('locationd',LOCATIOND)):
        for cls in ('locationd','locationd-private',None):
            for s43 in (False,True):
                n,tr=run(name,cls,ents,s43)
                yes=[('%d:%s'%(f,s)) for x,f,s,r in tr if r]
                print('%-22s %-14s class %-17s test43=%d -> %s after %d tests; true: %s; last: %s'%(name,who,cls,s43,n.hex() if n else '?',len(tr),yes[-4:],[('%d:%s'%(f,s))[:60] for x,f,s,r in tr[-4:]]))
print('-- what follows the storage-class test for locationd when nobody holds the entitlement (file-write-data)')
x=op[OPS.index('file-write-data')]
st=[y for y in reach(x) if node(y)[1]==58 and node(y)[0]==0 and lit(struct.unpack_from('<H',node(y),2)[0])=='locationd']
for s0 in st[:2]:
    y=struct.unpack_from('<H',node(s0),4)[0]
    for _ in range(14):
        n=node(y); print('    ',y,n.hex(),'END' if n[0] else txt(n)); 
        if n[0]: break
        y=struct.unpack_from('<H',n,6)[0]
print('-- how a path gets the class')
for i,nm in enumerate(names):
    if 'storage-class' in nm and i<N:
        g=reach(op[i]); print(nm,'nodes',len(g),'ends',collections.Counter(n.hex() for n in g.values() if n[0]).most_common(4))
        ends={x for x,n in g.items() if n[0] and any((lit(v) or '').startswith('locationd') for v in struct.unpack_from('<HHH',n,2))}
        print('ends for locationd',[(e,node(e).hex(),[lit(v) for v in struct.unpack_from('<HHH',node(e),2)]) for e in ends])
        for e in ends:
            for x,n in g.items():
                if n[0]==0 and e in struct.unpack_from('<HH',n,4):
                    a=struct.unpack_from('<H',n,2)[0]; print('   ',x,'->',e,'test',n[1],'arg',hex(a),'text',show(raw(a,96)))
i=b.find(b'db/locationd',places[0]-4); print('around db/locationd:',show(b[i-120:i+140]))
print('text offset units:',hex((i-(nb+8*cnt))//8))
