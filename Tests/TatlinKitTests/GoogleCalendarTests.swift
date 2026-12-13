import Foundation
import Testing
@testable import TatlinKit

struct GoogleCalendarTests {
    @Test func listsAllPagesAndKeepsReadAccessDistinct() async throws {
        let client = GoogleCalendar(token: "fixture") { request in
            let url = try #require(request.url)
            #expect(url.path == "/calendar/v3/users/me/calendarList")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "pageToken" })?.value
            if page == "next" {
                return Data(#"{"items":[{"id":"free","summary":"Free/Busy","accessRole":"freeBusyReader"}]}"#.utf8)
            }
            return Data(#"{"items":[{"id":"work","summary":"Work","summaryOverride":"Selected Work","accessRole":"reader"}],"nextPageToken":"next"}"#.utf8)
        }
        let list = try await client.calendars()
        #expect(list.map(\.id) == ["work", "free"])
        #expect(list.filter(\.canReadEvents).map(\.title) == ["Selected Work"])
    }

    @Test func matchesOnlyTheChosenCalendarAndActiveOccurrence() async throws {
        let anchor = try #require(ISO8601DateFormatter().date(from: "2026-12-13T10:30:00+01:00"))
        let client = GoogleCalendar(token: "fixture") { request in
            let url = try #require(request.url)
            let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(parts.percentEncodedPath == "/calendar/v3/calendars/team%2Fshared/events")
            #expect(parts.queryItems?.contains(URLQueryItem(name: "singleEvents", value: "true")) == true)
            return Data("""
            {"items":[
              {"id":"ended","summary":"Ended","start":{"dateTime":"2026-12-13T10:00:00+01:00"},"end":{"dateTime":"2026-12-13T10:30:00+01:00"}},
              {"id":"selected","summary":"Current","recurringEventId":"series","start":{"dateTime":"2026-12-13T10:30:00+01:00"},"end":{"dateTime":"2026-12-13T11:00:00+01:00"},"attendees":[{"displayName":"Guest"},{"displayName":"Declined Guest","responseStatus":"declined"}]},
              {"id":"cancelled","summary":"Cancelled","status":"cancelled","start":{"dateTime":"2026-12-13T10:00:00+01:00"},"end":{"dateTime":"2026-12-13T11:00:00+01:00"}},
              {"id":"focus","summary":"Focus","eventType":"focusTime","start":{"dateTime":"2026-12-13T10:00:00+01:00"},"end":{"dateTime":"2026-12-13T11:00:00+01:00"}}
            ]}
            """.utf8)
        }
        let matches = try await client.events(at: anchor, calendarID: "team/shared", title: "Work",
                                              accountID: "account", skipList: [])
        #expect(matches.map(\.title) == ["Current"])
        #expect(matches.first?.attendees.map(\.name) == ["Guest"])
        #expect(matches.first?.seriesID == "google/account/team/shared/series")
    }
}
