#!/bin/bash
# Lab: starts a copy of the installed Mac, again whenever it restarts itself, as the app does. start.sh STEM WORK ECID SECONDS NAME CPUS RAM
cd "$(dirname "$0")/.."; W=$2 N=$5; I=$W/b.img X=$W/b.aux; rm -f $I $X; cp -c $1.img $I; cp -c $1.aux $X
log() { echo "[$(date +%T)] $*"; }
[ $N = edited ] && { ./build/apfs_add_fast $I /Library/LaunchDaemons/com.idream.setup.plist=$W/setup.plist /Library/Preferences/FeatureFlags/Domain/backboardd.plist=$W/ff.plist || exit 1; }
mkdir -p $W/app $W/share; cp lab/inside.sh $W/app/idream-setup.sh; echo x | gzip > $W/app/henge-agent.gz; rm -f $W/share/*; cp $W/f $W/share/f 2>/dev/null
E=$(( $(date +%s) + $4 )); seen=/tmp/seen-$N; rm -rf $seen; mkdir $seen
show() { for f in $W/share/*.txt; do [ -f "$f" ] && [ ! -f "$seen/$(basename $f)" ] && { sleep 1; log "$N: $(basename $f)"; cut -c1-230 "$f"; touch "$seen/$(basename $f)"; }; done; }
for n in $(seq 1 ${STARTS:-12}); do B=$(date +%s); log "$N: start $n"
  HV_AGENT=$W/app/henge-agent.gz HV_SHARE_LOG=1 HV_RAM_GREP="panic(,Panic,userspace watchdog,watchdog timeout,idream,shutdown cause,shutdown stall,restart" HV_RAM_GREP_OUT=$W/ram$n.txt ./build/hengevm --phone --rom $W/rom --disk $I --aux $X --ecid $3 --ram $7 --cpus $6 --share $W/share > $W/start$n.log 2>&1 & P=$!
  k=0; while kill -0 $P 2>/dev/null && [ $(date +%s) -lt $E ]; do sleep 2; k=$((k+1)); show; done
  if kill -0 $P 2>/dev/null; then log "$N: still running, stopped from outside"; kill -TERM $P; for i in $(seq 40); do kill -0 $P 2>/dev/null || break; sleep 1; done; kill -9 $P 2>/dev/null; out=1; fi
  wait $P 2>/dev/null; show; log "$N: start $n ended after $(( $(date +%s) - B )) s: $(grep -a 'guest requested\|guest reported\|stopped (' $W/start$n.log | tr '\n' ' ' | cut -c1-300)"
  grep -a "^share:" $W/start$n.log | sort | uniq -c | sort -rn | head -12; grep -a -i "panic\|watchdog" $W/ram$n.txt 2>/dev/null | cut -c1-260 | sort -u -k2 | head -${GREP:-25}; grep -a "idream\|shutdown cause" $W/ram$n.txt 2>/dev/null | cut -c1-200 | sort -u -k2 | head -8
  python3 lab/vol.py $I | grep -A2 'role 40' | cut -c1-200
  ls $W/share | grep -q "last-2" && { touch $W/$N.ok; break; }; [ -n "$out" ] && break
  grep -aq "guest requested" $W/start$n.log || { tail -20 $W/start$n.log | cut -c1-200; break; }
done
cp -c $I $W/after.img; sudo bash -c "D=\$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage $W/after.img | awk '/GUID_partition_scheme/{print \$1}'); sleep 3; for P in \$(diskutil list \$D | awk '/Apple_APFS Container/{for(i=1;i<=NF;i++)if(\$i==\"Container\")print \$(i+1)}'); do perl -e 'alarm shift; exec @ARGV' 1200 fsck_apfs -n /dev/r\$P > /tmp/f; echo \"fsck of \$P after the starts: \$?\"; grep -i 'error\|invalid' /tmp/f | head
  X=\$(diskutil apfs list \$P | sed -n 's/.*APFS Volume Disk (Role): *\([a-z0-9]*\) *(Data).*/\1/p' | head -1); [ -n \"\$X\" ] && mkdir -p /tmp/am && mount -t apfs -o nobrowse,owners,rdonly /dev/\$X /tmp/am && { ls -lO /tmp/am/Library/LaunchDaemons /tmp/am/Library/Preferences/FeatureFlags/Domain; ls -lt /tmp/am/Library/Logs/DiagnosticReports /tmp/am/private/var/log | head -30; for r in \$(ls -t /tmp/am/Library/Logs/DiagnosticReports/*.panic /tmp/am/Library/Logs/DiagnosticReports/*.ips 2>/dev/null | head -4); do echo \"--- \$(basename \$r)\"; head -c 1500 \$r; echo; done; umount /tmp/am; }; done; for i in 1 2 3 4 5; do hdiutil detach \$D >/dev/null 2>&1 && break; sleep 2; done; hdiutil detach -force \$D >/dev/null 2>&1"; rm -f $W/after.img
