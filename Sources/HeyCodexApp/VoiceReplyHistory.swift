import Foundation
import HeyCodexKit
import SQLite3

/// Reads completion metadata from ChatGPT's local history projection. An audible
/// acknowledgement can precede a delegated turn's answer by several seconds.
struct VoiceReplyHistory {
    struct Session {
        let threadID: String
        let id: String
        let startOrdinal: Int64
        let startedAt: Date
        let isClosed: Bool
    }

    let database: URL

    init(database: URL = ChatGPTVoiceKeybindings.codexHome.appendingPathComponent("thread_history_1.sqlite")) {
        self.database = database
    }

    /// Once a start is matched, follow its exact identity even if other calls
    /// appear in the same observation window.
    func session(observedAt: Date, threadID: String? = nil, matching tracked: Session? = nil,
                 openOnly: Bool = false) -> Session? {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, Self.sessionQuery, -1, &statement, nil) == SQLITE_OK else { return nil }

        sqlite3_bind_int64(statement, 1, Self.milliseconds(observedAt.addingTimeInterval(-8)))
        sqlite3_bind_int64(statement, 2, Self.milliseconds(observedAt.addingTimeInterval(12)))
        let copyString = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let thread = tracked?.threadID ?? threadID { sqlite3_bind_text(statement, 3, thread, -1, copyString) }
        if let tracked {
            sqlite3_bind_text(statement, 4, tracked.id, -1, copyString)
            sqlite3_bind_int64(statement, 5, tracked.startOrdinal)
        }
        sqlite3_bind_int(statement, 6, openOnly ? 1 : 0)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let thread = sqlite3_column_text(statement, 0), let id = sqlite3_column_text(statement, 1)
        else { return nil }
        let session = Session(threadID: String(cString: thread), id: String(cString: id),
                              startOrdinal: sqlite3_column_int64(statement, 2),
                              startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3) / 1_000),
                              isClosed: sqlite3_column_int(statement, 4) != 0)
        return sqlite3_step(statement) == SQLITE_DONE ? session : nil
    }

    func hasFinishedReply(threadID: String?, sessionObservedAt: Date, silenceSeconds: Int,
                          now: Date = .now) -> Bool {
        // A manually opened panel can be detected slightly after its session
        // starts. Require a unique, still-open session within that window.
        let firstStart = sessionObservedAt.addingTimeInterval(-8)
        let lastStart = sessionObservedAt.addingTimeInterval(12)
        let lastReply = now.addingTimeInterval(-Double(silenceSeconds))
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return false
        }

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, Self.query, -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        sqlite3_bind_int64(statement, 1, Self.milliseconds(firstStart))
        sqlite3_bind_int64(statement, 2, Self.milliseconds(lastStart))
        sqlite3_bind_int64(statement, 3, Self.milliseconds(lastReply))
        // sqlite3_step runs inside withCString so SQLite can borrow the ID.
        if let threadID {
            return threadID.withCString {
                guard sqlite3_bind_text(statement, 4, $0, -1, nil) == SQLITE_OK else { return false }
                return sqlite3_step(statement) == SQLITE_ROW
            }
        }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }

    private static let sessionQuery = """
        WITH candidates AS (
            SELECT started.thread_id, json_extract(started.item_json, '$.realtime_session_id') AS session_id,
                   started.rollout_ordinal, started.created_at_ms, EXISTS (
                       SELECT 1 FROM thread_realtime_items AS closed
                        WHERE closed.thread_id = started.thread_id
                          AND closed.rollout_ordinal > started.rollout_ordinal
                          AND closed.item_type = 'realtime_session_closed'
                          AND json_extract(closed.item_json, '$.realtime_session_id')
                            = json_extract(started.item_json, '$.realtime_session_id')
                   ) AS is_closed
              FROM thread_realtime_items AS started
             WHERE started.item_type = 'realtime_session_started'
               AND (?4 IS NOT NULL OR started.created_at_ms BETWEEN ?1 AND ?2)
               AND json_type(started.item_json, '$.realtime_session_id') = 'text'
               AND (?3 IS NULL OR started.thread_id = ?3)
               AND (?4 IS NULL OR json_extract(started.item_json, '$.realtime_session_id') = ?4)
               AND (?5 IS NULL OR started.rollout_ordinal = ?5)
        )
        SELECT thread_id, session_id, rollout_ordinal, created_at_ms, is_closed FROM candidates
         WHERE ?6 = 0 OR is_closed = 0
         LIMIT 2
        """

    private static let query = """
        WITH live_sessions AS (
            SELECT started.thread_id, started.rollout_ordinal,
                   json_extract(started.item_json, '$.realtime_session_id') AS session_id
              FROM thread_realtime_items AS started
             WHERE started.item_type = 'realtime_session_started'
               AND started.created_at_ms BETWEEN ?1 AND ?2
               AND (?4 IS NULL OR started.thread_id = ?4)
               AND json_type(started.item_json, '$.realtime_session_id') = 'text'
               AND NOT EXISTS (
                   SELECT 1 FROM thread_realtime_items AS closed
                    WHERE closed.thread_id = started.thread_id
                      AND closed.rollout_ordinal > started.rollout_ordinal
                      AND closed.item_type = 'realtime_session_closed'
                      AND json_extract(closed.item_json, '$.realtime_session_id')
                        = json_extract(started.item_json, '$.realtime_session_id')
               )
             LIMIT 2
        ), last_transcript AS (
            SELECT item.thread_id, item.rollout_ordinal, item.created_at_ms,
                   json_extract(item.item_json, '$.role') AS role
              FROM live_sessions AS current
              JOIN thread_realtime_items AS item ON item.thread_id = current.thread_id
             WHERE item.item_type = 'transcript_segment'
               AND item.rollout_ordinal > current.rollout_ordinal
               AND json_extract(item.item_json, '$.realtime_session_id') = current.session_id
             ORDER BY item.rollout_ordinal DESC
             LIMIT 1
        )
        SELECT 1 FROM last_transcript AS reply, live_sessions AS current
         WHERE (SELECT count(*) FROM live_sessions) = 1
           AND reply.role = 'assistant' AND reply.created_at_ms <= ?3
           AND NOT EXISTS (
               SELECT 1 FROM thread_turns AS turn
                WHERE turn.thread_id = current.thread_id
                  AND turn.rollout_ordinal > current.rollout_ordinal
                  AND (turn.status = 'inProgress' OR turn.rollout_end_ordinal IS NULL
                       OR turn.rollout_end_ordinal >= reply.rollout_ordinal)
           )
        """
}
