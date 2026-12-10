import AppKit
import ApplicationServices
import CoreAudio

// Opens GroqDictate's Settings and checks that the menu bar's orange mic-in-use dot shows only
// while Test is on: not when Settings opens, yes after Test, no after Stop, no after Test then
// closing the window. The dot is read off a screen capture (the Mac's cua-driver, which has
// Screen Recording); CoreAudio's per-process input flag is printed beside it but not trusted,
// since it reads "off" for a process recording through the Desk Mic aggregate.
// Usage: settings-mic <groqdictate-pid> <dir for menu bar crops>

setvbuf(stdout, nil, _IONBF, 0)
let pid = pid_t(CommandLine.arguments[1])!
let cropDir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let cuaDriver = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/cua-driver")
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

/// Orange pixels in the right half of the menu bar, where macOS draws the mic dot; saves the strip.
func micDotPixels(_ name: String) -> Int? {
    let shot = cropDir.appendingPathComponent("screen.png")
    let task = Process()
    task.executableURL = cuaDriver
    task.arguments = ["call", "get_desktop_state", "{\"max_image_dimension\":0,\"screenshot_out_file\":\"\(shot.path)\"}"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    task.waitUntilExit()
    guard let image = NSImage(contentsOf: shot)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let scale = image.width / Int(NSScreen.screens.first?.frame.width ?? CGFloat(image.width))
    guard let strip = image.cropping(to: CGRect(x: image.width / 2, y: 0, width: image.width / 2, height: 24 * max(1, scale))) else { return nil }
    let rep = NSBitmapImageRep(cgImage: strip)
    try? rep.representation(using: .png, properties: [:])?.write(to: cropDir.appendingPathComponent("\(name).png"))
    try? FileManager.default.removeItem(at: shot)
    var count = 0
    for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        if c.redComponent > 0.85, c.greenComponent > 0.4, c.greenComponent < 0.78, c.blueComponent < 0.3 { count += 1 }
    } }
    return count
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
var step = 0
func check(_ name: String, micOn expected: Bool) {
    wait(1.5)  // the dot fades in and out
    step += 1
    let users = micUsers()
    guard let dot = micDotPixels("\(step)-\(name.replacingOccurrences(of: " ", with: "-"))") else {
        print("FAIL \(name): no screen capture from \(cuaDriver.path)"); failures += 1; return
    }
    let on = dot >= 6
    print("\(on == expected ? "PASS" : "FAIL") \(name): mic dot \(on ? "on" : "off") (\(dot) orange px; CoreAudio input running: \(users.isEmpty ? "nobody" : users.values.sorted().joined(separator: ", ")))")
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
wait(1.0)
check("Settings open", micOn: false)
if press("Test") {
    check("after Test", micOn: true)
    if press("Stop") { check("after Stop", micOn: false) }
    if press("Test") { wait(1.0); closeSettings(); check("Test then close", micOn: false) }
}
closeSettings()
print(settingsWindow() == nil ? "Settings closed" : "FAIL: Settings still open")
exit(failures == 0 && settingsWindow() == nil ? 0 : 1)
