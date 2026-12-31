#!/usr/bin/env python3
# Lab: the header of one container block of this Mac's own disk (numbers only). usage: peek.py BLOCK
import struct, sys
f = open('/dev/disk0', 'rb'); g = f.read(4096 * 10); base = 0
lba, n, es = struct.unpack_from('<Q', g, 512 + 72)[0], struct.unpack_from('<I', g, 512 + 80)[0], struct.unpack_from('<I', g, 512 + 84)[0]
for i in range(n):
    e = g[lba * 512 + i * es:][:es]
    if e[:4] == bytes([0xef, 0x57, 0x34, 0x7c]): base = struct.unpack_from('<Q', e, 32)[0] * 512
f.seek(base + int(sys.argv[1]) * 4096); b = f.read(4096)
print('block', sys.argv[1], 'oid %d xid %d type %x/%x flags %x level %d keys %d toc %d,%d free %d,%d' % struct.unpack_from('<QQIIHHIHHHH', b, 8))
