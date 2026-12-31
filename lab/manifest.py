#!/usr/bin/env python3
# Lab: one line for everything on a volume but what the test adds, with contents and attributes.
import os, sys, hashlib, stat
M = sys.argv[1]; skip = set(sys.argv[2:]); out = []
new = ('/Library/LaunchDaemons/com.idream.setup.plist', '/Library/Preferences/FeatureFlags/Domain/backboardd.plist')
for d, ds, fs in os.walk(M):
    ds[:] = [x for x in ds if x not in ('.fseventsd', '.Spotlight-V100', '.Trashes')]
    for n in ds + fs:
        p = os.path.join(d, n); q = p[len(M):]
        if q in new: continue
        s = os.lstat(p); h = ''
        if stat.S_ISREG(s.st_mode): h = hashlib.md5(open(p, 'rb').read()).hexdigest()
        elif stat.S_ISLNK(s.st_mode): h = os.readlink(p)
        t = '' if stat.S_ISDIR(s.st_mode) else str(s.st_mtime_ns)
        out.append(' '.join(map(str, [ascii(q), oct(s.st_mode), s.st_uid, s.st_gid, 0 if stat.S_ISDIR(s.st_mode) else s.st_size, s.st_flags, s.st_ino, t, h])))
print('\n'.join(sorted(out)))
