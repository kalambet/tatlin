import AppKit
import CryptoKit
import Foundation
import Network
import Security
import TatlinKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class GoogleCalendarConnection {
    struct Client: Codable {
        let client_id: String
        let client_secret: String
    }

    private struct ClientFile: Codable { let installed: Client }
    private struct Credentials: Codable {
        let client: Client
        let refreshToken: String
        let accountID: String
    }

    private struct Token: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: TimeInterval
        let scope: String?
    }

    private(set) var calendars: [GoogleCalendar.Calendar] = []
    private(set) var accountID: String?
    private(set) var busy = false
    private(set) var issue: String?
    private(set) var hasConfiguredClient = false
    private var credentials: Credentials?
    private var access: Token?
    private var expiry = Date.distantPast
    private var operation: Task<Void, Never>?
    private var generation = UUID()

    init() {
        if let configuredClientURL {
            hasConfiguredClient = FileManager.default.fileExists(atPath: configuredClientURL.path)
        }
        do {
            if let data = try Self.readCredential() {
                let saved = try JSONDecoder().decode(Credentials.self, from: data)
                credentials = saved
                accountID = saved.accountID
            }
        } catch { issue = "Could not read the Google Calendar credentials from Keychain." }
    }

    func connect() {
        guard !busy else { return }
        if let configuredClientURL, hasConfiguredClient {
            connect(using: configuredClientURL, errorMessage: "The local Google Calendar client configuration could not be read.")
            return
        }
        importDesktopClient()
        if let configuredClientURL, hasConfiguredClient {
            connect(using: configuredClientURL, errorMessage: "The local Google Calendar client configuration could not be read.")
        }
    }

    func importDesktopClient() {
        guard !busy, !hasConfiguredClient else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.prompt = "Choose OAuth Client"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importDesktopClient(from: url)
    }

    private var configuredClientURL: URL? {
        try? SessionStore().root.appendingPathComponent("google-calendar-client.json")
    }

    private func connect(using url: URL, errorMessage: String) {
        do {
            let client = try readClient(at: url)
            runConnection { try await self.authorize(client) }
        } catch { issue = errorMessage }
    }

    private func importDesktopClient(from url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "json",
              let configuredClientURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let client = try readClient(at: url)
            let data = try JSONEncoder().encode(ClientFile(installed: client))
            let files = FileManager.default
            let directory = configuredClientURL.deletingLastPathComponent()
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let temporary = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: temporary, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: temporary) }
            let staged = temporary.appendingPathComponent("client.json")
            try data.write(to: staged)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
            try files.moveItem(at: staged, to: configuredClientURL)
            hasConfiguredClient = true
            issue = nil
        } catch {
            issue = "Could not import the Google Calendar client. Choose the Desktop app OAuth client JSON from Google Cloud."
        }
    }

    private func readClient(at url: URL) throws -> Client {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 100_000 else {
            throw GoogleCalendarError.reconnect
        }
        let client = try JSONDecoder().decode(ClientFile.self, from: Data(contentsOf: url)).installed
        guard client.client_id.hasSuffix(".apps.googleusercontent.com"), !client.client_secret.isEmpty else {
            throw GoogleCalendarError.reconnect
        }
        return client
    }

    func reconnect() {
        guard let credentials, !busy else { return }
        runConnection { try await self.authorize(credentials.client) }
    }

    func refresh() {
        guard credentials != nil, !busy else { return }
        runConnection {
            self.calendars = try await self.api().calendars()
        }
    }

    func cancel() { operation?.cancel() }

    func disconnect() {
        guard !busy, let saved = credentials else { return }
        do { try Self.deleteCredential() }
        catch { issue = "Could not remove the Google Calendar credentials from Keychain."; return }
        generation = UUID()
        credentials = nil
        access = nil
        accountID = nil
        calendars = []
        issue = nil
        Task {
            try? await Self.post(to: "https://oauth2.googleapis.com/revoke", fields: ["token": saved.refreshToken])
        }
    }

    func api(for expectedAccount: String? = nil) async throws -> GoogleCalendar {
        guard let saved = credentials, expectedAccount == nil || expectedAccount == saved.accountID else {
            throw GoogleCalendarError.reconnect
        }
        if let access, expiry > Date().addingTimeInterval(30) {
            return GoogleCalendar(token: access.access_token)
        }
        let started = generation
        let token = try await Self.exchange(["grant_type": "refresh_token", "refresh_token": saved.refreshToken],
                                             client: saved.client)
        try Task.checkCancellation()
        guard started == generation else { throw GoogleCalendarError.reconnect }
        access = token
        expiry = Date().addingTimeInterval(token.expires_in)
        return GoogleCalendar(token: token.access_token)
    }

    func lookup(at anchor: Date, account: String, calendarIDs: Set<String>,
                skipList: [String]) async -> CalendarLookupResult {
        guard !calendarIDs.isEmpty else { return CalendarLookupResult() }
        do {
            let api = try await api(for: account)
            let names = Dictionary(calendars.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            let result = await withTaskGroup(of: CalendarLookupResult.self) { group in
                for id in calendarIDs {
                    let title = names[id] ?? id
                    group.addTask {
                        do {
                            return CalendarLookupResult(events: try await api.events(at: anchor, calendarID: id,
                                                                                     title: title, accountID: account,
                                                                                     skipList: skipList))
                        } catch {
                            return CalendarLookupResult(unavailableSources: [GoogleCalendar.sourceName])
                        }
                    }
                }
                var result = CalendarLookupResult()
                for await page in group {
                    result.events += page.events
                    if !page.unavailableSources.isEmpty { result.unavailableSources = [GoogleCalendar.sourceName] }
                }
                return result
            }
            guard accountID == account else { return CalendarLookupResult(unavailableSources: [GoogleCalendar.sourceName]) }
            return result
        } catch { return CalendarLookupResult(unavailableSources: [GoogleCalendar.sourceName]) }
    }

    private func runConnection(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        issue = nil
        operation = Task {
            defer { busy = false; operation = nil }
            do { try await work() }
            catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }

    private func authorize(_ client: Client) async throws {
        let verifier = try Self.randomToken()
        let state = try Self.randomToken()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let callback = try GoogleOAuthLoopback(state: state)
        defer { callback.cancel() }
        let port = try await callback.start()
        let redirect = "http://127.0.0.1:\(port)/oauth"
        var authorization = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        authorization.queryItems = [
            .init(name: "client_id", value: client.client_id),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: GoogleCalendar.scopes.joined(separator: " ")),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent select_account"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state)
        ]
        guard let authorizationURL = authorization.url, NSWorkspace.shared.open(authorizationURL) else {
            throw GoogleCalendarError.reconnect
        }
        let code = try await callback.code()
        let token = try await Self.exchange([
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": redirect
        ], client: client)
        guard let refresh = token.refresh_token,
              Set(token.scope?.split(separator: " ").map(String.init) ?? []).isSuperset(of: GoogleCalendar.scopes)
        else { throw GoogleCalendarError.reconnect }
        let list = try await GoogleCalendar(token: token.access_token).calendars()
        guard let account = list.first(where: { $0.primary == true })?.id else { throw GoogleCalendarError.reconnect }
        try Task.checkCancellation()
        let saved = Credentials(client: client, refreshToken: refresh, accountID: account)
        try Self.writeCredential(JSONEncoder().encode(saved))
        generation = UUID()
        credentials = saved
        accountID = account
        access = token
        expiry = Date().addingTimeInterval(token.expires_in)
        calendars = list
    }

    private static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw GoogleCalendarError.reconnect
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func exchange(_ fields: [String: String], client: Client) async throws -> Token {
        var body = fields
        body["client_id"] = client.client_id
        body["client_secret"] = client.client_secret
        let data = try await post(to: "https://oauth2.googleapis.com/token", fields: body)
        return try JSONDecoder().decode(Token.self, from: data)
    }

    @discardableResult
    private static func post(to endpoint: String, fields: [String: String]) async throws -> Data {
        guard let url = URL(string: endpoint) else { throw URLError(.badURL) }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+%")
        let form = fields.map { name, value in
            name + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = Data(form.utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 400 || http.statusCode == 401 { throw GoogleCalendarError.reconnect }
            throw GoogleCalendarError.api(http.statusCode)
        }
        return data
    }

    private static var credentialQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Tatlin") + ".google-calendar",
         kSecAttrAccount as String: "credentials"]
    }

    private static func readCredential() throws -> Data? {
        var query = credentialQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw GoogleCalendarError.reconnect }
        return item as? Data
    }

    private static func writeCredential(_ data: Data) throws {
        let query = credentialQuery
        let values = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let attributes = query.merging(values) { _, value in value }
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw GoogleCalendarError.reconnect }
        } else if status != errSecSuccess { throw GoogleCalendarError.reconnect }
    }

    private static func deleteCredential() throws {
        let status = SecItemDelete(credentialQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GoogleCalendarError.reconnect }
    }
}

@MainActor
private final class GoogleOAuthLoopback {
    private enum Output: Sendable { case ready(UInt16), code(String) }
    private let listener: NWListener
    private let state: String
    private let stream: AsyncThrowingStream<Output, Error>
    private let events: AsyncThrowingStream<Output, Error>.Continuation
    private var timeout: Task<Void, Never>?
    private var acceptedCallback = false

    init(state: String) throws {
        self.state = state
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        (stream, events) = AsyncThrowingStream.makeStream()
    }

    func start() async throws -> UInt16 {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port { self.events.yield(.ready(port.rawValue)) }
                case .failed(let error): self.events.finish(throwing: error)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.receive(connection) ?? connection.cancel() }
        }
        listener.start(queue: .main)
        timeout = Task {
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            events.finish(throwing: URLError(.timedOut))
        }
        for try await output in stream {
            if case .ready(let port) = output { return port }
        }
        throw CancellationError()
    }

    func code() async throws -> String {
        for try await output in stream {
            if case .code(let code) = output { return code }
        }
        throw CancellationError()
    }

    func cancel() {
        timeout?.cancel()
        listener.cancel()
        events.finish()
    }

    private func receive(_ connection: NWConnection) {
        connection.start(queue: .main)
        readRequest(connection, buffer: Data())
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, error == nil, let data else { connection.cancel(); return }
                let request = buffer + data
                guard request.count <= 8192 else { connection.cancel(); return }
                if let lineEnd = request.range(of: Data("\r\n".utf8)) {
                    self.respond(to: String(decoding: request[..<lineEnd.lowerBound], as: UTF8.self), on: connection)
                } else if complete { connection.cancel() }
                else { self.readRequest(connection, buffer: request) }
            }
        }
    }

    private func respond(to request: String, on connection: NWConnection) {
        let parts = request.split(separator: " ")
        guard !acceptedCallback, parts.count == 3, parts[0] == "GET",
              let uri = URLComponents(string: String(parts[1])), uri.path == "/oauth",
              let query = uri.queryItems,
              query.filter({ $0.name == "state" }).map(\.value) == [state]
        else { send("400 Bad Request", message: "Invalid authorization response.", on: connection); return }

        acceptedCallback = true
        listener.cancel()
        let codes = query.filter { $0.name == "code" }
        if codes.count == 1, let code = codes.first?.value, !code.isEmpty {
            send("200 OK", message: "Return to Tatlin to finish connecting Google Calendar.", on: connection)
            events.yield(.code(code))
        } else {
            send("200 OK", message: "Google Calendar authorization was cancelled. Return to Tatlin.", on: connection)
            events.finish(throwing: CancellationError())
        }
    }

    private func send(_ status: String, message: String, on connection: NWConnection) {
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\nContent-Length: \(message.utf8.count)\r\n\r\n\(message)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
