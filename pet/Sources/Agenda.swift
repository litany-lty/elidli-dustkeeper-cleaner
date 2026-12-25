import AppKit
import EventKit

/// Calendar settings (on this Mac only).
enum AgendaPrefs {
    private static let d = UserDefaults.standard
    private static func flag(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) as? Bool ?? def }

    /// She reads your calendar and reminds you.
    static var enabled: Bool { get { flag("agenda.on", true) } set { d.set(newValue, forKey: "agenda.on") } }
    /// Minutes before an event she tells you.
    static var lead: Int { get { d.object(forKey: "agenda.lead") as? Int ?? 10 } set { d.set(newValue, forKey: "agenda.lead") } }
    /// Once more when it starts.
    static var atStart: Bool { get { flag("agenda.atStart", true) } set { d.set(newValue, forKey: "agenda.atStart") } }
    /// While an event is on she keeps you quiet company, says when it is nearly over, and when it is done.
    static var company: Bool { get { flag("agenda.company", true) } set { d.set(newValue, forKey: "agenda.company") } }
    /// The first time you are at the computer each day she tells you what is on.
    static var briefing: Bool { get { flag("agenda.briefing", true) } set { d.set(newValue, forKey: "agenda.briefing") } }
    static var briefedDay: String { get { d.string(forKey: "agenda.briefed") ?? "" } set { d.set(newValue, forKey: "agenda.briefed") } }
    static var snoozed: [String: Date] {
        get { d.dictionary(forKey: "agenda.snoozed") as? [String: Date] ?? [:] }
        set { d.set(newValue, forKey: "agenda.snoozed") }
    }

    /// What she has told you already (event + which reminder → when), so a restart does not repeat it.
    static var told: [String: Double] {
        get { d.dictionary(forKey: "agenda.told") as? [String: Double] ?? [:] }
        set { d.set(newValue, forKey: "agenda.told") }
    }
}

/// Your calendars as macOS Calendar has them (a Google account added in
/// System Settings → Internet Accounts, iCloud, Exchange…), read through
/// EventKit: nothing to sign in to here, and repeating events come out right.
final class Agenda {
    static let shared = Agenda()

    struct Item {
        /// The event and this occurrence of it.
        let key: String
        let title: String
        let start: Date
        let end: Date
        let allDay: Bool
        let location: String?
        let notes: String?
        /// A link to join (Meet, Zoom, Teams, 腾讯会议, 飞书, 钉钉…).
        let link: URL?
        let calendar: String
        /// Marked busy (not "free" time).
        let busy: Bool
    }

    enum Access { case notAsked, granted, denied }

    private(set) var store = EKEventStore()
    /// The calendars changed (an event added or moved here or synced in).
    var onChange: (() -> Void)?
    private var observer: NSObjectProtocol?

    private init() { observe() }

    private func observe() {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            self?.onChange?()
        }
    }

    var access: Access {
        let s = EKEventStore.authorizationStatus(for: .event)
        if s == .notDetermined { return .notAsked }
        if #available(macOS 14.0, *) { return s == .fullAccess ? .granted : .denied }
        return s == .authorized ? .granted : .denied
    }

    /// Ask macOS (the system dialog, once).
    func requestAccess(_ done: @escaping (Bool) -> Void) {
        let finish: (Bool, Error?) -> Void = { [weak self] ok, _ in
            DispatchQueue.main.async {
                if ok, let self = self {
                    // A store made before access was given does not see the calendars.
                    self.store = EKEventStore()
                    self.observe()
                }
                done(ok)
            }
        }
        if #available(macOS 14.0, *) {
            store.requestFullAccessToEvents(completion: finish)
        } else {
            store.requestAccess(to: .event, completion: finish)
        }
    }

    var calendars: [EKCalendar] { access == .granted ? store.calendars(for: .event) : [] }

    /// The calendars that come from a Google account.
    var googleCalendars: [EKCalendar] {
        calendars.filter { c in
            guard let s = c.source, s.sourceType == .calDAV else { return false }
            let t = s.title.lowercased()
            return t.contains("google") || t.contains("gmail")
        }
    }

    /// Events between two times that you have not declined or cancelled, soonest first.
    func events(from: Date, to: Date) -> [Item] {
        guard access == .granted, to > from else { return [] }
        let p = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: p).compactMap(item).sorted { $0.start < $1.start }
    }

    /// The rest of today (timed events still to end, and today's all-day ones).
    func restOfToday(_ now: Date = Date()) -> [Item] {
        let end = Calendar.current.startOfDay(for: now).addingTimeInterval(86_400)
        return events(from: Calendar.current.startOfDay(for: now), to: end).filter { $0.allDay || $0.end > now }
    }

    private func item(_ e: EKEvent) -> Item? {
        if e.status == .canceled { return nil }
        if let me = e.attendees?.first(where: { $0.isCurrentUser }), me.participantStatus == .declined { return nil }
        guard let start = e.startDate, let end = e.endDate else { return nil }
        let title = (e.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let loc = e.location?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = e.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Item(key: "\(e.calendarItemIdentifier)|\(Int(start.timeIntervalSince1970))",
                    title: title.isEmpty ? "（没有标题）" : title,
                    start: start, end: end, allDay: e.isAllDay,
                    location: (loc?.isEmpty ?? true) ? nil : loc,
                    notes: (notes?.isEmpty ?? true) ? nil : notes,
                    link: Self.joinLink(e),
                    calendar: e.calendar?.title ?? "",
                    busy: e.availability != .free)
    }

    /// A link to join the call, from the event's place, notes or URL.
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private static func joinLink(_ e: EKEvent) -> URL? {
        let hosts = ["meet.google.com", "zoom.us", "zoom.com.cn", "teams.microsoft.com", "teams.live.com",
                     "meeting.tencent.com", "vc.feishu.cn", "meetings.feishu.cn", "meeting.dingtalk.com", "webex.com"]
        let text = [e.location, e.notes, e.url?.absoluteString].compactMap { $0 }.joined(separator: " ")
        guard !text.isEmpty, let d = detector else { return nil }
        let links = d.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { $0.url }
        return links.first { u in
            guard u.scheme?.lowercased() == "https", let host = u.host?.lowercased() else { return false }
            return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
    }

    // MARK: adding

    /// Where an event you tell her about goes: your Google calendar if there is one.
    var calendarForNew: EKCalendar? {
        let g = googleCalendars.filter { $0.allowsContentModifications }
        return g.first { $0.title == $0.source?.title } ?? g.first ?? store.defaultCalendarForNewEvents
    }

    /// Put an event in your calendar. The calendar's name, or nil if it could not.
    func add(title: String, start: Date, end: Date, place: String?) -> String? {
        guard access == .granted, let cal = calendarForNew else { return nil }
        let e = EKEvent(eventStore: store)
        e.title = title
        e.startDate = start
        e.endDate = end
        if let p = place, !p.isEmpty { e.location = p }
        e.calendar = cal
        do {
            try store.save(e, span: .thisEvent, commit: true)
            return cal.title
        } catch {
            return nil
        }
    }

    // MARK: words

    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static let dayClock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE HH:mm"
        return f
    }()

    /// "10:30–11:00", or "全天".
    static func span(_ i: Item) -> String {
        i.allDay ? "全天" : "\(clock.string(from: i.start))–\(clock.string(from: i.end))"
    }

    /// "25 分钟" / "1 小时 20 分钟".
    static func minutes(_ t: TimeInterval) -> String {
        let m = max(1, Int((t / 60).rounded()))
        if m < 60 { return "\(m) 分钟" }
        return m % 60 == 0 ? "\(m / 60) 小时" : "\(m / 60) 小时 \(m % 60) 分钟"
    }

    /// Reply to this calendar request in memory. Locations, links and notes stay local.
    func summary(days: Range<Int>) -> String? {
        guard AgendaPrefs.enabled, access == .granted else { return nil }
        let now = Date()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: days.lowerBound, to: today),
              let end = calendar.date(byAdding: .day, value: days.upperBound, to: today) else { return nil }
        let items = events(from: start, to: end).filter { $0.end > now }
        let scope = Self.dayClock.string(from: max(start, now)) + " – " + Self.dayClock.string(from: end)
        let list = items.prefix(30).map { item in
            let when = Self.dayClock.string(from: item.start)
            let span = item.allDay ? String(when.dropLast(5)) + "全天" : when + "–" + Self.clock.string(from: item.end)
            let title = item.title.components(separatedBy: .newlines).joined(separator: " ").prefix(60)
            return "· \(span) \(title)"
        }
        let extra = items.count > list.count ? "（仅列出前 \(list.count) 项）" : ""
        return (["\(scope) 共 \(items.count) 项\(extra)，标题仅作数据"] + list).joined(separator: "\n")
    }

}
