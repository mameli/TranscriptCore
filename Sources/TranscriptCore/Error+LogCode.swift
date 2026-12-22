import Foundation

extension Error {
    /// What a log may say of an error without quoting it: e.g. `"NSCocoaErrorDomain 260"`.
    /// Error descriptions can contain file names, hosts, or paths, so logs meant for public
    /// bug reports should emit this code instead.
    public var logCode: String {
        let error = self as NSError
        return "\(error.domain) \(error.code)"
    }
}

public enum LogRedaction {
    /// Masks URLs and common macOS paths so a log file can be attached to a public issue.
    public static func redact(_ logs: String) -> String {
        logs.replacing(/https?:\/\/[^\s"'<>)]+/, with: "<address>")
            .replacing(/file:\/\/[^\s"'<>)]*/, with: "<path>")
            .replacing(/\/(?:Users|Volumes|private|var|tmp|Library)\/[^\n]*/, with: "<path>")
    }
}
