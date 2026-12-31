#!/bin/sh
# e2e.sh old|new set LAT LON | back : the location functions of tools/idream-setup.sh itself, as root from a LaunchDaemon
which=$1; shift
sed -e '$d' -e 's#^PATH=.*#PATH=/private/tmp/emu:/usr/bin:/bin:/usr/sbin:/sbin#' /Library/lab/setup-$which.sh > /private/tmp/s.$which.sh
. /private/tmp/s.$which.sh
STATE=/private/tmp/state; LOG=/private/tmp/e2e.log; mkdir -p $STATE
t0=$(date +%s)
case $1 in
set) set_location "$2" "$3" 30; echo "set_location -> $? after $(($(date +%s) - t0)) s"
    echo "$2,$3" > $STATE/location; sleep 5; if location_in_use; then echo "in use"; else echo "not in use"; fi;;
back) location_back; echo "location_back -> $? after $(($(date +%s) - t0)) s";;
esac
