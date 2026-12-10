import Foundation

@MainActor
final class ScrobbleQueue {
    struct Entry: Codable, Equatable {
        private enum CodingKeys: String, CodingKey {
            case pendingServices
        }

        static let legacyServices: Set<String> = ["Last.fm"]

        var track: ScrobbleTrack
        var pendingServices: Set<String>

        init(track: ScrobbleTrack, pendingServices: Set<String>) {
            self.track = track
            self.pendingServices = pendingServices
        }

        init(from decoder: any Decoder) throws {
            self.track = try ScrobbleTrack(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.pendingServices = try container.decodeIfPresent(Set<String>.self, forKey: .pendingServices)
                ?? Self.legacyServices
        }

        func encode(to encoder: any Encoder) throws {
            try self.track.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(self.pendingServices.sorted(), forKey: .pendingServices)
        }
    }

    static let maxAge: TimeInterval = 14 * 24 * 60 * 60
    static let batchSize = 50

    private(set) var entries: [Entry] = []
    private let fileURL: URL
    private let logger = DiagnosticsLogger.scrobbling

    var pendingTracks: [ScrobbleTrack] {
        self.entries.map(\.track)
    }

    var count: Int {
        self.entries.count
    }

    var isEmpty: Bool {
        self.entries.isEmpty
    }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Kaset")) {
        self.fileURL = directory.appending(path: "scrobble-queue.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: self.fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        self.entries = ((try? decoder.decode([Entry].self, from: data)) ?? []).filter { !$0.pendingServices.isEmpty }
    }

    func enqueue(_ track: ScrobbleTrack, for serviceNames: Set<String>) {
        guard !serviceNames.isEmpty else { return }
        self.entries.append(Entry(track: track, pendingServices: serviceNames))
        self.save()
    }

    func hasPending(for serviceNames: Set<String>) -> Bool {
        self.entries.contains { !$0.pendingServices.isDisjoint(with: serviceNames) }
    }

    func flush(to services: [any ScrobbleServiceProtocol]) async {
        let cutoff = Date().addingTimeInterval(-Self.maxAge)
        var changed = self.prune { $0.track.timestamp < cutoff }
        for service in services {
            let name = service.serviceName
            let batch = self.entries.filter { $0.pendingServices.contains(name) }.prefix(Self.batchSize).map(\.track)
            guard !batch.isEmpty else { continue }
            do {
                let results = try await service.scrobble(batch)
                for result in results where !result.accepted {
                    self.logger.warning("\(name) rejected \(result.track.title): \(result.errorMessage ?? "unknown reason")")
                }
                let settled = Set(results.filter { $0.accepted || !$0.retryable }.map(\.track.id))
                for index in self.entries.indices where settled.contains(self.entries[index].track.id) {
                    self.entries[index].pendingServices.remove(name)
                    changed = true
                }
            } catch is CancellationError {
                break
            } catch let error as URLError where error.code == .cancelled {
                break
            } catch {
                self.logger.error("\(name) flush failed: \(error.localizedDescription)")
            }
        }
        if self.prune(where: { $0.pendingServices.isEmpty }) || changed {
            self.save()
        }
    }

    private func prune(where shouldRemove: (Entry) -> Bool) -> Bool {
        let before = self.entries.count
        self.entries.removeAll(where: shouldRemove)
        return self.entries.count != before
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        do {
            try encoder.encode(self.entries).write(to: self.fileURL, options: .atomic)
        } catch {
            self.logger.error("Failed to save scrobble queue: \(error.localizedDescription)")
        }
    }
}
