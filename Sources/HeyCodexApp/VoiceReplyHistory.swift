import Foundation
import HeyCodexKit
import SQLite3

/// Reads completion metadata from ChatGPT's local history projection. An audible
/// acknowledgement can precede a delegated turn's answer by several seconds.
struct VoiceReplyHistory {
    let database: URL

    init(database: URL = ChatGPTVoiceKeybindings.codexHome.appendingPathComponent("thread_history_1.sqlite")) {
        self.database = database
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
