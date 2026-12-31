cat > /tmp/ui.applescript <<'A'
on run
 set out to ""
 tell application "System Events"
  repeat with pn in {"CoreLocationAgent", "UserNotificationCenter", "CoreServicesUIAgent", "NotificationCenter", "Probe"}
   if exists process pn then
    tell process pn
     set out to out & pn & " windows=" & (count of windows) & linefeed
     repeat with w in windows
      try
       set bn to ""
       repeat with b in (every button of w)
        set bn to bn & "[" & (name of b as text) & "/" & (description of b as text) & "]"
       end repeat
       set out to out & "  buttons " & bn & linefeed
       set out to out & "  texts " & ((value of every static text of w) as text) & linefeed
      end try
      try
       click button "Allow" of w
       set out to out & "  CLICKED Allow" & linefeed
      end try
     end repeat
    end tell
   end if
  end repeat
 end tell
 return out
end run
A
