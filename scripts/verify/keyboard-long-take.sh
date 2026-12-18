#!/bin/bash
# On the Mac, holding the XR (`mac-run --use iphone -- scripts/verify/keyboard-long-take.sh <take.aac>`):
# checks the installed keyboard finishes a saved take of 10 minutes or more by itself, in the same process (iOS
# ended it at 77 MB on a 5.6-minute take before 5bd812f), and that a take saved mid-transcription waits for Retry.
# <take.aac> is a real keyboard take (raw AAC with speech), repeated to 10 minutes. Gemini may write an exact repeat
# once. The text goes into Settings' search field and is cleared; the clipboard is put back. Refuses if the
# keyboard holds an unsent take, which would be his dictation.
set -euo pipefail
U=00008020-001D71990CBB002E
KB=com.groqdictate.ios.keyboard
SUPPORT="Library/Application Support"
export PATH="$HOME/Library/pnpm:$HOME/Library/pnpm/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
export AGENT_DEVICE_SESSION_IDLE_TIMEOUT_MS=0

ad() { agent-device "$@" --udid "$U" --session iphone; }
snapshot() { ad snapshot -i 2>&1; }
ref() { snapshot | grep -E "$1" | head -n 1 | cut -d' ' -f1 || true; }
saved_takes() { xcrun devicectl device info files --device "$U" --domain-type appDataContainer --domain-identifier "$KB" 2>/dev/null | grep -c "$SUPPORT/take.aac" || true; }
put() { xcrun devicectl device copy to --device "$U" --domain-type appDataContainer --domain-identifier "$KB" --source "$1" --destination "$SUPPORT/$2" >/dev/null; }
keyboard_pid() { xcrun devicectl device info processes --device "$U" 2>/dev/null | awk '/GroqDictateKeyboard.appex/ {print $1}'; }
end_keyboard() {
    local pid; pid=$(keyboard_pid)
    [ -z "$pid" ] || xcrun devicectl device process signal --device "$U" --pid "$pid" --signal SIGKILL >/dev/null
}
fail() { echo "FAIL: $*"; exit 1; }
wait_for() {  # <pattern> <seconds>
    local deadline=$((SECONDS + $2))
    while [ $SECONDS -lt $deadline ]; do snapshot | grep -E "$1" >/dev/null && return 0; sleep 3; done
    return 1
}
# Brings up the keyboard on Settings' search field, switching to GroqDictate's if another shows.
open_keyboard() {
    ad open com.apple.Preferences --foreground >/dev/null
    local search; search=$(ref '\[search\] "Search"')
    [ -n "$search" ] || { ad scroll up --settle >/dev/null; search=$(ref '\[search\] "Search"'); }
    [ -n "$search" ] || fail "no search field in Settings"
    ad press "$search" --settle >/dev/null
    for _ in 1 2 3; do
        wait_for '"(Ready|Not transcribed|Retry transcription|Undo last dictation|Transcribing.*)"' 6 && return 0
        ad press "$(ref '\[button\] "Next keyboard"')" --settle >/dev/null
    done
    fail "GroqDictate's keyboard didn't come up"
}
# The keyboard's own window is under Settings' search results, so agent-device won't tap its buttons by ref.
tap_in_keyboard() {  # <label>
    local button keyboard
    button=$(ref "\[button\] \"$1\"")
    keyboard=$(ref '\[other\] "Next keyboard"')
    [ -n "$button" ] && [ -n "$keyboard" ] || fail "no \"$1\" button in the keyboard"
    read -r x y < <(python3 -c '
import json, sys
b, k = (json.loads(s)["data"]["node"]["rect"] for s in sys.argv[1:3])
print(round(k["x"] + b["x"] + b["width"] / 2), round(k["y"] + b["y"] + b["height"] / 2))
' "$(ad get attrs "$button" --json)" "$(ad get attrs "$keyboard" --json)")
    ad press "$x" "$y" >/dev/null
}
clear_search() {
    local clear cancel
    clear=$(ref '\[button\] "Clear text"'); [ -z "$clear" ] || ad press "$clear" --settle >/dev/null
    cancel=$(ref '\[button\] "Cancel"'); [ -z "$cancel" ] || ad press "$cancel" --settle >/dev/null
}

[ $# -eq 1 ] && [ -f "$1" ] || { echo "usage: $0 <take.aac>"; exit 2; }
[ "$(saved_takes)" = 0 ] || { echo "refused: the keyboard holds an unsent take"; exit 2; }

work=$(mktemp -d)
xcrun devicectl device pasteboard paste --device "$U" --type public.utf8-plain-text > "$work/clipboard" 2>/dev/null || true
cleanup() {
    clear_search || true
    [ -s "$work/clipboard" ] && xcrun devicectl device pasteboard copy --device "$U" --type public.utf8-plain-text --file "$work/clipboard" >/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

# Ten minutes at the keyboard's 32 kbps is 2.4 MB; raw AAC frames can simply follow each other.
: > "$work/take.aac"
while [ "$(stat -f %z "$work/take.aac")" -lt 2400000 ]; do cat "$1" >> "$work/take.aac"; done
python3 - "$work" <<'PY'
import json, sys
info = {"readings": {"values": [0.0] * 128, "newestAt": 0}, "duration": 0, "offersRetry": True, "stoppedByLeaving": False}
json.dump(info, open(sys.argv[1] + "/take.json", "w"))
json.dump({**info, "transcribing": True}, open(sys.argv[1] + "/ended.json", "w"))
PY
seconds=$(( $(stat -f %z "$work/take.aac") / 4000 ))

# 1. A long saved take is transcribed and inserted when the keyboard opens, by the process that opened.
end_keyboard
put "$work/take.aac" take.aac
put "$work/take.json" take.json
open_keyboard
pid=$(keyboard_pid)
wait_for '"Undo last dictation"' 120 || fail "a ${seconds}-second take wasn't inserted within 2 minutes"
[ "$(keyboard_pid)" = "$pid" ] || fail "iOS ended the keyboard while it transcribed (pid $pid, now $(keyboard_pid))"
[ "$(saved_takes)" = 0 ] || fail "the take is still saved after it went in"
words=$(ad get text "$(ref '\[search\]')" | wc -w | tr -d ' ')
[ "$words" -ge 100 ] || fail "only $words words went in"
echo "ok: a ${seconds}-second take went in by itself ($words words), keyboard pid $pid throughout"
clear_search

# 2. A take saved mid-transcription (iOS ended the keyboard then) waits for Retry, then goes in on Retry.
end_keyboard
put "$work/take.aac" take.aac
put "$work/ended.json" take.json
open_keyboard
wait_for '"Retry transcription"' 20 || fail "no Retry for a take saved mid-transcription"
sleep 8
snapshot | grep '"Retry transcription"' >/dev/null && [ "$(saved_takes)" = 1 ] || fail "it transcribed the take by itself"
tap_in_keyboard "Retry transcription"
wait_for '"Undo last dictation"' 120 || fail "Retry didn't put the take in"
[ "$(saved_takes)" = 0 ] || fail "the take is still saved after Retry"
echo "ok: a take saved mid-transcription waited 8 s for Retry, then went in"
