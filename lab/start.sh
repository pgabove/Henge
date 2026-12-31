#!/bin/bash
# Lab: starts a copy of the installed Mac, twice. start.sh STEM WORK ECID SECONDS NAME CPUS RAM
cd "$(dirname "$0")/.."; W=$2 N=$5; I=$W/b.img X=$W/b.aux; cp -c $1.img $I; cp -c $1.aux $X
log() { echo "[$(date +%T)] $*"; }
[ $N = edited ] && { ./build/apfs_add_fast $I /Library/LaunchDaemons/com.idream.setup.plist=$W/setup.plist /Library/Preferences/FeatureFlags/Domain/backboardd.plist=$W/ff.plist || exit 1; }
mkdir -p $W/app $W/share; cp lab/inside.sh $W/app/idream-setup.sh; echo x | gzip > $W/app/henge-agent.gz; rm -f $W/share/*
for n in 1 2; do log "$N: start $n"
  HV_AGENT=$W/app/henge-agent.gz HV_SHARE_LOG=1 ./build/hengevm --phone --rom $W/rom --disk $I --aux $X --ecid $3 --ram $7 --cpus $6 --share $W/share > $W/start$n.log 2>&1 & P=$!
  E=$(( $(date +%s) + $4 )); k=0
  while kill -0 $P 2>/dev/null && [ $(date +%s) -lt $E ]; do sleep 5; k=$((k+1)); for f in $W/share/*.txt; do [ -f "$f" ] && [ ! -f "$f.seen" ] && { sleep 2; log "$N: $(basename $f)"; cat "$f"; touch "$f.seen"; }; done; [ $((k % 36)) = 0 ] && log "$N: $(tail -1 $W/start$n.log | cut -c1-200)"; done
  kill -0 $P 2>/dev/null && { log "$N: still running, stopped from outside"; kill -TERM $P; sleep 20; kill -9 $P 2>/dev/null; } || log "$N: it switched itself off"
  for f in $W/share/*.txt; do [ -f "$f" ] && [ ! -f "$f.seen" ] && { log "$N: $(basename $f)"; cat "$f"; touch "$f.seen"; }; done
  grep -i "share\|panic\|halt" $W/start$n.log | cut -c1-200 | tail -15; tail -12 $W/start$n.log | cut -c1-200
  python3 lab/vol.py $I | grep -A4 'role 40\|newest'; ls $W/share | grep -q "last-$n" && [ $n = 2 ] && touch $W/$N.ok
  [ $N = plain ] && break
done
cp -c $I $W/after.img; sudo bash -c "D=\$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage $W/after.img | awk '/GUID_partition_scheme/{print \$1}'); sleep 3; for P in \$(diskutil list \$D | awk '/Apple_APFS Container/{for(i=1;i<=NF;i++)if(\$i==\"Container\")print \$(i+1)}'); do perl -e 'alarm shift; exec @ARGV' 1200 fsck_apfs -n /dev/r\$P > /tmp/f; echo \"fsck of \$P after the starts: \$?\"; grep -i 'warn\|error\|invalid' /tmp/f | head; done; hdiutil detach \$D >/dev/null || hdiutil detach -force \$D"; rm -f $W/after.img
