import Foundation
import GRDB
import WhoopProtocol

/// A passive download can start in the middle of the strap's history. Keep compact
/// ranges, not a high-water mark: a later download can expose a hole on either side.
public struct StrapHistoryCursor: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public struct Fragment: Codable, Hashable, Sendable {
        let version: Int
        let index: Int
        let unix: Int

        public init?(_ prefix: Reassembler.HistoryPrefix) {
            guard let version = prefix.version, Whoop5HistoryHint.lengths[version] != nil,
                  let index = prefix.index, let unix = prefix.unix else { return nil }
            self.version = version
            self.index = index
            self.unix = unix
        }
    }

    public enum ReplayKey: Codable, Hashable, Sendable {
        public enum Evidence: Codable, Hashable, Sendable {
            case whole, splitIdentity, coordinates, payload
        }

        case record(Whoop5HistoryHint, Evidence)
        case fragment(Fragment)
        case indexPrefix(version: Int, value: Int, mask: Int)
        case pendingHeader(UUID, Fragment?)

        public static func damaged(_ hint: Whoop5HistoryHint, prefix: Reassembler.HistoryPrefix?) -> [Self] {
            if let mask = prefix?.indexMask {
                return [.indexPrefix(version: hint.version, value: hint.index & mask, mask: mask),
                        .record(hint, .splitIdentity)]
            }
            if prefix?.unix != nil {
                // A break after both coordinates can splice a second reading's
                // payload onto the first. Neither half can clear the other.
                return [.indexPrefix(version: hint.version, value: hint.index, mask: Int(UInt32.max)),
                        .record(hint, .coordinates), .record(hint, .payload)]
            }
            return [.record(hint, .whole)]
        }

        fileprivate func matches(_ saved: Whoop5HistoryHint) -> Bool {
            switch self {
            case .pendingHeader:
                return false
            case let .indexPrefix(version, value, mask):
                return version == saved.version && value == (saved.index & mask)
            case let .fragment(part):
                return part.version == saved.version && part.index == saved.index && part.unix == saved.unix
            case let .record(lost, evidence):
                guard lost.version == saved.version else { return false }
                let sameIndex = lost.index == saved.index
                let sameTime = lost.unix == saved.unix
                let sameBody = lost.bodyChecksum == saved.bodyChecksum
                let sameTrailer = lost.trailer == saved.trailer
                switch evidence {
                case .coordinates:
                    return (sameIndex && sameTime) || ((sameIndex || sameTime) && sameBody && sameTrailer)
                case .payload:
                    // A trailer can account for the suffix only. A damaged
                    // trailer instead needs the entire original body.
                    return sameTrailer || (sameIndex && sameTime && sameBody)
                case .whole, .splitIdentity:
                    if sameIndex && sameTime { return sameBody || sameTrailer }
                    return (evidence == .splitIdentity || sameIndex || sameTime) && sameBody && sameTrailer
                }
            }
        }
    }

    public static let databaseTableName = "strapHistoryCursor"
    public let deviceId: String
    public let peripheralId: String
    public private(set) var confirmed = IndexSet()
    public private(set) var expectedUnix: Int?
    private var pendingByVersion: [Int: IndexSet] = [:]
    public var damagedRecords: Set<ReplayKey> = []
    public var unidentifiedLoss = false
    public var unsupportedVersion: Int?

    public var awaitingHeader: Bool {
        damagedRecords.contains {
            if case .pendingHeader = $0 { return true }
            return false
        }
    }

    public mutating func abandonPendingHeaders() {
        for key in damagedRecords {
            guard case let .pendingHeader(_, fragment) = key else { continue }
            damagedRecords.remove(key)
            if let fragment { damagedRecords.insert(.fragment(fragment)) }
            else { unidentifiedLoss = true }
        }
    }

    public var canTrim: Bool {
        confirmed.rangeView.count == 1 && pendingByVersion.isEmpty && damagedRecords.isEmpty
            && !unidentifiedLoss && unsupportedVersion == nil
    }

    public init(deviceId: String, peripheralId: String) {
        self.deviceId = deviceId
        self.peripheralId = peripheralId
    }

    public mutating func reserve(index: Int, version: Int) {
        pendingByVersion[version, default: IndexSet()].insert(index)
    }

    public mutating func confirm(_ saved: Whoop5HistoryHint) {
        if saved.index > (confirmed.last ?? -1) { expectedUnix = saved.unix + 1 }
        confirmed.insert(saved.index)
        pendingByVersion[saved.version]?.remove(saved.index)
        if pendingByVersion[saved.version]?.isEmpty == true { pendingByVersion[saved.version] = nil }
        if !damagedRecords.isEmpty {
            damagedRecords = damagedRecords.filter { !$0.matches(saved) }
        }
    }
}

extension WhoopStore {
    public func strapHistoryCursor(deviceId: String, peripheralId: String) throws -> StrapHistoryCursor? {
        try syncRead { db in
            try StrapHistoryCursor.fetchOne(db, key: ["deviceId": deviceId, "peripheralId": peripheralId])
        }
    }

    public func saveStrapHistoryCursor(_ cursor: StrapHistoryCursor) throws {
        try syncWrite { db in try cursor.upsert(db) }
    }

    public func setCursor(_ name: String, _ value: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: """
                INSERT INTO cursors (name, value) VALUES (?, ?)
                ON CONFLICT(name) DO UPDATE SET value = excluded.value
                """, arguments: [name, value])
        }
    }
    public func cursor(_ name: String) async throws -> Int? {
        try syncRead { db in
            try Int.fetchOne(db, sql: "SELECT value FROM cursors WHERE name = ?", arguments: [name])
        }
    }
    public func setHighwater(_ stream: String, _ ts: Int) async throws { try await setCursor("highwater:" + stream, ts) }
    public func highwater(_ stream: String) async throws -> Int? { try await cursor("highwater:" + stream) }

    // MARK: - Read highwater (server-pull cursor)
    // A DISTINCT "read:" prefix so the pull cursor never collides with the upload "highwater:"
    // cursor for the same stream. Tracks the max server ts pulled-and-upserted per stream so
    // pulls are incremental.
    public func setReadHighwater(_ stream: String, _ ts: Int) async throws { try await setCursor("read:" + stream, ts) }
    public func readHighwater(_ stream: String) async throws -> Int? { try await cursor("read:" + stream) }
}
