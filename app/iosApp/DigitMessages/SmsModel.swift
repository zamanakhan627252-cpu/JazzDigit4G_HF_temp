import Foundation

/// One SIM slot as reported by the Digit (`SMS SIMS`).
///
/// `st` is the voice registration state from `mozMobileConnection.voice.state`
/// (e.g. `registered`, `notSearching`); `icc` is the ICCID, which is how a
/// received message is tied back to the slot that received it.
struct SmsSim: Codable, Identifiable, Equatable {
    let sid: Int
    let icc: String?
    let num: String?
    let op: String?
    let st: String?

    var id: Int { sid }

    /// 1-based label used in the UI (the Digit reports 0-based slots).
    var name: String { "SIM \(sid + 1)" }

    var registered: Bool {
        guard let st = st?.lowercased() else { return false }
        return st.contains("registered") || st.contains("ready")
    }

    /// "SIM 1 · Zong" when the operator is known, else "SIM 1".
    var short: String {
        if let op = op, !op.isEmpty { return "\(name) · \(op)" }
        return name
    }

    var subtitle: String {
        var bits: [String] = []
        if let op = op, !op.isEmpty { bits.append(op) }
        if !registered { bits.append("not registered") }
        if let num = num, !num.isEmpty { bits.append(num) }
        return bits.joined(separator: " · ")
    }
}

/// One SMS record from `mozMobileMessage`.
///
/// `type` is 1 for received and 2 for sent; `sid`/`icc` say which SIM slot the
/// message belongs to, so the UI can show the receiving SIM on every bubble.
struct SmsMessage: Codable, Identifiable, Equatable {
    var id: Int
    var thread: Int?
    var from: String?
    var to: String?
    var body: String?
    var ts: Double?
    var type: Int?
    var read: Bool?
    var sid: Int?
    var icc: String?
    var delivery: String?

    var incoming: Bool { (type ?? 1) == 1 }
    var text: String { body ?? "" }

    /// The other party: sender for received, recipient for sent.
    var address: String { incoming ? (from ?? "") : (to ?? "") }

    var date: Date { Date(timeIntervalSince1970: (ts ?? 0) / 1000) }

    var threadKey: Int { thread ?? id }
}

/// Envelope for every `SMS {json}` frame the Digit sends back.
struct SmsEnvelope: Codable {
    let t: String
    let sims: [SmsSim]?
    let msgs: [SmsMessage]?
    let msg: SmsMessage?
    let ok: Bool?
    let id: Int?
    let err: String?
    /// A `list` page was cut short by the Digit's property-buffer budget;
    /// request the next offset even when fewer than `pageSize` messages came back.
    let more: Bool?
    /// Number of queued events about to follow a `pending` reply.
    let n: Int?
    /// True when the Digit's event queue overflowed and a full sync is required.
    let needSync: Bool?
}

/// A conversation, derived from the flat message list.
struct SmsThread: Identifiable {
    let id: Int
    let address: String
    /// Newest first.
    let messages: [SmsMessage]
    let unread: Int

    var last: SmsMessage? { messages.first }
    var lastDate: Date { last?.date ?? .distantPast }

    /// Which SIM carried the most recent message (shown in the thread row).
    var lastSim: Int? { last?.sid }

    init?(id: Int, messages: [SmsMessage]) {
        guard !messages.isEmpty else { return nil }
        self.id = id
        self.messages = messages
        self.address = messages.first?.address ?? ""
        self.unread = messages.filter { $0.incoming && !($0.read ?? true) }.count
    }
}

enum SmsFormat {
    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM"
        return f
    }()

    /// "14:05" today, "Mon 13 Dec" otherwise.
    static func stamp(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? time.string(from: date) : day.string(from: date)
    }
}
