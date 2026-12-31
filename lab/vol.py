#!/usr/bin/env python3
# Lab: what a virtual Mac's disk image holds, numbers only: containers, checkpoints, volumes. usage: vol.py IMAGE
import struct, sys
f = open(sys.argv[1], 'rb')
u16 = lambda b, o: struct.unpack_from('<H', b, o)[0]
u32 = lambda b, o: struct.unpack_from('<I', b, o)[0]
u64 = lambda b, o: struct.unpack_from('<Q', b, o)[0]
def at(off, n):
    f.seek(off); return f.read(n)
g = at(0, 65536); parts = []
lba, n, es = u64(g, 512 + 72), u32(g, 512 + 80), u32(g, 512 + 84)
t = at(lba * 512, n * es)
for i in range(n):
    e = t[i * es:][:es]
    if e[:16] != bytes(16): parts.append((u64(e, 32), u64(e, 40), e[56:128].decode('utf-16le').rstrip('\0'), e[:4].hex()))
for a, z, name, kind in parts:
    base = a * 512; b0 = at(base, 4096)
    print('partition %s type %s lba %d-%d' % (name, kind, a, z), '' if u32(b0, 32) == 0x4253584e else 'NOT APFS')
    if u32(b0, 32) != 0x4253584e: continue
    rd = lambda x: at(base + x * 4096, 4096)
    dn, db, best = u32(b0, 104), u64(b0, 112), None; seen = []
    for i in range(dn):
        b = rd(db + i)
        if u32(b, 24) == 0x80000001 and u32(b, 32) == 0x4253584e:
            seen.append(u64(b, 16))
            if best is None or u64(b, 16) > u64(best, 16): best = b; bi = i
    print('  container blocks %d desc %d@%d data %d@%d block0 xid %d newest xid %d (in ring: %d, %d..%d) next_xid %d next_oid %d' % (u64(b0, 40), dn, db, u32(b0, 108), u64(b0, 120), u64(b0, 16), u64(best, 16), len(seen), min(seen), max(seen), u64(best, 96), u64(best, 88)))
    same = bytearray(b0); same[:8] = best[:8]; same[984:984+256] = best[984:984+256]
    print('  features %x ro %x incompat %x flags %x keylocker %d+%d mkb %d+%d efi %d blocked_out %d+%d evict %d newest_mounted %x fusion %s block0==newest %s' % (u64(best, 48), u64(best, 56), u64(best, 64), u64(best, 1264), u64(best, 1296), u64(best, 1304), u64(best, 1392), u64(best, 1400), u64(best, 1272), u64(best, 1240), u64(best, 1248), u64(best, 1256), u64(best, 1384), 'yes' if best[1280:1296] != bytes(16) else 'no', bytes(same) == best))
    om = rd(u64(best, 160)); r = rd(u64(om, 48)); vols = {}
    def omap(node):
        lvl, nk, toc = u16(node, 34), u32(node, 36), u16(node, 42); vend = 4096 - (40 if u16(node, 32) & 1 else 0)
        for i in range(nk):
            ko, vo = u16(node, 56 + 4 * i), u16(node, 58 + 4 * i); k = 56 + toc + ko; v = vend - vo
            if lvl: omap(rd(u64(node, v)))
            else: vols[u64(node, k)] = (u64(node, k + 8), u64(node, v + 8), u32(node, v))
    omap(r)
    for i in range(100):
        o = u64(best, 184 + 8 * i)
        if not o: continue
        v = rd(vols[o][1]); nm = v[0x2c0:0x3c0].split(b'\0')[0].decode()
        print('  volume %d "%s" role %x xid %d' % (o, nm, u16(v, 0x3c4), u64(v, 16)))
        print('    features %x ro %x incompat %x fs_flags %x reserve %d quota %d alloc %d crypto %s' % (u64(v, 0x28), u64(v, 0x30), u64(v, 0x38), u64(v, 0x108), u64(v, 0x48), u64(v, 0x50), u64(v, 0x58), v[0x60:0x74].hex()))
        print('    root %x omap %d next_ino %d files %d dirs %d links %d other %d snaps %d alloced %d freed %d group %s' % (u32(v, 0x74), u64(v, 0x80), u64(v, 0xb0), u64(v, 0xb8), u64(v, 0xc0), u64(v, 0xc8), u64(v, 0xd0), u64(v, 0xd8), u64(v, 0xe0), u64(v, 0xe8), 'yes' if v[0x3f0:0x400] != bytes(16) else 'no'))
        print('    revert %d/%d root_to %d er %d integrity %d fext %d docid %s sec_root %d doc_id %d by "%s"' % (u64(v, 0xa0), u64(v, 0xa8), u64(v, 0x3c8), u64(v, 0x3d0), u64(v, 0x400), u64(v, 0x408), '/'.join(str(u64(v, x)) for x in (0x420, 0x428, 0x430, 0x438, 0x440)), u64(v, 0x448), u32(v, 0x3c0), v[0x110:0x130].split(b'\0')[0].decode()))
        m = rd(u64(v, 0x80)); print('    omap flags %x snaps %d tree %d snaptree %d recent %d pending %d/%d' % (u32(m, 32), u32(m, 36), u64(m, 48), u64(m, 56), u64(m, 64), u64(m, 72), u64(m, 80)))
