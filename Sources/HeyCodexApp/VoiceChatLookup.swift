import Darwin
import Foundation

/// Reads the bundled Codex app server's local thread index. Chat bodies, names,
/// and previews are neither retained nor used to choose the destination.
enum VoiceChatLookup {
    struct Thread: Decodable, Sendable {
        let id: String
        let createdAt: Int64
        let source: String?
        let originator: String?
        let ephemeral: Bool
    }

    private struct Reply<Result: Decodable>: Decodable {
        let id: Int?
        let result: Result?

        private enum CodingKeys: String, CodingKey { case id, result }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decodeIfPresent(Int.self, forKey: .id)
            // The initialization acknowledgement has a different result shape.
            result = try? values.decode(Result.self, forKey: .result)
        }
    }

    private struct ForkResult: Decodable {
        struct ForkedThread: Decodable {
            let id: String
            let forkedFromId: String?
        }
        let thread: ForkedThread
    }

    private struct ListResult: Decodable {
        let data: [Thread]?
    }

    static func snapshot(executable: URL) async -> [Thread]? {
        let request = #"{"id":2,"method":"thread/list","params":{"limit":25,"sortKey":"created_at","useStateDbOnly":true,"modelProviders":[],"sourceKinds":["cli","vscode","exec","appServer","unknown"]}}"#
        return await Task.detached(priority: .utility) {
            let result: ListResult? = requestFromServer(executable: executable, request: request, timeout: .milliseconds(1200))
            return result?.data
        }.value
    }

    static func fork(executable: URL, source: UUID) async -> String? {
        let sourceID = source.uuidString.lowercased()
        let request = #"{"id":2,"method":"thread/fork","params":{"threadId":"\#(sourceID)","excludeTurns":true}}"#
        return await Task.detached(priority: .userInitiated) {
            let result: ForkResult? = requestFromServer(executable: executable, request: request, timeout: .seconds(5))
            guard let thread = result?.thread, let id = UUID(uuidString: thread.id), id != source,
                  thread.forkedFromId == nil || thread.forkedFromId?.lowercased() == sourceID else { return nil }
            return id.uuidString.lowercased()
        }.value
    }

    static func newDesktopChats(in threads: [Thread], excluding ids: Set<String>,
                                launchedAt: Date) -> [Thread] {
        let firstSecond = Int64(launchedAt.timeIntervalSince1970.rounded(.down))
        return threads.filter {
            !$0.ephemeral && $0.source == "vscode" && $0.originator == "Codex Desktop"
                && !ids.contains($0.id) && (firstSecond...(firstSecond + 8)).contains($0.createdAt)
        }
    }

    private static func requestFromServer<Result: Decodable>(executable: URL, request: String,
                                                              timeout: Duration) -> Result? {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["app-server", "--stdio"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
        let initialize = #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"hey_codex","version":"1.0.0"}}}"# + "\n"
        let command = #"{"method":"initialized"}"# + "\n" + request + "\n"
        do { try input.fileHandleForWriting.write(contentsOf: Data(initialize.utf8)) } catch { return nil }

        let decoder = JSONDecoder()
        let fd = output.fileHandleForReading.fileDescriptor
        let deadline = ContinuousClock.now + timeout
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while ContinuousClock.now < deadline {
            var readiness = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&readiness, 1, 50)
            if result < 0 { return nil }
            if result == 0 { continue }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return nil }
            pending.append(contentsOf: buffer.prefix(count))
            guard pending.count <= 1_048_576 else { return nil }
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                guard let reply = try? decoder.decode(Reply<Result>.self, from: line) else { continue }
                if reply.id == 1 {
                    do { try input.fileHandleForWriting.write(contentsOf: Data(command.utf8)) } catch { return nil }
                } else if reply.id == 2 {
                    return reply.result
                }
            }
        }
        return nil
    }
}
