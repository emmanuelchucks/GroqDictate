import Cocoa

// Posts real Right ⌘ (and Esc) events and checks two things for each case: which events get
// past GroqDictate's head-inserted tap (seen by a listen-only tap at the tail) and what
// GroqDictate wrote to its journal.
// Usage: call-assist-right-command <live-pid> <journal-path>

setvbuf(stdout, nil, _IONBF, 0)
let livePID = CommandLine.arguments[1]
let journal = URL(fileURLWithPath: CommandLine.arguments[2])
let sentinel = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/CallAssist/call-active.pid")

var passed: [String] = []
let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
    eventsOfInterest: (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue),
    callback: { _, type, event, _ in
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if code == 54 { passed.append(event.flags.contains(.maskCommand) ? "down" : "up") }
        if code == 53, type == .keyDown { passed.append("esc") }
        return Unmanaged.passUnretained(event)
    }, userInfo: nil)
guard let tap else { print("FAIL: no observer tap (run from an Accessibility-trusted app)"); exit(1) }
CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

let source = CGEventSource(stateID: .hidSystemState)
func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
func rightCommand(down: Bool) {
    let event = CGEvent(keyboardEventSource: source, virtualKey: 54, keyDown: down)!
    event.type = .flagsChanged
    event.flags = down ? CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10) : []
    event.post(tap: .cghidEventTap)
    wait(0.4)
}
func escape() {
    CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true)!.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false)!.post(tap: .cghidEventTap)
    wait(1.0)
}
func setCall(_ live: Bool) {
    if live { try! "\(livePID)\n".write(to: sentinel, atomically: true, encoding: .utf8) }
    else { try? FileManager.default.removeItem(at: sentinel) }
}
func journalSize() -> Int { (try? Data(contentsOf: journal).count) ?? 0 }
func journalMessages(since offset: Int) -> [String] {
    let data = (try? Data(contentsOf: journal)) ?? Data()
    return String(decoding: data.dropFirst(offset), as: UTF8.self).split(separator: "\n").compactMap {
        guard let row = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
              (row["metadata"] as? [String: String])?["install_location"] == "applications"
        else { return nil }
        return row["message"] as? String
    }
}

var failures = 0
func check(_ name: String, passes expected: [String], journal want: [String], not unwanted: [String] = [], _ body: () -> Void) {
    passed = []
    let offset = journalSize()
    body()
    let messages = journalMessages(since: offset)
    var problems: [String] = []
    if passed != expected { problems.append("reached other apps \(passed), expected \(expected)") }
    for line in want where !messages.contains(where: { $0.contains(line) }) { problems.append("journal lacks \"\(line)\"") }
    for line in unwanted where messages.contains(where: { $0.contains(line) }) { problems.append("journal has \"\(line)\"") }
    print(problems.isEmpty ? "PASS \(name)" : "FAIL \(name): \(problems.joined(separator: "; "))")
    for message in messages where message.hasPrefix("right command") || message.hasPrefix("state ") || message.hasPrefix("toggle") {
        print("     \(message)")
    }
    failures += problems.isEmpty ? 0 : 1
}

check("call live: press and release pass through, no dictation",
      passes: ["down", "up"],
      journal: ["right command observed source=event_tap consumed=false reason=call_live"],
      not: ["toggle received"]) {
    setCall(true); rightCommand(down: true); rightCommand(down: false)
}
check("no call: press starts dictation and is consumed; release stays consumed after a call starts; Esc cancels",
      passes: [],
      journal: ["right command observed source=event_tap consumed=true", "idle -> recording", "recording -> idle reason=cancel"]) {
    setCall(false); rightCommand(down: true); setCall(true); rightCommand(down: false); wait(1.0); escape()
}
check("press during a call, call ends while held: release passes through too",
      passes: ["down", "up"],
      journal: ["consumed=false reason=call_live"],
      not: ["toggle received"]) {
    setCall(true); rightCommand(down: true); setCall(false); rightCommand(down: false)
}
setCall(false)
exit(failures == 0 ? 0 : 1)
