import Foundation

/// How long each surface shows a take's moments, the same on Mac, iPhone and keyboard.
public enum TakeTiming {
    /// Cancel on a take at least this long offers Undo; a shorter one is dropped at once.
    public static let undoableAfter: TimeInterval = 10
    public static let undoWindow: TimeInterval = 5
    /// How long Copied or Inserted shows before the phone settles to Ready.
    public static let resultShownOnPhone: TimeInterval = 2
    /// Shorter on the Mac, whose panel sits over the app being typed into.
    public static let resultShownOnMac: TimeInterval = 1.2
}

/// "Starting…" only when the mic is slow to open. Each surface shows it
/// `grace` after the start if the mic isn't live yet; a mic live before then
/// goes straight to Recording, and once Starting shows it stays
/// `minimumShown`, so it never flashes.
public enum StartingCue {
    public static let grace: TimeInterval = 0.3
    public static let minimumShown: TimeInterval = 0.5

    /// How much longer Starting stays once the mic is live, given how long it has
    /// been on screen (nil: it never showed).
    public static func holdAfterLive(shownFor: TimeInterval?) -> TimeInterval {
        guard let shownFor else { return 0 }
        return max(0, minimumShown - shownFor)
    }
}
