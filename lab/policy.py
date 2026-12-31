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


print('\n===== names behind the numbers')
o,t,nb,N,cnt,op=found[0]; OPS=names[:N]
def raw(a,n=140): return b[nb+8*cnt+8*a:nb+8*cnt+8*a+n]
def show(s): return ''.join(chr(c) if 32<=c<127 else '.' for c in s)
print('test 51 before the end:',show(raw(0x927,160)))
print('end 8062: change 9 with text',lit(0xc9),'|',show(raw(0xc9,60)))
mods=collections.defaultdict(collections.Counter)
for x in range(cnt):
    n=node(x)
    if n[0]==1 and n[2:4]==b'\0\x80': a,v=struct.unpack_from('<HH',n,4); mods[a][lit(v) or hex(v)]+=1
for a,c in mods.items(): print('change',a,len(c),'texts:',', '.join(sorted(c))[:1500])
def chain(x,k=16):
    for _ in range(k):
        n=node(x)
        if n[0]: print('      ',x,n.hex(),'END',lit(struct.unpack_from('<H',n,6)[0]) or ''); return
        f,a,m,u=n[1],*struct.unpack_from('<HHH',n,2); print('      ',x,'test',f,lit(a) or hex(a),'yes->',m,node(m).hex() if node(m)[0] else '','no->',u); x=u
for name in ('file-write-data','file-write-create','file-write-unlink'):
    r=reach(op[OPS.index(name)])
    for y in sorted(r):
        n=r[y]
        if n[0]==0 and n[1]==58 and lit(struct.unpack_from('<H',n,2)[0])=='locationd':
            pre=[(q,node(q)[1],lit(struct.unpack_from('<H',node(q),2)[0]) or hex(struct.unpack_from('<H',node(q),2)[0]),'yes' if struct.unpack_from('<H',node(q),4)[0]==y else 'no') for q in r if node(q)[0]==0 and y in struct.unpack_from('<HH',node(q),4)]
            print(name,'storage-class test at',y,'reached from',pre[:4]); chain(struct.unpack_from('<H',n,4)[0])
# which tests of kind 43 sit on the way from the start to the storage-class test?
c43=collections.Counter()
for name in ('file-write-data','file-read-data','signal'):
    c=collections.Counter(); r=reach(op[OPS.index(name)])
    for y,n in r.items():
        if n[0]==0 and n[1]==43: c[struct.unpack_from('<H',n,2)[0]]+=1
    print(name,'kind-43 arguments',dict(c))
def run(name,cls,ents,attr):
    x=op[OPS.index(name)]; hist=[]
    for _ in range(4000):
        n=node(x)
        if n[0]: return n,hist
        f,a,m,u=n[1],*struct.unpack_from('<HHH',n,2); s=lit(a)
        r=(s==cls) if f==58 else (s in ents) if f==87 else (a in attr) if f==43 else False
        if r: hist.append('%d:%s'%(f,s or hex(a)))
        x=m if r else u
CF={'com.apple.private.security.storage.CoreRoutine','com.apple.private.security.storage.preferences'}
for attr in ((),(7,),(8,),(7,8),(0,),(2,),(5,),(6,),(9,),(10,),(0,2,5,6,7,8,9,10)):
    for who,e in (('nobody',set()),('cfprefsd',CF)):
        for name in ('file-write-data','file-write-create','file-read-data'):
            n,h=run(name,'locationd',e,set(attr)); print('attributes',attr,who,name,'->',n.hex(),lit(struct.unpack_from('<H',n,6)[0]) if n[2:4]==b'\0\x80' else ('refused' if n[1]&1 else 'allowed'),h[-3:])
print('\n===== preference domains the policy names')
for name in ('user-preference-write','user-preference-read'):
    g=reach(op[OPS.index(name)])
    for x in sorted(g):
        n=g[x]
        if n[0]==0 and n[1]==28:
            a=struct.unpack_from('<H',n,2)[0]; print(name,x,hex(a),lit(a) or show(raw(a,64)))
print('\n===== cfprefsd, constrained like any program when SIP is on, writing under /private/var/db/locationd')
def run2(name,cls,ents,attr,sid):
    x=op[OPS.index(name)]; hist=[]
    for _ in range(4000):
        n=node(x)
        if n[0]: return n,hist
        f,a,m,u=n[1],*struct.unpack_from('<HHH',n,2); s=lit(a)
        if f==58: r=s==cls
        elif f==87: r=s in ents
        elif f==43: r=a in attr
        elif f==51: r=bool(sid) and sid in show(raw(a,72)).split('....0')[0] and a==0x927
        else: r=False
        if r: hist.append('%d:%s'%(f,s or hex(a)))
        x=m if r else u
for who,e,sid in (('cfprefsd',CF,'cfprefsd'),('a shell, PlistBuddy, cp',set(),'')):
    for name in ('file-read-data','file-write-data','file-write-create','file-write-unlink','file-write-owner','file-write-mode','file-write-times','file-write-xattr'):
        n,h=run2(name,'locationd',e,{4,7},sid); print('%-24s %-18s %s'%(who,name,'needs '+lit(struct.unpack_from('<H',n,6)[0]) if n[2:4]==b'\0\x80' else ('refused' if n[1]&1 else 'allowed')),h[-2:])
