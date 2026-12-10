#!/bin/bash
# On the Mac: checks the installed GroqDictate uses the mic in Settings only while Test is on
# (`settings-mic.swift`), by the orange dot in the menu bar. It shows Settings and steals focus for ~10 s, from a Ghostty window
# (Accessibility-trusted) since macOS ignores AX actions from an SSH session, so it refuses
# while he's dictating, typing, or on a Call Assist call.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
journal="$HOME/Library/Application Support/GroqDictate/Diagnostics/diagnostics.jsonl"
sentinel="$HOME/Library/Application Support/CallAssist/call-active.pid"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -O "$here/settings-mic.swift" -o "$work/probe"

[ -e "$sentinel" ] && { echo "refused: a Call Assist call is live ($sentinel)"; exit 2; }
idle=$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ && !done {print int($NF/1000000000); done=1}')
[ "$idle" -ge 30 ] || { echo "refused: keyboard or mouse used ${idle}s ago"; exit 2; }
state=$(grep '"install_location":"applications"' "$journal" | grep -o '"message":"state [^"]*' | tail -n 1)
case "$state" in
    *"-> idle"*) ;;
    *) echo "refused: GroqDictate is not idle (${state#*:})"; exit 2 ;;
esac
pid=$(pgrep -x GroqDictate) || { echo "refused: GroqDictate isn't running"; exit 2; }
crops="${TMPDIR:-/tmp}/groqdictate-settings-mic"
rm -rf "$crops"; mkdir -p "$crops"

cat > "$work/run" <<RUN
#!/bin/bash
"$work/probe" $pid "$crops" > "$work/out" 2>&1
echo \$? > "$work/status"
RUN
chmod +x "$work/run"

before=$(pgrep -x ghostty | sort || true)
open -na /Applications/Ghostty.app --args --wait-after-command=false --quit-after-last-window-closed=true -e "$work/run"
for _ in $(seq 1 60); do [ -s "$work/status" ] && break; sleep 1; done
sleep 1
for p in $(comm -13 <(echo "$before") <(pgrep -x ghostty | sort || true)); do kill "$p"; done
cat "$work/out" 2>/dev/null || true
echo "menu bar strips: $crops"
[ -s "$work/status" ] || { echo "FAIL: probe did not finish"; exit 1; }
exit "$(cat "$work/status")"
