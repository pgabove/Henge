import io,contextlib,struct
src=open('lab/policy.py').read().split("\nprint('\\n===== names behind the numbers')")[0]
with contextlib.redirect_stdout(io.StringIO()): exec(src)
o,t,nb,N,cnt,op=found[0]; OPS=names[:N]
def raw(a,n=120): return b[nb+8*cnt+8*a:nb+8*cnt+8*a+n]
def show(s): return ''.join(chr(c) if 32<=c<127 else '.' for c in s)
for name in ('user-preference-write','user-preference-read','signal'):
    if name not in OPS: print('no operation',name); continue
    i=op[OPS.index(name)]; g=reach(i); print('==',name,'starts at',i,'default',op[0])
    for x in sorted(g):
        n=g[x]
        if n[0]: print('  %d END %s %s'%(x,n.hex(),lit(struct.unpack_from('<H',n,6)[0]) or '')); continue
        f,a,m,u=n[1],*struct.unpack_from('<HHH',n,2); print('  %d test %d %s yes %d no %d'%(x,f,(lit(a) if f in(58,63,66,87) else None) or hex(a)+' '+(show(raw(a,72)) if a>16 else ''),m,u))
