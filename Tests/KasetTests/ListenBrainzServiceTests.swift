import Foundation
import Synchronization
import Testing
@testable import Kaset

@Suite(.serialized, .tags(.service))
@MainActor
struct ListenBrainzServiceTests {
    private struct Exchange: Sendable {
        let method: String?
        let path: String
        let authorization: String?
        let userAgent: String?
        let body: JSON
    }

    private let store = KeychainCredentialStore(servicePrefix: "test.listenbrainz.\(UUID().uuidString)")
    private final class ExchangeLog: Sendable {
        let items = Mutex<[Exchange]>([])
    }

    private let log = ExchangeLog()

    private var exchanges: [Exchange] {
        self.log.items.withLock { $0 }
    }

    private func makeService(respond: @escaping @Sendable (String, JSON) -> (Int, JSON)) -> ListenBrainzService {
        let session = MockURLProtocol.makeMockSession { [log] request in
            let url = try #require(request.url)
            let body = Self.body(of: request)
            log.items.withLock {
                $0.append(Exchange(
                    method: request.httpMethod,
                    path: url.path,
                    authorization: request.value(forHTTPHeaderField: "Authorization"),
                    userAgent: request.value(forHTTPHeaderField: "User-Agent"),
                    body: body
                ))
            }
            let (status, json) = respond(url.path, body)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return try (response, json.data())
        }
        return ListenBrainzService(
            credentialStore: self.store,
            baseURL: URL(string: "https://api.test.org"),
            session: session,
            clientVersion: "1.2.3",
            fallbackDelay: .zero
        )
    }

    private func connectedService(respond: @escaping @Sendable (String, JSON) -> (Int, JSON)) throws -> ListenBrainzService {
        try self.store.set("mock-token", for: .listenBrainzToken)
        try self.store.set("testuser", for: .listenBrainzUsername)
        let service = self.makeService(respond: respond)
        service.restoreSession()
        return service
    }

    private func removeCredentials() {
        self.store.remove(.listenBrainzToken)
        self.store.remove(.listenBrainzUsername)
    }

    nonisolated static func body(of request: URLRequest) -> JSON {
        guard let stream = request.httpBodyStream else { return .null }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return (try? JSON(data: data)) ?? .null
    }

    nonisolated static let ok: JSON = ["status": "ok"]

    @Test("Builds a scrobble listen with metadata and client details")
    func buildsListen() {
        let track = ScrobbleTrack(
            title: "Song",
            artist: "Artist",
            album: "Album",
            duration: 201.4,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000.9),
            videoId: "abc123"
        )
        let listen = ListenBrainzService.listen(for: track, type: .single, clientVersion: "1.2.3")
        #expect(listen["listened_at"] == .number(1_700_000_000))
        #expect(listen["track_metadata", "artist_name"] == "Artist")
        #expect(listen["track_metadata", "track_name"] == "Song")
        #expect(listen["track_metadata", "release_name"] == "Album")
        let info = listen["track_metadata", "additional_info"]
        #expect(info["duration_ms"] == .number(201_400))
        #expect(info["submission_client"] == "Kaset")
        #expect(info["submission_client_version"] == "1.2.3")
        #expect(info["media_player"] == "Kaset")
        #expect(info["media_player_version"] == "1.2.3")
        #expect(info["music_service"] == "music.youtube.com")
        #expect(info["origin_url"] == "https://music.youtube.com/watch?v=abc123")
    }

    @Test("Omits the timestamp for now playing and fields without data")
    func omitsMissingFields() {
        let track = ScrobbleTrack(title: "Song", artist: "Artist", album: "", duration: 0)
        let listen = ListenBrainzService.listen(for: track, type: .playingNow, clientVersion: nil)
        #expect(!listen["listened_at"].exists)
        #expect(!listen["track_metadata", "release_name"].exists)
        let info = listen["track_metadata", "additional_info"]
        for key in ["duration_ms", "origin_url", "submission_client_version", "media_player_version"] {
            #expect(!info[key].exists, "\(key)")
        }
        let submission = ListenBrainzService.submission(.import, tracks: [track, track], clientVersion: nil)
        #expect(submission["listen_type"] == "import")
        #expect(submission["payload"].array.count == 2)
    }

    @Test(
        "Maps HTTP status codes to errors",
        arguments: [
            (200, nil),
            (400, ListenBrainzService.Rejection(message: "bad listen")),
            (401, ScrobbleError.invalidCredentials),
            (403, ScrobbleError.invalidCredentials),
            (429, ScrobbleError.rateLimited),
            (503, ScrobbleError.serviceUnavailable),
            (418, ScrobbleError.invalidResponse("ListenBrainz error 418: bad listen")),
        ] as [(Int, (any Error & Equatable)?)]
    )
    func mapsStatus(status: Int, expected: (any Error & Equatable)?) {
        let body: JSON = ["code": .number(Double(status)), "error": "bad listen"]
        do {
            try ListenBrainzService.check(status: status, body: body)
            #expect(expected == nil)
        } catch let error as ListenBrainzService.Rejection {
            #expect(error == expected as? ListenBrainzService.Rejection)
        } catch let error as ScrobbleError {
            #expect(error == expected as? ScrobbleError)
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("Reads the user name from token validation")
    func readsValidation() throws {
        let valid: JSON = ["code": 200, "message": "Token valid.", "valid": true, "user_name": "testuser"]
        #expect(try ListenBrainzService.username(fromValidation: valid) == "testuser")
        let invalid: JSON = ["code": 200, "message": "Token invalid.", "valid": false]
        #expect(throws: ScrobbleError.invalidCredentials) { try ListenBrainzService.username(fromValidation: invalid) }
    }

    @Test("Connecting validates the token, stores it and disconnect clears it")
    func connectAndDisconnect() async throws {
        defer { self.removeCredentials() }
        let service = self.makeService { _, _ in (200, ["valid": true, "user_name": "testuser"]) }
        try await service.connect(token: "  mock-token\n")
        #expect(service.authState == .connected(username: "testuser"))
        #expect(self.store.value(for: .listenBrainzToken) == "mock-token")
        let exchange = try #require(self.exchanges.last)
        #expect(exchange.path == "/1/validate-token")
        #expect(exchange.authorization == "Token mock-token")
        #expect(exchange.userAgent?.hasPrefix("Kaset/1.2.3") == true)

        await service.disconnect()
        #expect(service.authState == .disconnected)
        #expect(self.store.value(for: .listenBrainzToken) == nil)
        #expect(self.store.value(for: .listenBrainzUsername) == nil)
    }

    @Test("An invalid token leaves the service disconnected with an error")
    func invalidToken() async {
        defer { self.removeCredentials() }
        let service = self.makeService { _, _ in (200, ["valid": false]) }
        await #expect(throws: ScrobbleError.invalidCredentials) { try await service.connect(token: "mock-token") }
        #expect(!service.authState.isConnected)
        #expect(self.store.value(for: .listenBrainzToken) == nil)
    }

    @Test("Requires a token before submitting listens")
    func requiresToken() async {
        let service = self.makeService { _, _ in (200, Self.ok) }
        let track = ScrobbleTrack(title: "Song", artist: "Artist")
        await #expect(throws: ScrobbleError.sessionExpired) { try await service.scrobble([track]) }
        await #expect(throws: ScrobbleError.sessionExpired) { try await service.updateNowPlaying(track) }
    }

    @Test("Submits now playing, single and import listens")
    func submitsListens() async throws {
        defer { self.removeCredentials() }
        let service = try self.connectedService { _, _ in (200, Self.ok) }
        let tracks = [ScrobbleTrack(title: "A", artist: "Artist"), ScrobbleTrack(title: "B", artist: "Artist")]
        try await service.updateNowPlaying(tracks[0])
        #expect(try await service.scrobble([tracks[0]]).allSatisfy(\.accepted))
        #expect(try await service.scrobble(tracks).allSatisfy(\.accepted))
        let exchanges = self.exchanges
        #expect(exchanges.map(\.path) == Array(repeating: "/1/submit-listens", count: 3))
        #expect(exchanges.allSatisfy { $0.method == "POST" && $0.authorization == "Token mock-token" })
        #expect(exchanges.map { $0.body["listen_type"] } == ["playing_now", "single", "import"])
        #expect(exchanges.map { $0.body["payload"].array.count } == [1, 1, 2])
    }

    @Test("Retries a rejected batch one listen at a time and rejects only the bad ones")
    func rejectedBatchFallback() async throws {
        defer { self.removeCredentials() }
        let service = try self.connectedService { _, body in
            let titles = body["payload"].array.compactMap { $0["track_metadata", "track_name"].string }
            return titles.contains("Bad") ? (400, ["code": 400, "error": "bad listen"]) : (200, Self.ok)
        }
        let tracks = ["Good", "Bad", "Fine"].map { ScrobbleTrack(title: $0, artist: "Artist") }
        let results = try await service.scrobble(tracks)
        #expect(results.map(\.accepted) == [true, false, true])
        #expect(results[1].errorMessage == "bad listen")
        #expect(results.map(\.retryable) == [true, false, true])
        #expect(self.exchanges.map { $0.body["listen_type"] } == ["import", "single", "single", "single"])
    }

    @Test("Rejects listens ListenBrainz would refuse without sending them")
    func rejectsInvalidLocally() async throws {
        defer { self.removeCredentials() }
        let service = try self.connectedService { _, _ in (200, Self.ok) }
        let tracks = [
            ScrobbleTrack(title: " ", artist: "Artist"),
            ScrobbleTrack(title: "Song", artist: "Artist", timestamp: Date(timeIntervalSince1970: 0)),
        ]
        let results = try await service.scrobble(tracks)
        #expect(results.allSatisfy { !$0.accepted && !$0.retryable && $0.errorMessage != nil })
        #expect(self.exchanges.isEmpty)
    }

    @Test("A revoked token surfaces as an error state")
    func revokedToken() async throws {
        defer { self.removeCredentials() }
        let service = try self.connectedService { _, _ in (401, ["code": 401, "error": "Invalid authorization token."]) }
        await #expect(throws: ScrobbleError.invalidCredentials) {
            try await service.scrobble([ScrobbleTrack(title: "Song", artist: "Artist")])
        }
        #expect(!service.authState.isConnected)
        #expect(self.store.value(for: .listenBrainzToken) == nil)
        await #expect(throws: ScrobbleError.sessionExpired) {
            try await service.scrobble([ScrobbleTrack(title: "Song", artist: "Artist")])
        }
    }

    @Test("Cancelling while a token is checked does not connect")
    func cancelDuringValidation() async {
        defer { self.removeCredentials() }
        let service = self.makeService { _, _ in
            Thread.sleep(forTimeInterval: 0.2)
            return (200, ["valid": true, "user_name": "testuser"])
        }
        let connection = Task { try await service.connect(token: "mock-token") }
        while service.authState != .authenticating {
            await Task.yield()
        }
        await service.disconnect()
        await #expect(throws: CancellationError.self) { try await connection.value }
        #expect(service.authState == .disconnected)
        #expect(self.store.value(for: .listenBrainzToken) == nil)
    }
}
