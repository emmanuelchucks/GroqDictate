import AppKit
import ApplicationServices
import CoreAudio

// Opens GroqDictate's Settings and checks, through CoreAudio's per-process state (what the
// menu bar's mic indicator follows), that GroqDictate runs mic input only while Test is on:
// not when Settings opens, yes after Test, no after Stop, no after Test then closing the window.
// Usage: settings-mic <groqdictate-pid>

setvbuf(stdout, nil, _IONBF, 0)
let pid = pid_t(CommandLine.arguments[1])!
func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
}

/// Bundle ids of the processes whose mic input is running now.
func micUsers() -> [pid_t: String] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
    var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects)
    var users: [pid_t: String] = [:]
    for object in objects where property(object, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1 {
        let processID = property(object, kAudioProcessPropertyPID, pid_t(0)) ?? -1
        let bundle = property(object, kAudioProcessPropertyBundleID, "" as CFString).map { $0 as String } ?? "?"
        users[processID] = bundle
    }
    return users
}

let app = AXUIElementCreateApplication(pid)
func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func settingsWindow() -> AXUIElement? {
    (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first {
        (attribute($0, kAXTitleAttribute) as? String) == "GroqDictate Settings"
    }
}
func button(_ title: String, in element: AXUIElement) -> AXUIElement? {
    if (attribute(element, kAXRoleAttribute) as? String) == kAXButtonRole,
       (attribute(element, kAXTitleAttribute) as? String) == title || (attribute(element, kAXDescriptionAttribute) as? String) == title {
        return element
    }
    for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
        if let found = button(title, in: child) { return found }
    }
    return nil
}

var failures = 0
func check(_ name: String, micOn expected: Bool) {
    let users = micUsers()
    let on = users[pid] != nil
    print("\(on == expected ? "PASS" : "FAIL") \(name): GroqDictate mic \(on ? "on" : "off") (mic in use by: \(users.isEmpty ? "nobody" : users.values.sorted().joined(separator: ", ")))")
    failures += on == expected ? 0 : 1
}
func press(_ title: String) -> Bool {
    guard let window = settingsWindow(), let target = button(title, in: window) else {
        print("FAIL no \"\(title)\" button in Settings"); failures += 1; return false
    }
    return AXUIElementPerformAction(target, kAXPressAction as CFString) == .success
}
func closeSettings() {
    if let window = settingsWindow(), let close = attribute(window, kAXCloseButtonAttribute) {
        AXUIElementPerformAction(close as! AXUIElement, kAXPressAction as CFString)
    }
    wait(1.0)
}

guard AXIsProcessTrusted() else { print("FAIL: not Accessibility-trusted (run from Ghostty)"); exit(1) }
check("before Settings", micOn: false)
NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/GroqDictate.app"))  // reopen shows Settings when idle
for _ in 0..<20 where settingsWindow() == nil { wait(0.25) }
guard settingsWindow() != nil else { print("FAIL: Settings did not open"); exit(1) }
wait(2.0)
check("Settings open", micOn: false)
if press("Test") {
    wait(1.5)
    check("after Test", micOn: true)
    if press("Stop") { wait(1.0); check("after Stop", micOn: false) }
    if press("Test") { wait(1.0); closeSettings(); check("Test then close", micOn: false) }
}
closeSettings()
print(settingsWindow() == nil ? "Settings closed" : "FAIL: Settings still open")
exit(failures == 0 && settingsWindow() == nil ? 0 : 1)
