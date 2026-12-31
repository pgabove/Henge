say "The check meant for the real Mac"
sudo mkdir -p /Library/lab; sudo cp lab/sipcheck.sh /Library/lab/; sed -n '/^lp() {/,/bootout system.\$l 2>.dev.null; }$/p' lab/16-strict.sh > /tmp/lp.sh; . /tmp/lp.sh
lp lab.chk /bin/dash /Library/lab/sipcheck.sh
