import AppKit
import EventKit
import Combine

/// The next meeting, with a one-click join when it has a call link.
final class CalendarPeek: ObservableObject {
    static let shared = CalendarPeek()

    struct Meeting: Equatable {
        var title: String
        var start: Date
        var end: Date
        var calendarColor: NSColor?
        var joinURL: URL?
    }

    @Published private(set) var next: Meeting?
    @Published private(set) var access: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event)

    private let store = EKEventStore()
    private var timer: Timer?
    private var observing = false

    var hasAccess: Bool { access == .fullAccess }

    func start() {
        guard Prefs.shared.calendarEnabled else { return }
        if hasAccess { refresh() }
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
                self?.refresh()
            }
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
        timer?.tolerance = 15   // let macOS coalesce wake-ups
    }

    func requestAccess() {
        store.requestFullAccessToEvents { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.access = EKEventStore.authorizationStatus(for: .event)
                self?.refresh()
            }
        }
    }

    func refresh() {
        access = EKEventStore.authorizationStatus(for: .event)
        guard hasAccess else { next = nil; return }
        let now = Date()
        let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-15 * 60),
                                            end: now.addingTimeInterval(24 * 3600), calendars: nil)
        let events = store.events(matching: pred)
            .filter { !$0.isAllDay && $0.endDate > now && $0.status != .canceled }
            .filter { e in
                // Skip ones you've declined.
                !(e.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
            }
        let index = Self.pick(events.map { ($0.startDate, $0.endDate) }, now: now)
        next = index.map { events[$0] }.map {
            Meeting(title: $0.title ?? "Untitled", start: $0.startDate, end: $0.endDate,
                    calendarColor: $0.calendar.color,
                    joinURL: Self.joinLink(in: [$0.url?.absoluteString, $0.location, $0.notes]))
        }
    }

    /// Pure, self-tested: which event to show. One that just started keeps its
    /// Join button for latecomers; after that a meeting about to begin
    /// outranks the one in progress, so a long block can't hide the next call.
    static func pick(_ events: [(start: Date, end: Date)], now: Date) -> Int? {
        let running = events.indices.filter { events[$0].start <= now && events[$0].end > now }
            .max { events[$0].start < events[$1].start }
        let upcoming = events.indices.filter { events[$0].start > now }
            .min { events[$0].start < events[$1].start }
        guard let running else { return upcoming }
        guard let upcoming else { return running }
        if now.timeIntervalSince(events[running].start) < 10 * 60 { return running }
        return events[upcoming].start.timeIntervalSince(now) <= 15 * 60 ? upcoming : running
    }

    /// Pure, self-tested: the first video-call link in any of the fields.
    static func joinLink(in fields: [String?]) -> URL? {
        // Matched on the URL's host, exactly or as a dot-suffix: a substring
        // test would accept https://evil.example/zoom.us.
        let hosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com",
                     "webex.com", "whereby.com", "around.co", "facetime.apple.com"]
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for field in fields.compactMap({ $0 }) {
            let range = NSRange(field.startIndex..., in: field)
            for match in detector.matches(in: field, range: range) {
                guard let url = match.url, url.scheme?.lowercased() == "https" else { continue }
                guard let host = url.host?.lowercased() else { continue }
                let onHost = { (h: String) in host == h || host.hasSuffix("." + h) }
                if hosts.contains(where: onHost) { return url }
                if onHost("slack.com"), url.path.lowercased().hasPrefix("/huddle") { return url }
            }
        }
        return nil
    }

    /// "in 12 min", "now", "at 14:30".
    static func when(_ m: Meeting, now: Date = Date()) -> String {
        if m.start <= now { return "now" }
        let mins = Int((m.start.timeIntervalSince(now) / 60).rounded(.up))
        if mins < 60 { return "in \(mins) min" }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return "at \(f.string(from: m.start))"
    }
}
