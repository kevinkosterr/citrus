import Foundation

struct ShellError: LocalizedError {
    let command: String
    let status: Int32
    let output: String
    var errorDescription: String? { "\(command) failed (\(status)): \(output.suffix(400))" }
}

enum Shell {
    /// Runs a process, optionally streaming stdout lines to `onLine`. Throws on non-zero exit.
    @discardableResult
    static func run(_ executable: String, _ args: [String], onLine: ((String) -> Void)? = nil) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            let collected = OutputBuffer()
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                guard !d.isEmpty else { return }
                collected.append(d)
                if let onLine, let s = String(data: d, encoding: .utf8) {
                    s.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).forEach { onLine(String($0)) }
                }
            }
            p.terminationHandler = { proc in
                out.fileHandleForReading.readabilityHandler = nil
                collected.append(out.fileHandleForReading.readDataToEndOfFile())
                let text = collected.text
                if proc.terminationStatus == 0 {
                    cont.resume(returning: text)
                } else {
                    cont.resume(throwing: ShellError(command: ([executable] + args).joined(separator: " "), status: proc.terminationStatus, output: text))
                }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(data: data, encoding: .utf8) ?? "" }
}
