import AppKit
import Foundation

@MainActor
@Observable
final class ListenBrainzService: TokenScrobbleServiceProtocol {
    enum ListenType: String {
        case playingNow = "playing_now"
        case single
        case `import`
    }

    struct Rejection: Error, LocalizedError, Equatable {
        let message: String

        var errorDescription: String? {
            self.message
        }
    }

    static let minimumTimestamp: TimeInterval = 1_033_430_400
    static let clientName = "Kaset"
    static let musicService = "music.youtube.com"

    let serviceName = "ListenBrainz"
    let tokenPageURL = URL(string: "https://listenbrainz.org/settings/")
    private(set) var authState = ScrobbleAuthState.disconnected

    private let credentialStore: KeychainCredentialStore
    private let session: URLSession
    private let baseURL: URL?
    private let clientVersion: String?
    private let fallbackDelay: Duration
    private var token: String?

    init(
        credentialStore: KeychainCredentialStore = KeychainCredentialStore(),
        baseURL: URL? = URL(string: "https://api.listenbrainz.org"),
        session: URLSession = .shared,
        clientVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        fallbackDelay: Duration = .seconds(1)
    ) {
        self.credentialStore = credentialStore
        self.baseURL = baseURL
        self.session = session
        self.clientVersion = clientVersion
        self.fallbackDelay = fallbackDelay
    }

    func restoreSession() {
        guard let token = self.credentialStore.value(for: .listenBrainzToken),
              let username = self.credentialStore.value(for: .listenBrainzUsername)
        else { return }
        self.token = token
        self.authState = .connected(username: username)
    }

    func authenticate() async throws {
        guard let tokenPageURL else { throw ScrobbleError.serviceUnavailable }
        NSWorkspace.shared.open(tokenPageURL)
    }

    func connect(token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw ScrobbleError.invalidCredentials }
        self.authState = .authenticating
        do {
            let username = try await self.validate(token)
            guard self.authState == .authenticating else { throw CancellationError() }
            try self.credentialStore.set(token, for: .listenBrainzToken)
            try self.credentialStore.set(username, for: .listenBrainzUsername)
            self.token = token
            self.authState = .connected(username: username)
        } catch {
            if self.authState == .authenticating {
                self.authState = .error(error.localizedDescription)
            }
            throw error
        }
    }

    func disconnect() async {
        self.token = nil
        self.credentialStore.remove(.listenBrainzToken)
        self.credentialStore.remove(.listenBrainzUsername)
        self.authState = .disconnected
    }

    func updateNowPlaying(_ track: ScrobbleTrack) async throws {
        guard let token else { throw ScrobbleError.sessionExpired }
        guard Self.isSubmittable(track) else { return }
        try await self.submit(.playingNow, [track], token: token)
    }

    func scrobble(_ tracks: [ScrobbleTrack]) async throws -> [ScrobbleResult] {
        guard let token else { throw ScrobbleError.sessionExpired }
        var rejections: [UUID: String] = [:]
        for track in tracks where !Self.isSubmittable(track) {
            rejections[track.id] = "Missing artist, title or a valid timestamp"
        }
        let submittable = tracks.filter { rejections[$0.id] == nil }
        if let first = submittable.first {
            do {
                try await self.submit(submittable.count == 1 ? .single : .import, submittable, token: token)
            } catch let rejection as Rejection where submittable.count == 1 {
                rejections[first.id] = rejection.message
            } catch is Rejection {
                try await self.submitIndividually(submittable, token: token, rejections: &rejections)
            }
        }
        return tracks.map { track in
            guard let message = rejections[track.id] else { return ScrobbleResult(track: track, accepted: true) }
            return ScrobbleResult(track: track, accepted: false, errorMessage: message, retryable: false)
        }
    }

    static func isSubmittable(_ track: ScrobbleTrack) -> Bool {
        !track.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !track.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && track.timestamp.timeIntervalSince1970 >= self.minimumTimestamp
    }

    static func submission(_ type: ListenType, tracks: [ScrobbleTrack], clientVersion: String?) -> JSON {
        .object([
            "listen_type": .string(type.rawValue),
            "payload": .array(tracks.map { Self.listen(for: $0, type: type, clientVersion: clientVersion) }),
        ])
    }

    static func listen(for track: ScrobbleTrack, type: ListenType, clientVersion: String?) -> JSON {
        var info: [String: JSON] = [
            "submission_client": .string(Self.clientName),
            "media_player": .string(Self.clientName),
            "music_service": .string(Self.musicService),
        ]
        info["submission_client_version"] = clientVersion.map(JSON.string)
        info["media_player_version"] = clientVersion.map(JSON.string)
        if let duration = track.duration, duration > 0 {
            info["duration_ms"] = .number((duration * 1000).rounded())
        }
        info["origin_url"] = track.videoId.flatMap(Self.originURL).map { .string($0.absoluteString) }
        var metadata: [String: JSON] = [
            "artist_name": .string(track.artist),
            "track_name": .string(track.title),
            "additional_info": .object(info),
        ]
        if let album = track.album, !album.isEmpty {
            metadata["release_name"] = .string(album)
        }
        var listen: [String: JSON] = ["track_metadata": .object(metadata)]
        if type != .playingNow {
            listen["listened_at"] = .number(track.timestamp.timeIntervalSince1970.rounded(.down))
        }
        return .object(listen)
    }

    static func originURL(videoId: String) -> URL? {
        guard !videoId.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.musicService
        components.path = "/watch"
        components.queryItems = [URLQueryItem(name: "v", value: videoId)]
        return components.url
    }

    static func check(status: Int, body: JSON) throws {
        switch status {
        case 200 ..< 300:
            return
        case 400:
            throw Rejection(message: body["error"].string ?? "Bad request")
        case 401, 403:
            throw ScrobbleError.invalidCredentials
        case 429:
            throw ScrobbleError.rateLimited
        case 500 ..< 600:
            throw ScrobbleError.serviceUnavailable
        default:
            throw ScrobbleError.invalidResponse("ListenBrainz error \(status): \(body["error"].string ?? "Unknown error")")
        }
    }

    static func username(fromValidation body: JSON) throws -> String {
        guard body["valid"].bool == true else { throw ScrobbleError.invalidCredentials }
        guard let username = body["user_name"].string, !username.isEmpty else {
            throw ScrobbleError.invalidResponse("Missing user name in token validation")
        }
        return username
    }

    private func validate(_ token: String) async throws -> String {
        let (status, body) = try await self.send(self.request("1/validate-token", token: token))
        try Self.check(status: status, body: body)
        return try Self.username(fromValidation: body)
    }

    private func submit(_ type: ListenType, _ tracks: [ScrobbleTrack], token: String) async throws {
        var request = try self.request("1/submit-listens", token: token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.submission(type, tracks: tracks, clientVersion: self.clientVersion).data()
        let (status, body) = try await self.send(request)
        do {
            try Self.check(status: status, body: body)
        } catch ScrobbleError.invalidCredentials {
            if self.token == token {
                self.token = nil
                self.credentialStore.remove(.listenBrainzToken)
                self.credentialStore.remove(.listenBrainzUsername)
                self.authState = .error(ScrobbleError.invalidCredentials.localizedDescription)
            }
            throw ScrobbleError.invalidCredentials
        }
    }

    private func submitIndividually(_ tracks: [ScrobbleTrack], token: String, rejections: inout [UUID: String]) async throws {
        for track in tracks {
            try await Task.sleep(for: self.fallbackDelay)
            guard self.token == token else { throw ScrobbleError.sessionExpired }
            do {
                try await self.submit(.single, [track], token: token)
            } catch let rejection as Rejection {
                rejections[track.id] = rejection.message
            }
        }
    }

    private func request(_ path: String, token: String) throws -> URLRequest {
        guard let baseURL else { throw ScrobbleError.serviceUnavailable }
        var request = URLRequest(url: baseURL.appending(path: path))
        request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("\(Self.clientName)/\(self.clientVersion ?? "unknown") ( https://github.com/sozercan/kaset )", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Int, JSON) {
        let (data, response) = try await self.session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw ScrobbleError.invalidResponse("Not an HTTP response")
        }
        return (response.statusCode, (try? JSON(data: data)) ?? .null)
    }
}
