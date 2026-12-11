import Foundation

/// Whisper writes stock phrases over stretches with no speech. A segment is
/// a candidate only when its whole text is made of these phrases; it is
/// removed only when the audio under it has no speech (`SpeechCheck`).
public enum PhantomPhrases {
    public static let list: [String] = [
        "thank you",
        "thank you so much",
        "thank you for watching",
        "thanks for watching",
        "thank you for listening",
        "please subscribe",
        "subtitles by the amara org community",
        "i hope you enjoyed this video",
        "so we're going to go ahead and do that",
        "i'm going to go ahead and do that",
        "i'm not sure",
    ]

    /// Single words and short fillers Whisper writes over long pauses (e.g.
    /// "um um um", "you you you", "Silence.", "So.", or "Thank you so").
    /// Unlike `list`, these are never stripped from the edge of a resent clip
    /// and never trigger a resend when real short voice is underneath them —
    /// they are removed only when `SpeechCheck` hears zero speech.
    public static let pauseFillers: [String] = [
        "um",
        "uh",
        "hmm",
        "so",
        "you",
        "silence",
        "thank",
        "thanks",
        "all right",
        "alright",
    ]

    private static let phrases: [[String]] = list.map { $0.split(separator: " ").map(String.init) }
    private static let fillerPhrases: [[String]] = (list + pauseFillers).map { $0.split(separator: " ").map(String.init) }

    /// True when the text is nothing but listed phrases (any number, in any
    /// order) or nothing but punctuation.
    public static func matchesWhole(_ text: String) -> Bool {
        matches(text, using: phrases)
    }

    /// True when the text is nothing but listed phantom phrases and/or pause
    /// fillers (e.g. "um", "uh um um", "Thank you so", "you you you", "Silence.").
    public static func matchesPauseFiller(_ text: String) -> Bool {
        let words = normalizedWords(text)
        guard !words.isEmpty else { return false }
        return matches(words: words, using: fillerPhrases)
    }

    private static func matches(_ text: String, using vocabulary: [[String]]) -> Bool {
        let words = normalizedWords(text)
        guard !words.isEmpty else { return true }
        return matches(words: words, using: vocabulary)
    }

    private static func matches(words: [String], using vocabulary: [[String]]) -> Bool {
        var covered = [Bool](repeating: false, count: words.count + 1)
        covered[0] = true
        for i in 0..<words.count where covered[i] {
            for phrase in vocabulary where i + phrase.count <= words.count
                && Array(words[i..<(i + phrase.count)]) == phrase {
                covered[i + phrase.count] = true
            }
        }
        return covered[words.count]
    }

    /// The text without listed phrases standing as sentences of their own at
    /// its start or end, so a second request's answer doesn't bring a phantom
    /// back with the user's words. "Thank you for the fix." stays.
    public static func trimmed(_ text: String) -> String {
        var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let endsSentence = { (token: String) in token.last.map { ".!?".contains($0) } ?? false }
        func isPhrase(_ chunk: ArraySlice<String>) -> Bool {
            let words = chunk.flatMap { normalizedWords($0) }
            return words.isEmpty || phrases.contains(words)
        }
        func lengthAtEnd() -> Int? {
            (1...min(6, tokens.count)).reversed().first { count in
                isPhrase(tokens.suffix(count)) && (count == tokens.count || endsSentence(tokens[tokens.count - count - 1]))
            }
        }
        func lengthAtStart() -> Int? {
            (1...min(6, tokens.count)).reversed().first { count in
                isPhrase(tokens.prefix(count)) && (count == tokens.count || endsSentence(tokens[count - 1]))
            }
        }
        while !tokens.isEmpty, let count = lengthAtEnd() { tokens.removeLast(count) }
        while !tokens.isEmpty, let count = lengthAtStart() { tokens.removeFirst(count) }
        return tokens.joined(separator: " ")
    }

    /// Lowercased words without punctuation. Whisper's misspelt "thank"
    /// (Tthank, T'hank, Tchank, Ttank, Thhank) reads as "thank", and elongated
    /// fillers (umm, uhh, hmmm) collapse to their base word.
    public static func normalizedWords(_ text: String) -> [String] {
        let lowered = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let spaced = String(lowered.map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " })
        return spaced.split(separator: " ").map { word in
            let trimmed = String(word).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if trimmed.range(of: "^t+'?(?:t|ch?|h+)ank$", options: .regularExpression) != nil {
                return "thank"
            }
            if trimmed.range(of: "^u+m+$", options: .regularExpression) != nil {
                return "um"
            }
            if trimmed.range(of: "^u+h+$", options: .regularExpression) != nil {
                return "uh"
            }
            if trimmed.range(of: "^h+m+$", options: .regularExpression) != nil {
                return "hmm"
            }
            return trimmed
        }.filter { !$0.isEmpty }
    }
}

public enum TranscriptCleanup {
    /// Indexes of segments whose whole text is phantom phrases, or repeats
    /// the prompt: on silence Whisper can return the prompt itself
    /// (github.com/openai/whisper/discussions/1606). Text that short could be
    /// a real reply, so only 20 characters or more count as an echo.
    public static func candidates(in segments: [TranscriptSegment], prompt: String = "") -> [Int] {
        segments.indices.filter { index in
            let text = segments[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !segments[index].text.isEmpty
                && (PhantomPhrases.matchesWhole(text) || (text.count >= 20 && prompt.contains(text)))
        }
    }

    /// Indexes of segments whose whole text is pause fillers (or mixes of
    /// phantom phrases and fillers) that aren't already stock phantom phrases.
    public static func fillerCandidates(in segments: [TranscriptSegment], prompt: String = "") -> [Int] {
        let stock = Set(candidates(in: segments, prompt: prompt))
        return segments.indices.filter { index in
            guard !stock.contains(index) else { return false }
            let text = segments[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty && PhantomPhrases.matchesPauseFiller(text)
        }
    }

    public static let fewWordsMinimumSeconds = 2.0
    public static let fewWordsPerSecond = 1.5
    public static let timingMargin = 0.5
    public static let maximumResends = 5

    public static func hasFewWords(_ segment: TranscriptSegment, voicedSeconds: Double) -> Bool {
        voicedSeconds >= fewWordsMinimumSeconds && Double(wordCount(segment.text)) < voicedSeconds * fewWordsPerSecond
    }

    public static func filling(gapsIn segments: [TranscriptSegment], duration: Double) -> [TranscriptSegment] {
        var filled: [TranscriptSegment] = []
        var covered = 0.0
        for segment in segments + [TranscriptSegment(start: duration, end: duration, text: "")] {
            if segment.start - covered >= fewWordsMinimumSeconds {
                filled.append(TranscriptSegment(start: covered, end: segment.start, text: ""))
            }
            filled.append(segment)
            covered = max(covered, segment.end)
        }
        return Array(filled.dropLast())
    }

    public static func wordCount(_ text: String) -> Int {
        PhantomPhrases.normalizedWords(text).count
    }

    public static func text(of segments: [TranscriptSegment], removing removed: Set<Int>) -> String {
        segments.indices
            .filter { !removed.contains($0) }
            .map { segments[$0].text }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func cleaned(
        _ transcript: GroqTranscript,
        prompt: String = "",
        voicedSeconds: ([ClosedRange<Double>]) async -> [Double]?,
        retranscribe: @escaping @Sendable (ClosedRange<Double>) async -> String? = { _ in nil }
    ) async -> String {
        var segments = filling(gapsIn: transcript.segments, duration: transcript.duration)
        guard text(of: segments, removing: []) == transcript.text else { return transcript.text }
        let removable = Set(candidates(in: segments, prompt: prompt))
        let fillers = Set(fillerCandidates(in: segments, prompt: prompt))
        let silenceRemovable = removable.union(fillers)
        let checked = segments.indices.filter { index in
            let segment = segments[index]
            return silenceRemovable.contains(index) || hasFewWords(segment, voicedSeconds: segment.end - segment.start)
        }
        guard !checked.isEmpty else { return transcript.text }
        let ranges = checked.map { index in
            let margin = removable.contains(index) ? timingMargin : 0
            return (segments[index].start - margin)...(max(segments[index].start, segments[index].end) + margin)
        }
        guard let voice = await voicedSeconds(ranges), voice.count == checked.count else { return transcript.text }
        var removed = Set(zip(checked, voice).filter { silenceRemovable.contains($0.0) && $0.1 == 0 }.map(\.0))
        let resend = zip(checked, voice).filter { index, seconds in
            removable.contains(index) ? seconds > 0 : hasFewWords(segments[index], voicedSeconds: seconds)
        }
        let voiceUnder = Dictionary(uniqueKeysWithValues: resend)
        func voiceIn(_ run: ClosedRange<Int>) -> Double {
            run.reduce(0.0) { total, index in total + (voiceUnder[index] ?? 0.0) }
        }
        let byVoice = runs(of: resend.map(\.0)).sorted { voiceIn($0) > voiceIn($1) }
        let chosen = byVoice.prefix(maximumResends).sorted { $0.lowerBound < $1.lowerBound }
        // The stretches go to Groq together; their answers are applied in order.
        let stretches = chosen.map { stretch(of: $0, in: segments) }
        let answers = await withTaskGroup(of: (Int, String?).self) { group in
            for (index, range) in stretches.enumerated() {
                group.addTask { (index, await retranscribe(range)) }
            }
            var answers = [String?](repeating: nil, count: stretches.count)
            for await (index, answer) in group { answers[index] = answer }
            return answers
        }
        var replaced = false
        for (run, answer) in zip(chosen, answers) {
            let kept = segments.indices.filter { !removed.contains($0) }
            let before = kept.filter { $0 < run.lowerBound }.map { segments[$0].text }.joined()
            let after = kept.filter { $0 > run.upperBound }.map { segments[$0].text }.joined()
            let answer = answer ?? ""
            let words = PhantomPhrases.trimmed(trimmingRepeats(of: answer, before: before, after: after))
            let userWords = run.filter { !removable.contains($0) }.map { wordCount(segments[$0].text) }.reduce(0, +)
            guard !PhantomPhrases.matchesWhole(words), wordCount(words) > userWords else { continue }
            let first = segments[run.lowerBound]
            segments[run.lowerBound] = TranscriptSegment(start: first.start, end: first.end, text: " " + words)
            removed.formUnion(run.dropFirst())
            replaced = true
        }
        return removed.isEmpty && !replaced ? transcript.text : text(of: segments, removing: removed)
    }

    public static func runs(of indexes: [Int]) -> [ClosedRange<Int>] {
        var runs: [ClosedRange<Int>] = []
        for index in indexes {
            if let last = runs.last, last.upperBound + 1 == index {
                runs[runs.count - 1] = last.lowerBound...index
            } else {
                runs.append(index...index)
            }
        }
        return runs
    }

    public static func stretch(of run: ClosedRange<Int>, in segments: [TranscriptSegment]) -> ClosedRange<Double> {
        let first = segments[run.lowerBound], last = segments[run.upperBound]
        let previous = segments[..<run.lowerBound].last { !$0.text.isEmpty }
        let next = segments[(run.upperBound + 1)...].first { !$0.text.isEmpty }
        let lower = max(0, first.start - timingMargin, previous?.end ?? 0)
        let upper = min(last.end + timingMargin, next?.start ?? .infinity)
        return lower...max(upper, lower + 1)
    }

    public static func trimmingRepeats(of answer: String, before: String, after: String) -> String {
        var words = answer.split(whereSeparator: \.isWhitespace).map(String.init)
        var tokenWords = words.map(PhantomPhrases.normalizedWords)
        let previous = PhantomPhrases.normalizedWords(before), next = PhantomPhrases.normalizedWords(after)
        if !words.isEmpty, let count = (1...words.count).reversed().first(where: { count in
            let flat = tokenWords.prefix(count).flatMap { $0 }
            return !flat.isEmpty && flat.count <= previous.count && flat == Array(previous.suffix(flat.count))
        }) {
            words.removeFirst(count)
            tokenWords.removeFirst(count)
        }
        if !words.isEmpty, let count = (1...words.count).reversed().first(where: { count in
            let flat = tokenWords.suffix(count).flatMap { $0 }
            return !flat.isEmpty && flat.count <= next.count && flat == Array(next.prefix(flat.count))
        }) {
            words.removeLast(count)
        }
        return words.joined(separator: " ")
    }
}

/// The user's spelling fixes, one line per name: `Right: wrong, wrong`, or a
/// name alone. Each wrong form is replaced as a whole word or phrase, ignoring
/// case. Every name, with or without wrong forms, is Gemini's vocabulary.
public struct SpellingFixes {
    public static let maximumCharacters = 2000

    public private(set) var fixes: [String: String] = [:]
    public private(set) var names: [String] = []
    private var pattern: NSRegularExpression?

    public init(_ setting: String) {
        for line in setting.split(whereSeparator: \.isNewline) {
            let colon = line.firstIndex(of: ":") ?? line.endIndex
            let right = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !right.isEmpty else { continue }
            if !names.contains(right) { names.append(right) }
            guard colon < line.endIndex else { continue }
            for wrong in line[line.index(after: colon)...].split(separator: ",") {
                let key = Self.key(String(wrong))
                if !key.isEmpty { fixes[key] = right }
            }
        }
        let alternatives = fixes.keys.sorted { $0.count > $1.count }.map { key in
            key.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
        }
        guard !alternatives.isEmpty else { return }
        pattern = try? NSRegularExpression(
            pattern: "(?<![\\p{L}\\p{N}])(?:" + alternatives.joined(separator: "|") + ")(?![\\p{L}\\p{N}])",
            options: [.caseInsensitive]
        )
    }

    public func apply(to text: String) -> String {
        guard let pattern else { return text }
        let source = text as NSString
        var result = ""
        var last = 0
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: last, length: match.range.location - last))
            let found = source.substring(with: match.range)
            result += fixes[Self.key(found)] ?? found
            last = match.range.location + match.range.length
        }
        return result + source.substring(from: last)
    }

    private static func key(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
