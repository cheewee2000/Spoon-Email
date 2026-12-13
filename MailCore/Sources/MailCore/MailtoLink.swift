import Foundation

/// A `mailto:` URL, taken apart (RFC 6068).
///
/// Being the system's default mail app means every `mailto:` link anywhere on
/// the device arrives here, written by whoever authored it — so this is
/// forgiving: recipients may be in the path, in a `to` query item, or both;
/// header names arrive in any case; and `body` is honoured, which the app's
/// first pass at this dropped on the floor.
public struct MailtoLink: Equatable, Sendable {
    public var to: String
    public var cc: String
    public var bcc: String
    public var subject: String
    public var body: String

    public init(to: String = "", cc: String = "", bcc: String = "",
                subject: String = "", body: String = "") {
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
    }

    public static func parse(_ url: URL) -> MailtoLink? {
        guard url.scheme?.lowercased() == "mailto" else { return nil }
        // `URLComponents` puts everything after "mailto:" in `path`, and the
        // query separately. A link with no recipients at all ("mailto:") is
        // still valid — it means "open a blank message".
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        func field(_ name: String) -> String {
            // Repeats are legal and additive: ?cc=a@b.com&cc=c@d.com.
            items
                .filter { $0.name.lowercased() == name }
                .compactMap { $0.value }
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
        }

        let pathRecipients = (components?.path ?? url.path)
            .removingPercentEncoding ?? components?.path ?? ""
        let queryRecipients = field("to")
        let to = [pathRecipients, queryRecipients]
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: ", ")

        return MailtoLink(to: normalise(to),
                          cc: normalise(field("cc")),
                          bcc: normalise(field("bcc")),
                          subject: field("subject"),
                          body: field("body"))
    }

    /// Tidies an address list into the one-per-comma form the composer's
    /// fields expect, dropping the empties a trailing comma leaves behind.
    private static func normalise(_ list: String) -> String {
        AddressList.split(list)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}
