#!/bin/bash
cd "$(dirname "$0")/.."
. lab/common.sh
for s in ${LAB_STEPS:-$(cat lab/steps)}; do echo; echo "######## $s"; . "lab/$s"; done
exit 0
