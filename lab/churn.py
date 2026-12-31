#!/usr/bin/env python3
# Lab: fills and empties a mounted volume at random, with made-up files. usage: churn.py MOUNT SEED OPS KIND
import os, random, sys, subprocess, ctypes
M, seed, ops, kind = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
R = random.Random(seed)
libc = ctypes.CDLL(None, use_errno=True)
def setx(p, n, v): libc.setxattr(p.encode(), n.encode(), v, len(v), 0, 1)
def name():
    k = R.random()
    if k < .7: s = ''.join(R.choice('abcdefghijklmnopqrstuvwxyzABCDEF0123456789-_. ') for _ in range(R.randint(1, 24)))
    elif k < .9: s = ''.join(R.choice('abcdefghijklmnopqrstuvwxyz') for _ in range(R.randint(30, 200)))
    else: s = ''.join(R.choice('äöüßéñ日本語한글ΑΒΓЖЗИ🙂x') for _ in range(R.randint(1, 30)))
    return s.strip('. ') + str(R.randint(0, 10**9))
dirs = [d for d, _, _ in os.walk(M) if '.fseventsd' not in d and '.Spotlight' not in d][:400]
files = []
for d in dirs:
    try: files += [os.path.join(d, f) for f in os.listdir(d) if os.path.isfile(os.path.join(d, f))]
    except OSError: pass
for i in range(ops):
    k = R.random()
    try:
        if k < .55 or not files:
            p = os.path.join(R.choice(dirs[-30:] if R.random() < .5 else dirs), name())
            n = R.choice([0, 1, R.randint(1, 400), R.randint(1, 5000), R.randint(1, 5000), R.randint(1, 60000), 3000000 if R.random() < .02 else 7])
            with open(p, 'wb') as f:
                f.write(R.randbytes(min(n, 2000)) * (n // 2000 + 1) if n else b'')
                if R.random() < .02: f.truncate(5000000)
            files.append(p)
            if R.random() < .15: setx(p, 'org.test.' + name()[:40], R.randbytes(R.choice([1, 40, 120, 900, 3700, 9000])))
            os.chmod(p, R.choice([0o644, 0o600, 0o755]))
            if R.random() < .3: os.chown(p, R.choice([0, 501, 99]), R.choice([0, 20, 80]))
        elif k < .63:
            p = os.path.join(R.choice(dirs), name()); os.mkdir(p); dirs.append(p)
        elif k < .85:
            p = files.pop(R.randrange(len(files))); os.unlink(p)
        elif k < .90:
            p = R.choice(files); q = os.path.join(R.choice(dirs), name()); os.rename(p, q); files.remove(p); files.append(q)
        elif k < .92: os.symlink(name(), os.path.join(R.choice(dirs), name()))
        elif k < .94: q = os.path.join(R.choice(dirs), name()); os.link(R.choice(files), q); files.append(q)
        elif k < .96: q = os.path.join(R.choice(dirs), name()); libc.clonefile(R.choice(files).encode(), q.encode(), 0)
        elif k < .97 and kind != 'quiet': subprocess.run(['chmod', '+a', 'everyone allow read', R.choice(files)], stderr=subprocess.DEVNULL)
        else:
            with open(R.choice(files), 'ab') as f: f.write(R.randbytes(R.randint(1, 3000)))
    except OSError as e:
        if e.errno == 28: break
