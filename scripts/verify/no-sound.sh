#!/bin/bash
# On the Mac: checks the installed GroqDictate says "No sound from Desk Mic (A02)" when its mic
# sends only silence (docs/no-sound.md). As on 10 Dec, the A02's packets stop reaching the bridge
# that feeds Desk Mic, here by a firewall rule in its own pf anchor, so Desk Mic sends exact zeros.
# It takes his mic for about a minute and posts Right ⌘ and Esc from a Ghostty window
# (Accessibility-trusted), so it refuses while he's dictating, typing or on a call, or when Desk
# Mic isn't the mic GroqDictate records. The rule is always removed on the way out.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
journal="$HOME/Library/Application Support/GroqDictate/Diagnostics/diagnostics.jsonl"
sentinel="$HOME/Library/Application Support/CallAssist/call-active.pid"
anchor="com.apple/900.groqdictate-verify"

work=$(mktemp -d)
restore_mic() {
    sudo -n /sbin/pfctl -q -a "$anchor" -F rules 2>/dev/null || true
    rm -rf "$work"
}
trap restore_mic EXIT
swiftc -O "$here/no-sound.swift" -o "$work/probe"

[ -e "$sentinel" ] && { echo "refused: a Call Assist call is live ($sentinel)"; exit 2; }
idle=$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ && !done {print int($NF/1000000000); done=1}')
[ "$idle" -ge 30 ] || { echo "refused: keyboard or mouse used ${idle}s ago"; exit 2; }
state=$(grep '"install_location":"applications"' "$journal" | grep -o '"message":"state [^"]*' | tail -n 1)
case "$state" in
    *"-> idle"*) ;;
    *) echo "refused: GroqDictate is not idle (${state#*:})"; exit 2 ;;
esac
pgrep -x GroqDictate >/dev/null || { echo "refused: GroqDictate isn't running"; exit 2; }
[ -z "$(defaults read com.groqdictate mic-uid 2>/dev/null || true)" ] || { echo "refused: GroqDictate records a picked mic, not System Default"; exit 2; }
default_input=$(system_profiler SPAudioDataType 2>/dev/null | grep -B4 "Default Input Device: Yes" | grep -E '^ +[^ ].*:$' | tail -n 1 | sed 's/^ *//; s/:$//')
[ "$default_input" = "Desk Mic (A02)" ] || { echo "refused: the default input is '$default_input', not Desk Mic (A02)"; exit 2; }
pgrep -x PhoneMicBridge >/dev/null || { echo "refused: the Desk Mic bridge isn't running"; exit 2; }
sudo -n /sbin/pfctl -s info >/dev/null 2>&1 || { echo "refused: no passwordless sudo for pfctl"; exit 2; }

cat > "$work/run" <<RUN
#!/bin/bash
"$work/probe" "$journal" "$anchor" > "$work/out" 2>&1
echo \$? > "$work/status"
RUN
chmod +x "$work/run"

before=$(pgrep -x ghostty | sort || true)
open -na /Applications/Ghostty.app --args --wait-after-command=false --quit-after-last-window-closed=true -e "$work/run"
for _ in $(seq 1 120); do [ -s "$work/status" ] && break; sleep 1; done
sleep 1
for p in $(comm -13 <(echo "$before") <(pgrep -x ghostty | sort || true)); do kill "$p"; done
cat "$work/out" 2>/dev/null || true
[ -s "$work/status" ] || { echo "FAIL: probe did not finish"; exit 1; }
status=$(cat "$work/status")
sleep 3
restore_mic
rules=$(sudo -n /sbin/pfctl -a "$anchor" -s rules 2>/dev/null | grep -c . || true)
packets=$( (sudo -n /usr/sbin/tcpdump -ni bridge100 -c 5 "udp and src host 192.168.2.3 and src port 47890" 2>/dev/null & p=$!; sleep 3; kill $p 2>/dev/null) | grep -c UDP || true)
if [ "$rules" -eq 0 ] && [ "$packets" -ge 5 ]; then echo "PASS Desk Mic is receiving again"; else echo "FAIL Desk Mic: block rules=$rules, A02 packets seen=$packets"; status=1; fi
exit "$status"
