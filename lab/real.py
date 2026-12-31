#!/usr/bin/env python3
# Lab: fetches a public virtual Mac (a real macOS installation, as Tart stores it) into a raw disk image that is
# thrown away with the runner. usage: real.py REPO TAG OUT
import json, os, subprocess, sys, urllib.request, concurrent.futures as cf
repo, tag, out = sys.argv[1:4]
def get(u, h={}): return urllib.request.urlopen(urllib.request.Request(u, headers=h), timeout=120)
m = None
for repo in repo.split(','):
    try:
        tok = json.load(get(f'https://ghcr.io/token?service=ghcr.io&scope=repository:{repo}:pull'))['token']
        A = {'Authorization': 'Bearer ' + tok, 'Accept': 'application/vnd.oci.image.manifest.v1+json'}
        print(repo, json.load(get(f'https://ghcr.io/v2/{repo}/tags/list', A))['tags'][:40], flush=True)
        m = json.load(get(f'https://ghcr.io/v2/{repo}/manifests/{tag}', A)); break
    except Exception as e: print(repo, e, flush=True)
if not m: raise SystemExit('none of these can be had')
off, jobs = 0, []
for l in m['layers']:
    if not l['mediaType'].endswith('disk.v2'): print('other layer', l['mediaType'], l['size']); continue
    n = int(l['annotations']['org.cirruslabs.tart.uncompressed-size']); jobs.append((l['digest'], off, n)); off += n
print(repo, tag, m.get('annotations'), len(jobs), 'layers,', sum(l['size'] for l in m['layers']) >> 20, 'MB packed,', off >> 20, 'MB disk', flush=True)
with open(out, 'wb') as f: f.truncate(off)
def one(j):
    dg, o, n = j
    for attempt in range(4):
        p = subprocess.Popen(f"curl -sfL --retry 5 -H 'Authorization: Bearer {tok}' https://ghcr.io/v2/{repo}/blobs/{dg} | compression_tool -decode -a lz4", shell=True, stdout=subprocess.PIPE)
        fd = os.open(out, os.O_WRONLY); at = 0; z = bytes(65536)
        while True:
            b = p.stdout.read(65536)
            if not b: break
            if b != z[:len(b)]: os.pwrite(fd, b, o + at)
            at += len(b)
        os.close(fd); p.wait()
        if at == n: return
    raise SystemExit(f'layer at {o}: {at} of {n}')
with cf.ThreadPoolExecutor(6) as x: list(x.map(one, jobs))
print('fetched')
