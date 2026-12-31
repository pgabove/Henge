say "A macOS that does not take it in the session, and a writer with Full Disk Access"
mkdir -p /private/tmp/emu; rm -f /private/tmp/emu/*; printf '#!/bin/sh\ncase "$*" in *asuser*write*|*asuser*delete*) exit 1;; esac\nexec /bin/launchctl "$@"\n' > /private/tmp/emu/launchctl; chmod 755 /private/tmp/emu /private/tmp/emu/launchctl
sudo cp lab/setup-new.sh /Library/lab/; sudo rm -rf /private/tmp/state
V() { sudo -H -u _locationd defaults -currentHost read com.apple.locationd 2>/dev/null | tr -d '\n' | tr -s ' '; echo; }
lp lab.f1 /bin/sh /Library/lab/e2e.sh new set 48.8584 2.2945; echo "seen: $(V)"; probe 6 | grep -E 'FIX #1|END'
lp lab.f2 /bin/sh /Library/lab/e2e.sh new set 51.4779 -0.0015; echo "seen: $(V)"; probe 6 | grep -E 'FIX #1|END'
lp lab.f3 /bin/sh /Library/lab/e2e.sh new back; echo "seen: $(V)"
