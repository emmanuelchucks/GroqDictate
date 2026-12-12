import AppKit

// Measures optical alignment on the 1x panel renders (`GroqDictate --qa-render <dir> 1x`), from
// the pixels drawn rather than from view frames, and fails if anything is off by more than half
// a pixel: a symbol against its text's capitals, the status text against the "esc" hint's
// baseline, the timer and part tick against the waveform's centre line, and an error's symbol,
// text and button title against one centre line.
// Usage: swift scripts/verify/panel-alignment.swift <qa-render-dir>

struct Run { var minX, maxX, minY, maxY: Int
    var midY: Double { Double(minY + maxY) / 2 }
    var height: Int { maxY - minY + 1 }
}

struct Pixels {
    let width, height: Int
    let data: [UInt8]
    init(_ url: URL) {
        let image = NSImage(contentsOf: url)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        width = image.width; height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        self.data = data
    }
    func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let i = (y * width + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }
    /// Light ink on the dark panel.
    func ink(_ x: Int, _ y: Int) -> Bool { let (r, g, b) = rgb(x, y); return max(r, g, b) > 80 }
    func ember(_ x: Int, _ y: Int) -> Bool { let (r, _, b) = rgb(x, y); return r - b > 60 }

    /// Ink grouped into runs of touching columns, top-down rows, within `rows` and `columns`.
    func runs(rows: ClosedRange<Int>, columns: ClosedRange<Int>? = nil, where test: (Int, Int) -> Bool) -> [Run] {
        var result: [Run] = []
        var current: Run?
        for x in columns ?? 0...(width - 1) {
            let ys = rows.filter { test(x, $0) }
            if let top = ys.first, let bottom = ys.last {
                if var run = current, run.maxX == x - 1 {
                    run.maxX = x; run.minY = min(run.minY, top); run.maxY = max(run.maxY, bottom); current = run
                } else {
                    if let run = current { result.append(run) }
                    current = Run(minX: x, maxX: x, minY: top, maxY: bottom)
                }
            }
        }
        if let run = current { result.append(run) }
        return result
    }
}

/// The row most of a text's glyphs end on.
func baseline(_ runs: [Run]) -> Int {
    Dictionary(grouping: runs, by: \.maxY).max { $0.value.count < $1.value.count }!.key
}

func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

var failures = 0
func expect(_ file: String, _ what: String, _ a: Double, _ b: Double) {
    let ok = abs(a - b) <= 0.5
    if !ok { failures += 1 }
    print("\(ok ? "ok  " : "FAIL") \(file): \(what) \(a) vs \(b)")
}

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let compactWithSymbol = ["s01n_panel_no_sound_start", "s01m_panel_no_sound_mid", "s01l_panel_no_sound_long_name",
                         "s04_panel_copied", "s05_panel_copied_autopaste_blocked", "s06n_panel_no_sound_stopped"]
let compact = compactWithSymbol + ["s02_panel_recording", "s02b_panel_recording_parts", "s03_panel_transcribing", "s04n_panel_no_speech"]
let errors = ["s06_panel_error_retry", "s07_panel_error_settings"]

for name in compact {
    let pixels = Pixels(dir.appendingPathComponent(name + ".png"))
    let bottom = pixels.runs(rows: 52...82, where: pixels.ink)
    let hintStart = pixels.width - 60
    let status = bottom.filter { $0.maxX < hintStart }
    let hint = bottom.filter { $0.minX >= hintStart }
    if compactWithSymbol.contains(name) {
        expect(name, "symbol centre vs capitals' centre", status[0].midY, status[1].midY)
    }
    if !hint.isEmpty {
        expect(name, "status baseline vs esc baseline", Double(baseline(Array(status.dropFirst(compactWithSymbol.contains(name) ? 1 : 0)))), Double(baseline(hint)))
    }

    let top = pixels.runs(rows: 5...52, where: pixels.ink)
    var digits: [Run] = []
    for run in top {
        guard run.height >= 12, digits.last.map({ run.minX - $0.maxX < 9 }) ?? true else { break }
        digits.append(run)
    }
    let rest = pixels.runs(rows: 5...52) { x, y in let (r, g, b) = pixels.rgb(x, y); return max(r, g, b) > 40 }
        .filter { $0.minX > digits.last!.maxX }
    let embers = rest.filter { run in (run.minX...run.maxX).contains { x in (run.minY...run.maxY).contains { pixels.ember(x, $0) } } }
    let wave = embers.isEmpty ? rest : embers
    let tick = rest.filter { $0.maxX < wave[0].minX }
    let waveMid = median(wave.map(\.midY))
    expect(name, "timer digits' centre vs waveform centre", median(digits.filter { $0.height >= 18 }.map(\.midY)), waveMid)
    for run in tick {
        expect(name, "part tick x\(run.minX) centre vs waveform centre", run.midY, waveMid)
    }
}

for name in errors {
    let pixels = Pixels(dir.appendingPathComponent(name + ".png"))
    let runs = pixels.runs(rows: 10...76, where: pixels.ink)
    let button = runs.first { $0.maxX - $0.minX > 40 }!
    let title = pixels.runs(rows: button.minY...button.maxY, columns: (button.minX + 6)...(button.maxX - 6)) { x, y in
        let (r, g, b) = pixels.rgb(x, y); return max(r, g, b) < 120
    }
    expect(name, "symbol centre vs capitals' centre", runs[0].midY, runs[1].midY)
    expect(name, "capitals' centre vs button title's", runs[1].midY, title[0].midY)
}

print(failures == 0 ? "panel alignment: all ok" : "panel alignment: \(failures) off")
exit(failures == 0 ? 0 : 1)
