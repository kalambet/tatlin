import Foundation

public struct GoogleCalendar: Sendable {
    public struct Calendar: Decodable, Sendable {
        public let id: String
        public let summary: String
        public let summaryOverride: String?
        public let backgroundColor: String?
        public let accessRole: String
        public let primary: Bool?
        public var title: String { summaryOverride ?? summary }
        public var canReadEvents: Bool { ["owner", "writer", "reader"].contains(accessRole) }
    }

    private struct Page<Item: Decodable>: Decodable {
        let items: [Item]?
        let nextPageToken: String?
    }

    private struct Event: Decodable {
        struct Time: Decodable { let dateTime: String? }
        struct Guest: Decodable {
            let displayName: String?
            let email: String?
            let responseStatus: String?
            let isSelf: Bool?

            enum CodingKeys: String, CodingKey {
                case displayName, email, responseStatus
                case isSelf = "self"
            }
        }

        let id: String
        let summary: String?
        let status: String?
        let eventType: String?
        let transparency: String?
        let recurringEventId: String?
        let start: Time?
        let end: Time?
        let attendees: [Guest]?
    }

    public static let sourceName = "Google Calendar"
    public static let scopes = [
        "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
        "https://www.googleapis.com/auth/calendar.events.readonly"
    ]

    private let load: @Sendable (URLRequest) async throws -> Data
    private let token: String

    public init(token: String, load: @escaping @Sendable (URLRequest) async throws -> Data = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw GoogleCalendarError.api(http.statusCode) }
        return data
    }) {
        self.token = token
        self.load = load
    }

    public func calendars() async throws -> [Calendar] {
        try await pages("users/me/calendarList", query: [
            .init(name: "fields", value: "nextPageToken,items(id,summary,summaryOverride,backgroundColor,accessRole,primary)")
        ])
    }

    public func events(at anchor: Date, calendarID: String, title: String,
                       accountID: String, skipList: [String]) async throws -> [EventSnapshot] {
        var pathCharacters = CharacterSet.urlPathAllowed
        pathCharacters.remove(charactersIn: "/%?#")
        guard let id = calendarID.addingPercentEncoding(withAllowedCharacters: pathCharacters) else { return [] }
        let formatter = ISO8601DateFormatter()
        let events: [Event] = try await pages("calendars/\(id)/events", query: [
            .init(name: "timeMin", value: formatter.string(from: anchor.addingTimeInterval(-1))),
            .init(name: "timeMax", value: formatter.string(from: anchor.addingTimeInterval(1))),
            .init(name: "singleEvents", value: "true"),
            .init(name: "showDeleted", value: "false"),
            .init(name: "fields", value: "nextPageToken,items(id,summary,status,eventType,transparency,recurringEventId,start(dateTime),end(dateTime),attendees(displayName,email,responseStatus,self))")
        ])
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let skip = Set(skipList.map { $0.lowercased() })
        return events.compactMap { event in
            guard event.status != "cancelled", event.transparency != "transparent",
                  ["default", "fromGmail"].contains(event.eventType ?? "default"),
                  let name = event.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, !skip.contains(name.lowercased()),
                  let rawStart = event.start?.dateTime, let rawEnd = event.end?.dateTime,
                  let start = fractional.date(from: rawStart) ?? formatter.date(from: rawStart),
                  let end = fractional.date(from: rawEnd) ?? formatter.date(from: rawEnd),
                  start <= anchor, anchor < end,
                  event.attendees?.contains(where: { $0.isSelf == true && $0.responseStatus == "declined" }) != true
            else { return nil }
            let attendees = (event.attendees ?? []).compactMap { guest -> Attendee? in
                guard guest.responseStatus != "declined", let name = guest.displayName ?? guest.email else { return nil }
                return Attendee(name: name, email: guest.email)
            }
            return EventSnapshot(eventIdentifier: "google/\(accountID)/\(calendarID)/\(event.id)",
                                 seriesID: event.recurringEventId.map { "google/\(accountID)/\(calendarID)/\($0)" },
                                 title: name, attendees: attendees, startDate: start, endDate: end,
                                 calendarTitle: title, providerName: Self.sourceName)
        }
    }

    private func pages<Item: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> [Item] {
        var result: [Item] = []
        var cursor: String?
        var visited: Set<String> = []
        repeat {
            try Task.checkCancellation()
            var components = URLComponents()
            components.scheme = "https"
            components.host = "www.googleapis.com"
            components.percentEncodedPath = "/calendar/v3/" + path
            components.queryItems = query + (cursor.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
            guard let url = components.url else { throw URLError(.badURL) }
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let page = try JSONDecoder().decode(Page<Item>.self, from: await load(request))
            result += page.items ?? []
            cursor = page.nextPageToken
            if let cursor, !visited.insert(cursor).inserted { throw URLError(.cannotParseResponse) }
        } while cursor != nil
        return result
    }
}

public enum GoogleCalendarError: LocalizedError {
    case api(Int)
    case reconnect

    public var errorDescription: String? {
        switch self {
        case .api(let status): "Google Calendar returned HTTP \(status)."
        case .reconnect: "Reconnect Google Calendar in Settings."
        }
    }
}
