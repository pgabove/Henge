#!/usr/bin/env python3
# Lab: copies a folder tree with owners, modes and small files. usage: seed.py FROM TO
import os, shutil, sys
A, B = sys.argv[1:3]; n = 0
for d, ds, fs in os.walk(A):
    if n > 12000: break
    t = os.path.join(B, os.path.relpath(d, A))
    for x in list(ds):
        p, q = os.path.join(d, x), os.path.join(t, x)
        if os.path.islink(p): os.symlink(os.readlink(p), q); ds.remove(x); continue
        if not os.path.isdir(q): os.mkdir(q)
        s = os.lstat(p); os.chown(q, s.st_uid, s.st_gid); os.chmod(q, s.st_mode & 0o7777); n += 1
    for x in fs:
        p, q = os.path.join(d, x), os.path.join(t, x); s = os.lstat(p)
        try:
            if os.path.islink(p): os.symlink(os.readlink(p), q)
            elif os.path.isfile(p):
                if s.st_size > 200000: open(q, 'w').close()
                else: shutil.copyfile(p, q)
                os.chown(q, s.st_uid, s.st_gid); os.chmod(q, s.st_mode & 0o7777)
            n += 1
        except OSError as e: print(e, file=sys.stderr)
print(n, 'things copied')
