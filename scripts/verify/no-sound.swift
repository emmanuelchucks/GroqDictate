import Cocoa

// Silences Desk Mic (A02) as on 10 Dec: the A02's packets are dropped at the Mac's firewall, so
// the bridge keeps running and writes exact zeros. Checks what the installed GroqDictate writes
// to its journal: the notice at the start, Recording once sound arrives, the notice mid-take and
// its gap, and a silent Stop that uploads nothing.
// Usage: no-sound <journal-path> <pf-anchor>

setvbuf(stdout, nil, _IONBF, 0)
let journal = URL(fileURLWithPath: CommandLine.arguments[1])
let anchor = CommandLine.arguments[2]

let source = CGEventSource(stateID: .hidSystemState)
func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
func rightCommand() {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: 54, keyDown: down)!
        event.type = .flagsChanged
        event.flags = down ? CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10) : []
        event.post(tap: .cghidEventTap)
        wait(0.15)
    }
}
func escape() {
    CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true)!.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false)!.post(tap: .cghidEventTap)
    wait(0.8)
}
func pfctl(_ arguments: [String], input: String? = nil) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    process.arguments = ["-n", "/sbin/pfctl", "-q"] + arguments
    let pipe = Pipe()
    process.standardInput = pipe
    process.standardError = FileHandle.nullDevice
    try? process.run()
    if let input { pipe.fileHandleForWriting.write(Data(input.utf8)) }
    try? pipe.fileHandleForWriting.close()
    process.waitUntilExit()
}
/// Both ways: the Mac's heartbeats would otherwise recreate the state that lets the A02's audio past the rules.
func silenceMic() {
    pfctl(["-a", anchor, "-f", "-"], input: """
        block drop out quick proto udp from any to 192.168.2.3 port 47890
        block drop in quick proto udp from 192.168.2.3 port 47890

        """)
    pfctl(["-k", "192.168.2.1", "-k", "192.168.2.3"])
    pfctl(["-k", "192.168.2.3"])
    wait(1.5)
}
func restoreMic() { pfctl(["-a", anchor, "-F", "rules"]) }

func journalSize() -> Int { (try? Data(contentsOf: journal).count) ?? 0 }
func messages(since offset: Int) -> [String] {
    let data = (try? Data(contentsOf: journal)) ?? Data()
    return String(decoding: data.dropFirst(offset), as: UTF8.self).split(separator: "\n").compactMap {
        guard let row = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
              (row["metadata"] as? [String: String])?["install_location"] == "applications"
        else { return nil }
        return row["message"] as? String
    }
}
/// Waits up to `timeout` for a journal line containing `text`; returns it and how long it took.
func waitFor(_ text: String, since offset: Int, timeout: Double, from start: Date = Date()) -> (line: String, after: Double)? {
    while Date().timeIntervalSince(start) < timeout {
        if let line = messages(since: offset).first(where: { $0.contains(text) }) {
            return (line, Date().timeIntervalSince(start))
        }
        wait(0.1)
    }
    return nil
}
func value(_ key: String, in line: String) -> Double? {
    guard let range = line.range(of: "\(key)=") else { return nil }
    return Double(line[range.upperBound...].prefix { $0.isNumber || $0 == "." })
}

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "PASS \(name)" : "FAIL \(name)", detail)
    if !ok { failures += 1 }
}

// 1. A silent mic at the start: the notice at 3 s, naming Desk Mic.
silenceMic()
var offset = journalSize()
let pressed = Date()
rightCommand()
let shown = waitFor("metric=no_sound_shown", since: offset, timeout: 6, from: pressed)
check("the take began", messages(since: offset).contains { $0.contains("idle -> recording") })
check("silent at the start: notice by 3.6 s", shown.map { $0.after <= 3.6 && $0.line.contains("phase=start") } ?? false,
      shown.map { String(format: "after %.1f s: %@", $0.after, $0.line) } ?? "never shown")
check("it names the mic", shown?.line.contains("device=Desk Mic (A02)") ?? false)

// 2. Sound arrives: Recording.
restoreMic()
let live = waitFor("metric=mic_live", since: offset, timeout: 20)
let liveAt = Date()
check("sound arrives: Recording", live != nil, live.map { String(format: "after %.1f s", $0.after) } ?? "no sound in 20 s")

// 3. Sound stops mid-take, then comes back: the notice, and the gap.
wait(2)
offset = journalSize()
silenceMic()
let mid = waitFor("metric=no_sound_shown", since: offset, timeout: 5)
check("silent mid-take: notice", mid?.line.contains("phase=mid") ?? false, mid?.line ?? "never shown")
restoreMic()
let back = waitFor("metric=sound_returned", since: offset, timeout: 20)
check("sound returns mid-take: gap logged", back.flatMap { value("gap_ms", in: $0.line) }.map { $0 >= 1500 } ?? false, back?.line ?? "not logged")
wait(max(2.5, 11 - Date().timeIntervalSince(liveAt)))
escape()
let discarded = messages(since: offset).contains { $0.contains("recording -> discarded") }
check("Esc on a take with sound offers Undo", discarded)
if discarded { escape() }

// 4. Stop on a take that never had sound: nothing uploaded, the notice stays until Esc.
// The bridge fades its last audio out for a moment after packets stop, and the mic's first
// buffer after a restart can carry a few samples left from the take before: a short take,
// cancelled, clears both, as an hour of dead mic did on 10 Dec.
silenceMic()
wait(3)
rightCommand()
wait(1)
escape()
offset = journalSize()
rightCommand()
wait(1.5)
rightCommand()
let stopped = waitFor("workflow finished outcome=no_sound", since: offset, timeout: 3)
wait(0.5)
var lines = messages(since: offset)
check("silent Stop ends no_sound", stopped != nil)
check("silent Stop shows the notice", lines.contains { $0.contains("recording -> error(noSound)") })
check("silent Stop uploads nothing", !lines.contains { $0.contains("groq_attempt_started") || $0.contains("transcription started") })
check("silent Stop logs had_sound=false", lines.contains { $0.contains("audio_capture_quality") && $0.contains("had_sound=false") })
wait(1.5)
check("the notice stays until Esc", !messages(since: offset).contains { $0.contains("error(noSound) -> idle") })
escape()
lines = messages(since: offset)
check("Esc dismisses it", lines.contains { $0.contains("error(noSound) -> idle") })

restoreMic()
exit(failures == 0 ? 0 : 1)
