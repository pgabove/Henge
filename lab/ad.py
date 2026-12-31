#!/usr/bin/env python3
"""Exploration: dump APFS structures of a raw image. usage: ad.py IMG [-t] [-n] [-p part]"""
import sys, struct, uuid
u16=lambda b,o:struct.unpack_from('<H',b,o)[0]
u32=lambda b,o:struct.unpack_from('<I',b,o)[0]
u64=lambda b,o:struct.unpack_from('<Q',b,o)[0]
def cks(b):
    s1=s2=0
    for w in struct.unpack_from('<%dI'%((len(b)-8)//4),b,8):
        s1+=w; s2+=s1
    M=0xffffffff; s1%=M; s2%=M
    c1=M-((s1+s2)%M); c2=M-((s1+c1)%M)
    return (c2<<32)|c1
class Img:
    def __init__(s,p): s.f=open(p,'rb')
    def rd(s,o,n): s.f.seek(o); return s.f.read(n)
def parts(im):
    r=[]
    for ss in (512,4096):
        h=im.rd(4096*(ss//4096),4096)[ss%4096:]
        if h[:8]!=b'EFI PART': continue
        lba,n,es=u64(h,72),u32(h,80),u32(h,84)
        for i in range(n):
            e=im.rd((lba*ss+i*es)//4096*4096,4096)[(lba*ss+i*es)%4096:][:es]
            if e[:16]==b'\0'*16: continue
            r.append((str(uuid.UUID(bytes_le=e[:16])),u64(e,32)*ss,(u64(e,40)+1-u64(e,32))*ss,ss))
        break
    return r
class Cont:
    def __init__(s,im,off):
        s.im=im;s.off=off;b=im.rd(off,4096);s.bs=u32(b,36);s.b0=s.blk(0)
        base,n=u64(b,112),u32(b,104);best=None
        s.valid=[]
        for i in range(n):
            x=s.blk(base+i)
            if u32(x,24)&0xffff==1 and u32(x,32)==0x4253584e and cks(x)==u64(x,0):
                s.valid.append((u64(x,16),base+i))
                if not best or u64(x,16)>best[0]: best=(u64(x,16),base+i,x)
        s.xid,s.sbaddr,s.sb=best
        s.descbase,s.descn=base,n
    def blk(s,a): return s.im.rd(s.off+a*s.bs,s.bs)
    def node(s,b):
        fl,lv,nk=u16(b,32),u16(b,34),u32(b,36);to,tl=u16(b,40),u16(b,42)
        ks=56+to+tl;ve=s.bs-(40 if fl&1 else 0);r=[]
        for i in range(nk):
            if fl&4:
                k,v=u16(b,56+to+4*i),u16(b,56+to+4*i+2);kl=16;vl=16 if fl&2 else 8
            else: k,kl,v,vl=struct.unpack_from('<4H',b,56+to+8*i)
            r.append((b[ks+k:ks+k+kl], b[ve-v:ve-v+vl] if v!=0xffff else None))
        return fl,lv,r
    def omap(s,oid):
        o=s.blk(oid);t=u64(o,48);m={}
        def w(a):
            fl,lv,r=s.node(s.blk(a))
            for k,v in r:
                if fl&2:
                    m.setdefault(u64(k,0),[]).append((u64(k,8),u32(v,0),u32(v,4),u64(v,8)))
                else: w(u64(v,0))
        w(t);return m,o
    def eph(s):
        i,n=u32(s.sb,136),u32(s.sb,140);m={}
        for j in range(n):
            b=s.blk(s.descbase+(i+j)%(s.descn&0x7fffffff))
            if u32(b,24)&0xffff!=0xc: continue
            for k in range(u32(b,36)):
                e=b[40+40*k:80+40*k];m[u64(e,24)]=(u64(e,32),u32(e,0),u32(e,4),u32(e,8))
        return m
T={1:'SNAPM',2:'EXT',3:'INODE',4:'XATTR',5:'SIBL',6:'DSTR',7:'CRYPT',8:'FEXT',9:'DREC',10:'DSTAT',11:'SNAPN',12:'SMAP',13:'FINFO'}
def main():
    im=Img(sys.argv[1]);tree='-t' in sys.argv;nodes='-n' in sys.argv
    ps=parts(im) or [('raw',0,0,0)]
    for g,o,l,ss in ps:
        print('PART',g,hex(o),l,'ss',ss)
        if im.rd(o,4096)[32:36]!=b'NXSB': continue
        c=Cont(im,o);sb=c.sb
        print(' NX bs %d blocks %d feat %x ro %x inc %x xid %d at %d nextoid %d nextxid %d b0xid %d b0same %s flags %x newest %x maxfs %d'%(c.bs,u64(sb,40),u64(sb,48),u64(sb,56),u64(sb,64),c.xid,c.sbaddr,u64(sb,88),u64(sb,96),u64(c.b0,16),c.b0==sb,u64(sb,0x4f0),u64(sb,0x568),u32(sb,180)))
        e=c.eph();sm=e[u64(sb,152)];print(' eph',{k:(v[0],hex(v[1]),hex(v[2]),v[3]) for k,v in e.items()},'sm oid',u64(sb,152))
        s=b''.join(c.blk(sm[0]+i) for i in range(sm[3]//c.bs));
        print('  sm bpc %d cpc %d main: blocks %d chunks %d cibs %d cabs %d free %d addroff %d flags %x ver %x ssize %d'%(u32(s,36),u32(s,40),u64(s,48),u64(s,56),u32(s,64),u32(s,68),u64(s,72),u32(s,80),u32(s,144),u32(s,0x150),u32(s,0x154)))
        for i in range(3): print('  fq',i,struct.unpack_from('<QQQH',s,200+40*i))
        for i in range(u32(s,64)):
            a=u64(s,u32(s,80)+8*i);b=c.blk(a)
            for j in range(min(6,u32(b,36))): print('   cib',a,'xid',u64(b,16),'ci',struct.unpack_from('<QQIIQ',b,40+32*j))
        rp=e[u64(sb,168)];r=c.blk(rp[0]);print('  reaper head %d tail %d flags %x rl %d fs %d'%(u64(r,48),u64(r,56),u32(r,64),u32(r,68),u64(r,80)))
        om,_=c.omap(u64(sb,160))
        for i in range(100):
            v=u64(sb,184+8*i)
            if not v: continue
            pa=max(x for x in om[v] if x[0]<=c.xid)[3];a=c.blk(pa)
            name=a[704:960].split(b'\0')[0].decode();
            print(' VOL %d oid %d @%d xid %d %r role %x feat %x ro %x inc %x flags %x next_obj %d files %d dirs %d sym %d oth %d snaps %d alloc %d tot %d/%d unmount %d docid %d secroot %d/%x pfk'%(i,v,pa,u64(a,16),name,u16(a,964),u64(a,40),u64(a,48),u64(a,56),u64(a,0x108),u64(a,0xb0),u64(a,0xb8),u64(a,0xc0),u64(a,0xc8),u64(a,0xd0),u64(a,0xd8),u64(a,0x58),u64(a,0xe0),u64(a,0xe8),u64(a,0x40),u32(a,0x3c0),u64(a,0x448),u32(a,0x450)))
            print('   types root %x ext %x snap %x metacrypto %s modby %s docidx %s'%(u32(a,0x74),u32(a,0x78),u32(a,0x7c),a[0x60:0x74].hex(),[a[0x140+48*q:0x160+48*q].split(b'\0')[0].decode() for q in range(3)],a[0x420:0x460].hex()))
            if '-s' in sys.argv or (u16(a,964)!=0x40 and '-a' not in sys.argv): continue
            m,o=c.omap(u64(a,128));print('   omap',struct.unpack_from('<4I5Q',o,32),'entries',len(m), 'treexid',u64(c.blk(u64(o,48)),16))
            rt=max(m[u64(a,136)])[3]
            stat={}
            def w(pa,dep):
                b=c.blk(pa);assert cks(b)==u64(b,0)
                fl,lv,r=c.node(b)
                if nodes or dep==0: print('   ','  '*dep,'node @%d oid %d xid %d type %x/%x fl %x lv %d nk %d toc %s free %s kfl %s vfl %s'%(pa,u64(b,8),u64(b,16),u32(b,24),u32(b,28),fl,lv,len(r),struct.unpack_from('<2H',b,40),struct.unpack_from('<2H',b,44),struct.unpack_from('<2H',b,48),struct.unpack_from('<2H',b,52)))
                if fl&1: print('    info',struct.unpack_from('<6I2Q',b,c.bs-40))
                for k,v in r:
                    if not fl&2: w(max(m[u64(v,0)])[3],dep+1);continue
                    h=u64(k,0);t=h>>60;id=h&(1<<60)-1;stat[T.get(t,t)]=stat.get(T.get(t,t),0)+1
                    if tree: print('     ',id,T.get(t,t),show(t,k,v))
            w(rt,0);print('   records',stat)
def olook(c,root,oid,xid):
    a=root;best=None
    while True:
        b=c.blk(a);fl,lv,r=c.node(b);cur=None
        for k,v in r:
            if (u64(k,0),u64(k,8))<=(oid,xid): cur=(k,v)
        if cur is None: return None
        if fl&2: return u64(cur[1],8) if u64(cur[0],0)==oid else None
        a=u64(cur[1],0)
def recs(c,oroot,rootoid,xid,id):
    out=[]
    def w(oid):
        b=c.blk(olook(c,oroot,oid,xid));fl,lv,r=c.node(b)
        for i,(k,v) in enumerate(r):
            me=u64(k,0)&(1<<60)-1
            if fl&2:
                if me==id: out.append((k,v))
            else:
                nx=u64(r[i+1][0],0)&(1<<60)-1 if i+1<len(r) else 1<<61
                if me<=id<=nx: w(u64(v,0))
    w(rootoid);return out
def live(im,paths):
    for g,o,l,ss in parts(im):
        if im.rd(o,4096)[32:36]!=b'NXSB': continue
        c=Cont(im,o);sb=c.sb;croot=u64(c.blk(u64(sb,160)),48)
        for i in range(100):
            v=u64(sb,184+8*i)
            if not v: continue
            a=c.blk(olook(c,croot,v,c.xid))
            if u16(a,964)!=0x40: continue
            orv=u64(c.blk(u64(a,128)),48);rt=u64(a,136)
            b=c.blk(olook(c,orv,rt,c.xid));print('fsroot',u32(b,24),u32(b,28),'info',struct.unpack_from('<6I2Q',b,c.bs-40))
            b=c.blk(orv);print('omroot xid',u64(b,16),'lv',u16(b,34),'nk',u32(b,36),'info',struct.unpack_from('<6I2Q',b,c.bs-40))
            for p in paths:
                id=2;ok=True
                for q in p.strip('/').split('/'):
                    f=[(k,v) for k,v in recs(c,orv,rt,c.xid,id) if u64(k,0)>>60==9 and k[12:-1].decode().lower()==q.lower()]
                    if not f: ok=False;print(p,'missing',q);break
                    print('  drec',show(9,*f[0]));id=u64(f[0][1],0)
                if not ok: continue
                for k,v in recs(c,orv,rt,c.xid,id):
                    t=u64(k,0)>>60
                    if t!=9: print(p,id,T.get(t,t),show(t,k,v))
def show(t,k,v):
    if t==3:
        s='par %d priv %d t %d %d %d %d ifl %x nch %d pc %d wgc %d bsd %x %d:%d mode %o pad %d usz %d'%struct.unpack_from('<6QQiIIIIIHHQ',v,0)
        x=v[92:]
        if x:
            n,us=struct.unpack_from('<HH',x,0);p=4+4*n;s+=' xf(%d,%d)'%(n,us)
            for i in range(n):
                ty,f,sz=struct.unpack_from('<BBH',x,4+4*i);d=x[p:p+sz];s+=' [%d f%x %s]'%(ty,f,d if ty==4 else (struct.unpack('<5Q',d) if ty==8 else d.hex()));p+=(sz+7)&~7
        return s
    if t==9: h=u32(k,8);return 'hash %x %s -> %d added %d fl %x xf %s'%(h>>10,k[12:12+(h&1023)],u64(v,0),u64(v,8),u16(v,16),v[18:].hex())
    if t==4: return '%s fl %x len %d %s'%(k[10:],u16(v,0),u16(v,2),v[4:44].hex())
    return k[8:].hex()+' '+(v or b'').hex()
if __name__=='__main__':
    live(Img(sys.argv[2]),sys.argv[3:]) if sys.argv[1]=='-live' else main()
