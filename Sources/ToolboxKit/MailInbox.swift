import Foundation

/// What the Mail tile reads from Apple Mail: each enabled account's inbox with
/// its unread count and newest unread messages. Decoded from the JSON that
/// `MailInbox.script` prints.
public struct MailSnapshot: Codable, Equatable, Sendable {
    public struct Account: Codable, Equatable, Sendable {
        public var name: String
        public var email: String
        public var server: String
        public var unread: Int
        public var messages: [Message]

        public init(name: String, email: String, server: String, unread: Int, messages: [Message]) {
            self.name = name
            self.email = email
            self.server = server
            self.unread = unread
            self.messages = messages
        }
    }

    public struct Message: Codable, Equatable, Sendable {
        /// The RFC 822 Message-ID, without angle brackets.
        public var id: String
        public var sender: String
        public var subject: String
        /// Seconds since 1970.
        public var received: Double
        public var read: Bool

        public init(id: String, sender: String, subject: String, received: Double, read: Bool = false) {
            self.id = id
            self.sender = sender
            self.subject = subject
            self.received = received
            self.read = read
        }
    }

    public var accounts: [Account]

    public init(accounts: [Account]) { self.accounts = accounts }

    public var unreadTotal: Int { accounts.reduce(0) { $0 + max(0, $1.unread) } }
}

/// One inbox message as the tile shows it.
public struct MailRow: Identifiable, Equatable, Sendable {
    public var id: String { "\(accountIndex):\(messageID)" }
    public let messageID: String
    public let sender: String
    public let subject: String
    public let received: Date
    public let unread: Bool
    /// Position of the account in the snapshot, for a stable colour.
    public let accountIndex: Int
    public let accountEmail: String
    public let link: URL?
}

public enum MailFailure: Error, Equatable, Sendable {
    /// The user has not allowed (or has refused) Apple Events to Mail.
    case notAuthorized
    case other(String)
}

public enum MailInbox {
    /// Messages fetched per account. The tile shows fewer; this bounds the
    /// Apple Events sent to Mail on every refresh.
    public static let perAccountLimit = 15

    /// JavaScript for Automation run with `osascript -l JavaScript`. Dates of
    /// every inbox message come back in one Apple Event; only the newest few
    /// are then read in full, so a big inbox stays cheap.
    public static let script = """
    function run() {
      const Mail = Application('Mail');
      const limit = \(perAccountLimit);
      const out = { accounts: [] };
      for (const a of Mail.accounts()) {
        try {
          if (!a.enabled()) continue;
          const box = a.mailboxes.byName('INBOX');
          const unread = box.unreadCount();
          const emails = a.emailAddresses();
          let server = '';
          try { server = a.serverName() || ''; } catch (e) {}
          const acc = { name: a.name(), email: emails.length ? emails[0] : '', server: server, unread: unread, messages: [] };
          const msgs = box.messages;
          const order = msgs.dateReceived()
            .map((d, i) => [d.getTime(), i])
            .sort((x, y) => y[0] - x[0])
            .slice(0, limit);
          for (const [t, i] of order) {
            const m = msgs[i];
            acc.messages.push({ id: m.messageId() || '', sender: m.sender() || '', subject: m.subject() || '', received: t / 1000, read: m.readStatus() });
          }
          out.accounts.push(acc);
        } catch (e) {}
      }
      return JSON.stringify(out);
    }
    """

    public static func decode(_ output: String) -> MailSnapshot? {
        guard let data = output.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MailSnapshot.self, from: data)
    }

    /// Classifies `osascript`'s stderr. -1743 is errAEEventNotPermitted.
    public static func failure(fromStderr stderr: String) -> MailFailure {
        if stderr.contains("-1743") || stderr.localizedCaseInsensitiveContains("not authorized") {
            return .notAuthorized
        }
        let line = stderr.split(separator: "\n").first.map(String.init) ?? ""
        return .other(line.isEmpty ? "Could not read Apple Mail" : line)
    }

    /// Every account's newest inbox messages, newest first.
    public static func rows(_ snapshot: MailSnapshot) -> [MailRow] {
        snapshot.accounts.enumerated().flatMap { index, account in
            account.messages.map { m in
                MailRow(messageID: m.id,
                        sender: displayName(m.sender),
                        subject: m.subject.isEmpty ? "(No subject)" : m.subject,
                        received: Date(timeIntervalSince1970: m.received),
                        unread: !m.read,
                        accountIndex: index,
                        accountEmail: account.email,
                        link: link(messageID: m.id, account: account))
            }
        }
        .sorted { $0.received > $1.received }
    }

    /// "Jane Doe <jane@x.com>" → "Jane Doe"; a bare address stays as is.
    public static func displayName(_ sender: String) -> String {
        let trimmed = sender.trimmingCharacters(in: .whitespaces)
        guard let lt = trimmed.firstIndex(of: "<") else { return trimmed }
        let name = trimmed[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        if !name.isEmpty { return name }
        return trimmed[trimmed.index(after: lt)...].trimmingCharacters(in: CharacterSet(charactersIn: "> "))
    }

    /// Google accounts open the message in Gmail on the web, in the right
    /// account; anything else opens it in Apple Mail.
    public static func link(messageID: String, account: MailSnapshot.Account) -> URL? {
        let id = messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        guard !id.isEmpty else { return nil }
        // Keep only unreserved characters so "+", "/", "=" and "@" survive in a path or fragment.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        if isGoogle(account), !account.email.isEmpty,
           let user = account.email.addingPercentEncoding(withAllowedCharacters: unreserved) {
            // `authuser` picks the signed-in account; an address in the /u/ path gives a 404.
            return URL(string: "https://mail.google.com/mail/?authuser=\(user)#search/rfc822msgid%3A\(encoded)")
        }
        return URL(string: "message://%3C\(encoded)%3E")
    }

    static func isGoogle(_ account: MailSnapshot.Account) -> Bool {
        let server = account.server.lowercased()
        let email = account.email.lowercased()
        return server.contains("gmail") || server.contains("google")
            || email.hasSuffix("@gmail.com") || email.hasSuffix("@googlemail.com")
    }
}
