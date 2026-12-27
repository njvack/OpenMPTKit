import Clibopenmpt

/// The libopenmpt this package is built from, for an app's credits. Its
/// license requires apps to include the text in `license`.
public enum LibOpenMPT {
    /// Such as "0.8.10".
    public static let version = string("library_version")
    /// Everyone who contributed, one paragraph per group.
    public static let credits = string("credits")
    /// The BSD license, with its copyright notice.
    public static let license = string("license")
    public static let websiteURL = string("url")

    private static func string(_ key: String) -> String {
        guard let raw = openmpt_get_string(key) else {
            return ""
        }
        defer { openmpt_free_string(raw) }
        return String(cString: raw)
    }
}
