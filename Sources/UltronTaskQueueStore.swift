import CryptoKit
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct UltronTaskRecord: Codable, Sendable, Equatable {
    public let id: String
    public var title: String
    public var repository: String?
    public var prompt: String?
    public var provider: String?
    public var seatName: String?
    public var rigName: String?
    public var workspaceId: String?
    public var surfaceId: String?
    public var state: UltronWorkState
    public var statusDetail: String?
    public let createdAt: Double
    public var updatedAt: Double
    public var links: [String: String]

    public init(
        id: String,
        title: String,
        repository: String? = nil,
        prompt: String? = nil,
        provider: String? = nil,
        seatName: String? = nil,
        rigName: String? = nil,
        workspaceId: String? = nil,
        surfaceId: String? = nil,
        state: UltronWorkState,
        statusDetail: String? = nil,
        createdAt: Double,
        updatedAt: Double,
        links: [String: String] = [:]
    ) {
        self.id = id
        self.title = title
        self.repository = repository
        self.prompt = prompt
        self.provider = provider
        self.seatName = seatName
        self.rigName = rigName
        self.workspaceId = workspaceId
        self.surfaceId = surfaceId
        self.state = state
        self.statusDetail = statusDetail
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.links = links
    }

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "title": title,
            "state": state.rawValue,
            "createdAt": createdAt,
            "updatedAt": updatedAt,
            "links": links,
        ]
        if let repository { dict["repository"] = repository }
        if let prompt { dict["prompt"] = prompt }
        if let provider { dict["provider"] = provider }
        if let seatName { dict["seatName"] = seatName }
        if let rigName { dict["rigName"] = rigName }
        if let workspaceId { dict["workspaceId"] = workspaceId }
        if let surfaceId { dict["surfaceId"] = surfaceId }
        if let statusDetail { dict["statusDetail"] = statusDetail }
        return dict
    }
}

public struct UltronSeatRecord: Codable, Sendable, Equatable {
    public let surfaceId: String
    public var rigName: String?
    public var seatName: String
    public var seatRole: String?
    public var provider: String?
    public var workspaceId: String?
    public var state: UltronWorkState
    public var taskId: String?
    public var detail: String?
    public var updatedAt: Double

    public init(
        surfaceId: String,
        rigName: String? = nil,
        seatName: String,
        seatRole: String? = nil,
        provider: String? = nil,
        workspaceId: String? = nil,
        state: UltronWorkState,
        taskId: String? = nil,
        detail: String? = nil,
        updatedAt: Double
    ) {
        self.surfaceId = surfaceId
        self.rigName = rigName
        self.seatName = seatName
        self.seatRole = seatRole
        self.provider = provider
        self.workspaceId = workspaceId
        self.state = state
        self.taskId = taskId
        self.detail = detail
        self.updatedAt = updatedAt
    }

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "surfaceId": surfaceId,
            "seatName": seatName,
            "state": state.rawValue,
            "updatedAt": updatedAt,
        ]
        if let rigName { dict["rigName"] = rigName }
        if let seatRole { dict["seatRole"] = seatRole }
        if let provider { dict["provider"] = provider }
        if let workspaceId { dict["workspaceId"] = workspaceId }
        if let taskId { dict["taskId"] = taskId }
        if let detail { dict["detail"] = detail }
        return dict
    }
}

public final class UltronTaskQueueStore: @unchecked Sendable {
    public static let shared = UltronTaskQueueStore()

    private static let maxEventLogRows = 500

    public let databaseURL: URL

    private let queue = DispatchQueue(label: "com.darkroom.programa.ultron.sqlite")
    private let callbackLock = NSLock()
    private var _onEnvelope: ((UltronEventEnvelope) -> Void)?
    private var db: OpaquePointer?

    public var onEnvelope: ((UltronEventEnvelope) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onEnvelope
        }
        set {
            callbackLock.lock()
            _onEnvelope = newValue
            callbackLock.unlock()
        }
    }

    public convenience init() {
        self.init(databaseURL: Self.defaultDatabaseURL())
    }

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
        queue.sync {
            self.openAndInitializeLocked()
        }
    }

    deinit {
        if let handle = db {
            sqlite3_close_v2(handle)
            db = nil
        }
    }

    public static func defaultDatabaseURL() -> URL {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.darkroom.programa"
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return baseDir
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent("ultron-tasks.sqlite", isDirectory: false)
    }

    // MARK: - Tasks

    struct Creation: Encodable {
        var id: String?
        let title: String
        var source: String?
        var repository: String?
        var prompt: String?
        var provider: String?
        var seatName: String?
        var rigName: String?
        var workspaceId: String?
        var surfaceId: String?
        var initialState: UltronWorkState = .working
        var statusDetail: String?
        var links: [String: String] = [:]

        func digest() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return Data(SHA256.hash(data: try encoder.encode(self))).base64EncodedString()
        }
    }

    enum CreationError: Error { case conflict, persistence }

    private enum CreationMode {
        case enqueue
        case create(eventId: String?)
    }

    func createTask(_ request: Creation, eventId: String? = nil) throws -> UltronTaskRecord {
        if let id = request.id, id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || id.contains("\0") {
            throw CreationError.conflict
        }
        if let eventId {
            guard !eventId.isEmpty, eventId.unicodeScalars.count <= 128,
                  eventId == eventId.trimmingCharacters(in: .whitespacesAndNewlines),
                  eventId.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw CreationError.conflict
            }
        }
        return try persistTask(request, mode: .create(eventId: eventId))
    }

    @discardableResult
    public func enqueueTask(
        id: String = UUID().uuidString,
        title: String,
        repository: String? = nil,
        prompt: String? = nil,
        provider: String? = nil,
        seatName: String? = nil,
        rigName: String? = nil,
        workspaceId: String? = nil,
        surfaceId: String? = nil,
        initialState: UltronWorkState = .working,
        statusDetail: String? = nil,
        links: [String: String] = [:]
    ) -> UltronTaskRecord? {
        try? persistTask(Creation(
            id: id, title: title, repository: repository, prompt: prompt, provider: provider,
            seatName: seatName, rigName: rigName, workspaceId: workspaceId, surfaceId: surfaceId,
            initialState: initialState, statusDetail: statusDetail, links: links
        ), mode: .enqueue)
    }

    private func persistTask(_ request: Creation, mode: CreationMode) throws -> UltronTaskRecord {
        guard request.id?.contains("\0") != true else { throw CreationError.conflict }
        let (record, envelopes): (UltronTaskRecord, [UltronEventEnvelope]) = try queue.sync {
            guard executeLocked("BEGIN IMMEDIATE") else { throw CreationError.persistence }
            defer { if sqlite3_get_autocommit(db) == 0 { executeLocked("ROLLBACK") } }

            let id = request.id ?? UUID().uuidString
            if case .create(let eventId?) = mode,
               let replay = try claimCreationLocked(eventId: eventId, taskId: id, digest: request.digest()) {
                return (replay, [])
            }
            let now = Date().timeIntervalSince1970
            let record = UltronTaskRecord(
                id: id,
                title: request.title,
                repository: request.repository,
                prompt: request.prompt,
                provider: request.provider,
                seatName: request.seatName,
                rigName: request.rigName,
                workspaceId: request.workspaceId,
                surfaceId: request.surfaceId,
                state: request.initialState,
                statusDetail: UltronEventEnvelope.sanitizeMetadataBody(request.statusDetail),
                createdAt: now,
                updatedAt: now,
                links: request.links
            )

            switch mode {
            case .create: try writeTaskLocked(record, operation: .create)
            case .enqueue: try writeTaskLocked(record, operation: .enqueue)
            }

            let envelope = UltronEventEnvelope(
                source: "programa.ultron",
                kind: .taskUpdate,
                taskId: record.id,
                status: record.state.rawValue,
                title: record.title,
                body: record.statusDetail,
                links: record.links
            )
            guard insertEnvelopeLocked(envelope), executeLocked("COMMIT") else { throw CreationError.persistence }
            return (record, [envelope])
        }

        notifyEnvelopes(envelopes)
        return record
    }

    // Receipts outlive the bounded event log. The write transaction serializes
    // lookup and insertion across independent connections to the same queue.
    private func claimCreationLocked(eventId: String, taskId: String, digest: String) throws -> UltronTaskRecord? {
        let query = "SELECT task_id, payload_digest FROM ultron_create_receipts WHERE event_id = ?"
        var lookup: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &lookup, nil) == SQLITE_OK, let lookup else {
            throw CreationError.persistence
        }
        defer { sqlite3_finalize(lookup) }
        bindText(lookup, index: 1, value: eventId)
        switch sqlite3_step(lookup) {
        case SQLITE_ROW:
            guard columnText(lookup, index: 1) == digest else { throw CreationError.conflict }
            guard let originalId = columnText(lookup, index: 0), let original = getTaskLocked(id: originalId) else {
                throw CreationError.persistence
            }
            return original
        case SQLITE_DONE: break
        default: throw CreationError.persistence
        }
        let sql = "INSERT INTO ultron_create_receipts (event_id, task_id, payload_digest) VALUES (?, ?, ?)"
        var insert: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &insert, nil) == SQLITE_OK, let insert else {
            throw CreationError.persistence
        }
        defer { sqlite3_finalize(insert) }
        bindText(insert, index: 1, value: eventId)
        bindText(insert, index: 2, value: taskId)
        bindText(insert, index: 3, value: digest)
        switch sqlite3_step(insert) {
        case SQLITE_DONE: return nil
        case SQLITE_CONSTRAINT: throw CreationError.conflict
        default: throw CreationError.persistence
        }
    }

    @discardableResult
    public func transitionTask(
        id: String,
        to newState: UltronWorkState,
        detail: String? = nil,
        links: [String: String]? = nil,
        source: String = "programa.ultron"
    ) -> UltronTaskRecord? {
        let result: (UltronTaskRecord, [UltronEventEnvelope])? = queue.sync {
            guard db != nil else { return nil }
            return transitionTaskLocked(id: id, to: newState, detail: detail, links: links, source: source)
        }

        guard let (record, envelopes) = result else { return nil }
        notifyEnvelopes(envelopes)
        return record
    }

    public func getTask(id: String) -> UltronTaskRecord? {
        queue.sync {
            guard db != nil else { return nil }
            return getTaskLocked(id: id)
        }
    }

    public func listTasks(
        state: UltronWorkState? = nil,
        seatName: String? = nil,
        limit: Int = 100
    ) -> [UltronTaskRecord] {
        queue.sync {
            guard let db else { return [] }
            let clampedLimit = max(1, min(limit, Int(Int32.max)))

            func read(_ sql: String, window: Int32? = nil) -> [UltronTaskRecord] {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    return []
                }
                defer { sqlite3_finalize(stmt) }

                var idx: Int32 = 1
                if let state {
                    bindText(stmt, index: idx, value: state.rawValue)
                    idx += 1
                }
                if let seatName {
                    bindText(stmt, index: idx, value: seatName)
                    idx += 1
                }
                sqlite3_bind_int(stmt, idx, Int32(clampedLimit))
                if let window { sqlite3_bind_int(stmt, idx + 1, window) }

                var records: [UltronTaskRecord] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let record = readTaskRow(stmt) {
                        records.append(record)
                    }
                }
                return records
            }

            var sql = """
                SELECT id, title, repository, prompt, provider, seat_name, rig_name,
                       workspace_id, surface_id, state, status_detail, created_at, updated_at, links_json
                FROM ultron_tasks
                """
            if state != nil, seatName == nil, clampedLimit <= 500 {
                // Only probe recent tasks when sorting the matching state would touch at
                // least as many rows. Exclude the entire cutoff timestamp so a tie never
                // straddles the window. A missing index or incomplete page falls through.
                let window = min(clampedLimit * 32, 4096)
                let recent = read("""
                    WITH candidates AS MATERIALIZED (
                        SELECT rowid FROM ultron_tasks INDEXED BY idx_ultron_tasks_updated_at
                        WHERE state = ?1 AND updated_at > CASE WHEN EXISTS (
                            SELECT 1 FROM ultron_tasks INDEXED BY idx_ultron_tasks_state
                            WHERE state = ?1 LIMIT 1 OFFSET ?3 - 1
                        ) THEN (
                            SELECT updated_at FROM ultron_tasks
                            ORDER BY updated_at DESC LIMIT 1 OFFSET ?3
                        ) END
                        ORDER BY updated_at DESC, rowid LIMIT ?2
                    )
                    \(sql)
                    WHERE rowid IN candidates AND (SELECT count(*) FROM candidates) = ?2
                    ORDER BY updated_at DESC, rowid
                    """, window: Int32(window))
                if recent.count == clampedLimit { return recent }
            }

            var clauses: [String] = []
            if state != nil { clauses.append("state = ?") }
            if seatName != nil { clauses.append("seat_name = ?") }
            if !clauses.isEmpty {
                sql += " WHERE " + clauses.joined(separator: " AND ")
            }
            return read(sql + " ORDER BY updated_at DESC LIMIT ?")
        }
    }

    public func countsByState() -> [String: Int] {
        queue.sync {
            countsByStateLocked()
        }
    }

    // MARK: - Seats

    @discardableResult
    public func upsertSeatState(
        surfaceId: String,
        rigName: String? = nil,
        seatName: String,
        seatRole: String? = nil,
        provider: String? = nil,
        workspaceId: String? = nil,
        state: UltronWorkState,
        taskId: String? = nil,
        detail: String? = nil,
        source: String = "programa.rig"
    ) -> UltronSeatRecord? {
        let result: (UltronSeatRecord, [UltronEventEnvelope])? = queue.sync {
            guard db != nil else { return nil }
            let existing = getSeatLocked(surfaceId: surfaceId)
            let sanitizedDetail = UltronEventEnvelope.sanitizeMetadataBody(detail)
            let now = Date().timeIntervalSince1970

            let record = UltronSeatRecord(
                surfaceId: surfaceId,
                rigName: rigName ?? existing?.rigName,
                seatName: seatName,
                seatRole: seatRole ?? existing?.seatRole,
                provider: provider ?? existing?.provider,
                workspaceId: workspaceId ?? existing?.workspaceId,
                state: state,
                taskId: taskId ?? existing?.taskId,
                detail: sanitizedDetail ?? (existing?.state == state ? existing?.detail : nil),
                updatedAt: now
            )

            guard upsertSeatLocked(record) else {
                return nil
            }

            var envelopes: [UltronEventEnvelope] = []
            let changed = existing == nil || existing?.state != record.state || existing?.detail != record.detail
            if changed {
                var links: [String: String] = ["surfaceId": record.surfaceId]
                if let workspaceId = record.workspaceId { links["workspaceId"] = workspaceId }
                if let rigName = record.rigName { links["rig"] = rigName }
                let envelope = UltronEventEnvelope(
                    source: source,
                    kind: .seatState,
                    taskId: record.taskId,
                    status: record.state.rawValue,
                    title: record.seatName,
                    body: record.detail,
                    links: links
                )
                insertEnvelopeLocked(envelope)
                envelopes.append(envelope)
            }
            return (record, envelopes)
        }

        guard let (record, envelopes) = result else { return nil }
        notifyEnvelopes(envelopes)
        syncSeatScopes(
            surfaceId: record.surfaceId,
            seatName: record.seatName,
            workspaceId: record.workspaceId,
            state: record.state
        )
        return record
    }

    @discardableResult
    public func noteSurfaceActivity(
        surfaceId: String,
        state: UltronWorkState,
        detail: String? = nil,
        source: String = "programa.hook"
    ) -> UltronSeatRecord? {
        let result: (UltronSeatRecord?, [UltronEventEnvelope]) = queue.sync {
            guard db != nil else { return (nil, []) }
            let sanitizedDetail = UltronEventEnvelope.sanitizeMetadataBody(detail)
            var envelopes: [UltronEventEnvelope] = []
            var updatedSeat: UltronSeatRecord?
            var linkedTaskId: String?

            if var seat = getSeatLocked(surfaceId: surfaceId) {
                linkedTaskId = seat.taskId
                let stateChanged = seat.state != state
                let canMove = !stateChanged || UltronWorkState.canTransition(from: seat.state, to: state)
                if canMove {
                    let nextDetail = sanitizedDetail ?? (stateChanged ? nil : seat.detail)
                    let detailChanged = seat.detail != nextDetail
                    if stateChanged || detailChanged {
                        seat.state = state
                        seat.detail = nextDetail
                        seat.updatedAt = Date().timeIntervalSince1970
                        if upsertSeatLocked(seat) {
                            var links: [String: String] = ["surfaceId": seat.surfaceId]
                            if let workspaceId = seat.workspaceId { links["workspaceId"] = workspaceId }
                            if let rigName = seat.rigName { links["rig"] = rigName }
                            let envelope = UltronEventEnvelope(
                                source: source,
                                kind: .seatState,
                                taskId: seat.taskId,
                                status: seat.state.rawValue,
                                title: seat.seatName,
                                body: seat.detail,
                                links: links
                            )
                            insertEnvelopeLocked(envelope)
                            envelopes.append(envelope)
                        }
                    }
                }
                updatedSeat = seat
            }

            let targetTaskId = linkedTaskId ?? findLatestTaskIdForSurfaceLocked(surfaceId: surfaceId)
            if let targetTaskId,
               let (_, taskEnvelopes) = transitionTaskLocked(
                   id: targetTaskId,
                   to: state,
                   detail: sanitizedDetail,
                   links: nil,
                   source: source
               )
            {
                envelopes.append(contentsOf: taskEnvelopes)
            }

            return (updatedSeat, envelopes)
        }

        notifyEnvelopes(result.1)
        syncSeatScopes(
            surfaceId: surfaceId,
            seatName: result.0?.seatName,
            workspaceId: result.0?.workspaceId,
            state: state
        )
        return result.0
    }

    @discardableResult
    public func removeSeat(
        surfaceId: String,
        finalState: UltronWorkState = .done
    ) -> UltronSeatRecord? {
        let resolvedFinalState: UltronWorkState = finalState.isTerminal ? finalState : .done
        let result: (UltronSeatRecord, [UltronEventEnvelope])? = queue.sync {
            guard db != nil, var seat = getSeatLocked(surfaceId: surfaceId) else {
                return nil
            }
            seat.state = resolvedFinalState
            seat.updatedAt = Date().timeIntervalSince1970
            guard upsertSeatLocked(seat) else {
                return nil
            }

            var links: [String: String] = ["surfaceId": seat.surfaceId]
            if let workspaceId = seat.workspaceId { links["workspaceId"] = workspaceId }
            if let rigName = seat.rigName { links["rig"] = rigName }
            let envelope = UltronEventEnvelope(
                source: "programa.rig",
                kind: .seatState,
                taskId: seat.taskId,
                status: seat.state.rawValue,
                title: seat.seatName,
                body: seat.detail,
                links: links
            )
            insertEnvelopeLocked(envelope)
            return (seat, [envelope])
        }

        guard let (record, envelopes) = result else { return nil }
        notifyEnvelopes(envelopes)
        syncSeatScopes(
            surfaceId: record.surfaceId,
            seatName: record.seatName,
            workspaceId: record.workspaceId,
            state: record.state
        )
        return record
    }

    public func listSeats(includeTerminal: Bool = false) -> [UltronSeatRecord] {
        queue.sync {
            guard let db else { return [] }
            let sql: String
            if includeTerminal {
                sql = """
                    SELECT surface_id, rig_name, seat_name, seat_role, provider, workspace_id,
                           state, task_id, detail, updated_at
                    FROM ultron_seat_states
                    ORDER BY updated_at DESC
                    """
            } else {
                sql = """
                    SELECT surface_id, rig_name, seat_name, seat_role, provider, workspace_id,
                           state, task_id, detail, updated_at
                    FROM ultron_seat_states
                    WHERE state NOT IN ('done', 'failed')
                    ORDER BY updated_at DESC
                    """
            }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return []
            }
            defer { sqlite3_finalize(stmt) }

            var seats: [UltronSeatRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let seat = readSeatRow(stmt) {
                    seats.append(seat)
                }
            }
            return seats
        }
    }

    // MARK: - Event Log & Health

    public func recordEnvelope(_ envelope: UltronEventEnvelope) {
        let stored: Bool = queue.sync {
            guard db != nil else { return false }
            return insertEnvelopeLocked(envelope)
        }
        if stored {
            notifyEnvelopes([envelope])
        }
    }

    public func recentEnvelopes(afterId: String? = nil, limit: Int = 100) -> [UltronEventEnvelope] {
        queue.sync {
            guard let db else { return [] }
            let clampedLimit = max(1, limit)

            if let afterId, !afterId.isEmpty, let afterSeq = lookupEventSeqLocked(id: afterId) {
                let sql = """
                    SELECT id, source, kind, ts, task_id, status, title, body, links_json
                    FROM ultron_event_log
                    WHERE seq > ?
                    ORDER BY seq ASC
                    LIMIT ?
                    """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    return []
                }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, afterSeq)
                sqlite3_bind_int(stmt, 2, Int32(clampedLimit))
                return readEnvelopes(stmt)
            }

            let sql = """
                SELECT id, source, kind, ts, task_id, status, title, body, links_json
                FROM (
                    SELECT seq, id, source, kind, ts, task_id, status, title, body, links_json
                    FROM ultron_event_log
                    ORDER BY seq DESC
                    LIMIT ?
                )
                ORDER BY seq ASC
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return []
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(clampedLimit))
            return readEnvelopes(stmt)
        }
    }

    public func healthSnapshot() -> [String: Any] {
        queue.sync {
            let isOpen = db != nil
            let counts = countsByStateLocked()
            let activeSeats = countScalarLocked("SELECT COUNT(*) FROM ultron_seat_states WHERE state NOT IN ('done', 'failed')")
            let eventCount = countScalarLocked("SELECT COUNT(*) FROM ultron_event_log")
            return [
                "databasePath": databaseURL.path,
                "ok": isOpen,
                "counts": counts,
                "activeSeats": activeSeats,
                "eventCount": eventCount,
            ]
        }
    }

    // MARK: - Private SQLite Implementation

    private func openAndInitializeLocked() {
        let dir = databaseURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return
        }
        db = handle

        executeLocked("PRAGMA journal_mode=WAL;")
        executeLocked("PRAGMA synchronous=NORMAL;")
        executeLocked("PRAGMA busy_timeout=5000;")

        executeLocked("""
            CREATE TABLE IF NOT EXISTS ultron_tasks (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                repository TEXT,
                prompt TEXT,
                provider TEXT,
                seat_name TEXT,
                rig_name TEXT,
                workspace_id TEXT,
                surface_id TEXT,
                state TEXT NOT NULL,
                status_detail TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                links_json TEXT NOT NULL DEFAULT '{}'
            );
            """)
        executeLocked("CREATE INDEX IF NOT EXISTS idx_ultron_tasks_state ON ultron_tasks(state);")
        executeLocked("CREATE INDEX IF NOT EXISTS idx_ultron_tasks_seat_name ON ultron_tasks(seat_name);")
        executeLocked("CREATE INDEX IF NOT EXISTS idx_ultron_tasks_surface_id ON ultron_tasks(surface_id);")
        executeLocked("CREATE INDEX IF NOT EXISTS idx_ultron_tasks_updated_at ON ultron_tasks(updated_at);")

        executeLocked("""
            CREATE TABLE IF NOT EXISTS ultron_create_receipts (
                event_id TEXT PRIMARY KEY NOT NULL,
                task_id TEXT NOT NULL UNIQUE,
                payload_digest TEXT NOT NULL
            );
            """)

        executeLocked("""
            CREATE TABLE IF NOT EXISTS ultron_seat_states (
                surface_id TEXT PRIMARY KEY,
                rig_name TEXT,
                seat_name TEXT NOT NULL,
                seat_role TEXT,
                provider TEXT,
                workspace_id TEXT,
                state TEXT NOT NULL,
                task_id TEXT,
                detail TEXT,
                updated_at REAL NOT NULL
            );
            """)
        executeLocked("CREATE INDEX IF NOT EXISTS idx_ultron_seat_states_state ON ultron_seat_states(state);")
        executeLocked("CREATE INDEX IF NOT EXISTS idx_ultron_seat_states_updated_at ON ultron_seat_states(updated_at);")

        executeLocked("""
            CREATE TABLE IF NOT EXISTS ultron_event_log (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                source TEXT NOT NULL,
                kind TEXT NOT NULL,
                ts TEXT NOT NULL,
                task_id TEXT,
                status TEXT,
                title TEXT NOT NULL,
                body TEXT,
                links_json TEXT NOT NULL DEFAULT '{}'
            );
            """)
        executeLocked("CREATE INDEX IF NOT EXISTS idx_ultron_event_log_id ON ultron_event_log(id);")
    }

    @discardableResult
    private func executeLocked(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func transitionTaskLocked(
        id: String,
        to newState: UltronWorkState,
        detail: String?,
        links: [String: String]?,
        source: String
    ) -> (UltronTaskRecord, [UltronEventEnvelope])? {
        guard var existing = getTaskLocked(id: id) else {
            return nil
        }

        let sanitizedDetail = UltronEventEnvelope.sanitizeMetadataBody(detail)
        var mergedLinks = existing.links
        if let links {
            mergedLinks.merge(links) { _, new in new }
        }

        if existing.state == newState {
            let nextDetail = sanitizedDetail ?? existing.statusDetail
            let changed = nextDetail != existing.statusDetail || mergedLinks != existing.links
            guard changed else {
                return (existing, [])
            }
            existing.statusDetail = nextDetail
            existing.links = mergedLinks
            existing.updatedAt = Date().timeIntervalSince1970
            do { try writeTaskLocked(existing, operation: .transition) } catch { return nil }
            let envelope = UltronEventEnvelope(
                source: source,
                kind: .taskUpdate,
                taskId: existing.id,
                status: existing.state.rawValue,
                title: existing.title,
                body: existing.statusDetail,
                links: existing.links
            )
            insertEnvelopeLocked(envelope)
            return (existing, [envelope])
        }

        guard UltronWorkState.canTransition(from: existing.state, to: newState) else {
            return nil
        }

        existing.state = newState
        existing.statusDetail = sanitizedDetail ?? existing.statusDetail
        existing.links = mergedLinks
        existing.updatedAt = Date().timeIntervalSince1970

        do { try writeTaskLocked(existing, operation: .transition) } catch { return nil }

        var envelopes: [UltronEventEnvelope] = []
        let updateEnvelope = UltronEventEnvelope(
            source: source,
            kind: .taskUpdate,
            taskId: existing.id,
            status: existing.state.rawValue,
            title: existing.title,
            body: existing.statusDetail,
            links: existing.links
        )
        insertEnvelopeLocked(updateEnvelope)
        envelopes.append(updateEnvelope)

        if newState == .waitingForHuman {
            let inputEnvelope = UltronEventEnvelope(
                source: source,
                kind: .needsInput,
                taskId: existing.id,
                status: existing.state.rawValue,
                title: existing.title,
                body: existing.statusDetail,
                links: existing.links
            )
            insertEnvelopeLocked(inputEnvelope)
            envelopes.append(inputEnvelope)
        }

        return (existing, envelopes)
    }

    private enum TaskWrite { case create, enqueue, transition }

    private func writeTaskLocked(_ record: UltronTaskRecord, operation: TaskWrite) throws {
        guard let db else { throw CreationError.persistence }
        var sql = """
            INSERT INTO ultron_tasks (
                id, title, repository, prompt, provider, seat_name, rig_name,
                workspace_id, surface_id, state, status_detail, created_at, updated_at, links_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        if operation == .create {
            // SQLite must enforce uniqueness even if the existing task cannot be decoded.
            sql += " ON CONFLICT(id) DO NOTHING"
        } else {
            sql += """

                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    repository = excluded.repository,
                    prompt = excluded.prompt,
                    provider = excluded.provider,
                    seat_name = excluded.seat_name,
                    rig_name = excluded.rig_name,
                    workspace_id = excluded.workspace_id,
                    surface_id = excluded.surface_id,
                    state = excluded.state,
                    status_detail = excluded.status_detail,
                    updated_at = excluded.updated_at,
                    links_json = excluded.links_json
                """
            if operation == .enqueue {
                sql += " WHERE NOT EXISTS (SELECT 1 FROM ultron_create_receipts WHERE task_id = excluded.id)"
            }
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CreationError.persistence
        }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: record.id)
        bindText(stmt, index: 2, value: record.title)
        bindOptionalText(stmt, index: 3, value: record.repository)
        bindOptionalText(stmt, index: 4, value: record.prompt)
        bindOptionalText(stmt, index: 5, value: record.provider)
        bindOptionalText(stmt, index: 6, value: record.seatName)
        bindOptionalText(stmt, index: 7, value: record.rigName)
        bindOptionalText(stmt, index: 8, value: record.workspaceId)
        bindOptionalText(stmt, index: 9, value: record.surfaceId)
        bindText(stmt, index: 10, value: record.state.rawValue)
        bindOptionalText(stmt, index: 11, value: record.statusDetail)
        sqlite3_bind_double(stmt, 12, record.createdAt)
        sqlite3_bind_double(stmt, 13, record.updatedAt)
        bindText(stmt, index: 14, value: encodeLinks(record.links))

        guard sqlite3_step(stmt) == SQLITE_DONE else { throw CreationError.persistence }
        guard sqlite3_changes(db) == 1 else { throw CreationError.conflict }
    }

    private func getTaskLocked(id: String) -> UltronTaskRecord? {
        guard let db, !id.contains("\0") else { return nil }
        let sql = """
            SELECT id, title, repository, prompt, provider, seat_name, rig_name,
                   workspace_id, surface_id, state, status_detail, created_at, updated_at, links_json
            FROM ultron_tasks
            WHERE id = ?
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: id)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        return readTaskRow(stmt)
    }

    private func findLatestTaskIdForSurfaceLocked(surfaceId: String) -> String? {
        guard let db else { return nil }
        let sql = """
            SELECT id FROM ultron_tasks
            WHERE surface_id = ?
            ORDER BY updated_at DESC
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: surfaceId)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        return columnText(stmt, index: 0)
    }

    private func upsertSeatLocked(_ record: UltronSeatRecord) -> Bool {
        guard let db else { return false }
        let sql = """
            INSERT INTO ultron_seat_states (
                surface_id, rig_name, seat_name, seat_role, provider, workspace_id,
                state, task_id, detail, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(surface_id) DO UPDATE SET
                rig_name = excluded.rig_name,
                seat_name = excluded.seat_name,
                seat_role = excluded.seat_role,
                provider = excluded.provider,
                workspace_id = excluded.workspace_id,
                state = excluded.state,
                task_id = excluded.task_id,
                detail = excluded.detail,
                updated_at = excluded.updated_at
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: record.surfaceId)
        bindOptionalText(stmt, index: 2, value: record.rigName)
        bindText(stmt, index: 3, value: record.seatName)
        bindOptionalText(stmt, index: 4, value: record.seatRole)
        bindOptionalText(stmt, index: 5, value: record.provider)
        bindOptionalText(stmt, index: 6, value: record.workspaceId)
        bindText(stmt, index: 7, value: record.state.rawValue)
        bindOptionalText(stmt, index: 8, value: record.taskId)
        bindOptionalText(stmt, index: 9, value: record.detail)
        sqlite3_bind_double(stmt, 10, record.updatedAt)

        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func getSeatLocked(surfaceId: String) -> UltronSeatRecord? {
        guard let db else { return nil }
        let sql = """
            SELECT surface_id, rig_name, seat_name, seat_role, provider, workspace_id,
                   state, task_id, detail, updated_at
            FROM ultron_seat_states
            WHERE surface_id = ?
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: surfaceId)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        return readSeatRow(stmt)
    }

    @discardableResult
    private func insertEnvelopeLocked(_ envelope: UltronEventEnvelope) -> Bool {
        guard let db else { return false }
        let sql = """
            INSERT INTO ultron_event_log (
                id, source, kind, ts, task_id, status, title, body, links_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO NOTHING
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: envelope.id)
        bindText(stmt, index: 2, value: envelope.source)
        bindText(stmt, index: 3, value: envelope.kind.rawValue)
        bindText(stmt, index: 4, value: envelope.ts)
        bindOptionalText(stmt, index: 5, value: envelope.taskId)
        bindOptionalText(stmt, index: 6, value: envelope.status)
        bindText(stmt, index: 7, value: envelope.title)
        bindOptionalText(stmt, index: 8, value: envelope.body)
        bindText(stmt, index: 9, value: encodeLinks(envelope.links))

        guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            return false
        }

        pruneEventLogLocked()
        return true
    }

    private func pruneEventLogLocked() {
        let sql = """
            DELETE FROM ultron_event_log
            WHERE seq NOT IN (
                SELECT seq FROM ultron_event_log
                ORDER BY seq DESC
                LIMIT \(Self.maxEventLogRows)
            );
            """
        executeLocked(sql)
    }

    private func lookupEventSeqLocked(id: String) -> Int64? {
        guard let db else { return nil }
        let sql = "SELECT seq FROM ultron_event_log WHERE id = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: id)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        return sqlite3_column_int64(stmt, 0)
    }

    private func countsByStateLocked() -> [String: Int] {
        var counts: [String: Int] = [:]
        for state in UltronWorkState.allCases {
            counts[state.rawValue] = 0
        }
        guard let db else { return counts }
        let sql = "SELECT state, COUNT(*) FROM ultron_tasks GROUP BY state"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return counts
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let key = columnText(stmt, index: 0) {
                counts[key] = Int(sqlite3_column_int64(stmt, 1))
            }
        }
        return counts
    }

    private func countScalarLocked(_ sql: String) -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func syncSeatScopes(
        surfaceId: String,
        seatName: String?,
        workspaceId: String?,
        state: UltronWorkState
    ) {
        let panelId = UUID(uuidString: surfaceId)
        let workspaceUUID = workspaceId.flatMap(UUID.init)

        if state.isTerminal {
            let reason = "seat.\(state.rawValue)"
            SeatScopeRegistry.shared.reap(seatId: surfaceId, reason: reason)
            if let seatName, seatName != surfaceId {
                SeatScopeRegistry.shared.reap(seatId: seatName, reason: reason)
            }
            if let panelId {
                SeatScopeRegistry.shared.reap(panelId: panelId, reason: reason)
            }
            return
        }

        SeatScopeRegistry.shared.openScope(
            forSeatId: surfaceId,
            panelId: panelId,
            workspaceId: workspaceUUID
        )
        if let seatName, seatName != surfaceId {
            SeatScopeRegistry.shared.openScope(
                forSeatId: seatName,
                panelId: panelId,
                workspaceId: workspaceUUID
            )
        }
    }

    private func notifyEnvelopes(_ envelopes: [UltronEventEnvelope]) {
        guard !envelopes.isEmpty, let callback = onEnvelope else {
            return
        }
        for envelope in envelopes {
            callback(envelope)
        }
    }

    // MARK: - Row Decoding & Binding Helpers

    private func readTaskRow(_ stmt: OpaquePointer) -> UltronTaskRecord? {
        guard
            let id = columnText(stmt, index: 0),
            let title = columnText(stmt, index: 1),
            let stateRaw = columnText(stmt, index: 9),
            let state = UltronWorkState(rawValue: stateRaw)
        else {
            return nil
        }
        return UltronTaskRecord(
            id: id,
            title: title,
            repository: columnText(stmt, index: 2),
            prompt: columnText(stmt, index: 3),
            provider: columnText(stmt, index: 4),
            seatName: columnText(stmt, index: 5),
            rigName: columnText(stmt, index: 6),
            workspaceId: columnText(stmt, index: 7),
            surfaceId: columnText(stmt, index: 8),
            state: state,
            statusDetail: columnText(stmt, index: 10),
            createdAt: sqlite3_column_double(stmt, 11),
            updatedAt: sqlite3_column_double(stmt, 12),
            links: decodeLinks(columnText(stmt, index: 13))
        )
    }

    private func readSeatRow(_ stmt: OpaquePointer) -> UltronSeatRecord? {
        guard
            let surfaceId = columnText(stmt, index: 0),
            let seatName = columnText(stmt, index: 2),
            let stateRaw = columnText(stmt, index: 6),
            let state = UltronWorkState(rawValue: stateRaw)
        else {
            return nil
        }
        return UltronSeatRecord(
            surfaceId: surfaceId,
            rigName: columnText(stmt, index: 1),
            seatName: seatName,
            seatRole: columnText(stmt, index: 3),
            provider: columnText(stmt, index: 4),
            workspaceId: columnText(stmt, index: 5),
            state: state,
            taskId: columnText(stmt, index: 7),
            detail: columnText(stmt, index: 8),
            updatedAt: sqlite3_column_double(stmt, 9)
        )
    }

    private func readEnvelopes(_ stmt: OpaquePointer) -> [UltronEventEnvelope] {
        var result: [UltronEventEnvelope] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let id = columnText(stmt, index: 0),
                let source = columnText(stmt, index: 1),
                let kindRaw = columnText(stmt, index: 2),
                let kind = UltronEventKind(rawValue: kindRaw),
                let ts = columnText(stmt, index: 3),
                let title = columnText(stmt, index: 6)
            else {
                continue
            }
            let envelope = UltronEventEnvelope(
                id: id,
                source: source,
                kind: kind,
                ts: ts,
                taskId: columnText(stmt, index: 4),
                status: columnText(stmt, index: 5),
                title: title,
                body: columnText(stmt, index: 7),
                links: decodeLinks(columnText(stmt, index: 8))
            )
            result.append(envelope)
        }
        return result
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cString = sqlite3_column_text(stmt, index)
        else {
            return nil
        }
        return String(cString: cString)
    }

    private func encodeLinks(_ links: [String: String]) -> String {
        guard !links.isEmpty else { return "{}" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(links),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    private func decodeLinks(_ json: String?) -> [String: String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }
        return decoded
    }
}
