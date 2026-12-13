/// A saved API key as Settings shows it: enough to tell which key it is, not enough to use.
public enum SavedKey {
    public static func masked(_ key: String) -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.count > 12 else { return "••••" }
        return "\(key.prefix(4))…\(key.suffix(4))"
    }
}
