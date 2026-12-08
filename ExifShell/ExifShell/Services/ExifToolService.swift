import Foundation

// ============================================================================
// ExifToolService
// ============================================================================
// Core infrastructure for all ExifTool CLI operations.
//
// This file contains the shared foundation used by all extension files:
//   - ExifTool path resolution (auto-detects Homebrew, MacPorts, etc.)
//   - JSON decoder
//   - ReadResult / WriteResult types
//   - runReadTool() / runWriteTool() — process runners
//   - availabilityError() — tool availability check
//
// Extension files:
//   +ReadWrite   — readDateTimeOriginal, readAllMetadata, writeDateTimeOriginal,
//                   writeDescription, sanitise, FileMetadata, DateSource, JSON decoders
//   +Extensions  — videoExtensions, splitByMediaType, isUnwritableVideo,
//                   parseErrorSummary
//   +Rename      — renameFiles, detectTagCategories, path mapping, rename helpers
//
// Design principles:
//   - All operations are static methods on `enum ExifToolService`
//   - All errors return nil/empty/default rather than throwing
//   - Batch reads: pass [URL], get [URL: T] back (single process call)
//   - Batch writes: pass [URL] with a shared value (single process call)
//   - exifToolPath auto-resolves at static init time, no PATH dependency
// ============================================================================

enum ExifToolService {

    // MARK: - ExifTool Path Resolution

    /// Resolved path to the `exiftool` binary.
    /// Searches common installation locations so the app works regardless
    /// of whether it's launched via `swift run`, Xcode, or as a bundled .app.
    /// Xcode can launch with a stripped PATH, so we resolve the binary directly
    /// from PATH entries and common Homebrew/Cellar locations rather than relying
    /// on an external `which` probe that can fail in-app.
    private static let exifToolPath: String = {
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)

        var candidates: [String] = []
        candidates.append(contentsOf: pathEntries.map { $0 + "/exiftool" })
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/exiftool",   // Apple Silicon Homebrew
            "/usr/local/bin/exiftool",      // Intel Homebrew
            "/usr/bin/exiftool",            // System install (rare)
            "/opt/local/bin/exiftool",      // MacPorts
            "/opt/homebrew/opt/exiftool/libexec/bin/exiftool",
            "/usr/local/opt/exiftool/libexec/bin/exiftool"
        ])

        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }

        let cellarRoots = [
            "/opt/homebrew/Cellar/exiftool",
            "/usr/local/Cellar/exiftool"
        ]
        for root in cellarRoots {
            guard FileManager.default.fileExists(atPath: root) else { continue }
            if let versions = try? FileManager.default.contentsOfDirectory(atPath: root) {
                for version in versions.sorted().reversed() {
                    let candidate = "\(root)/\(version)/bin/exiftool"
                    if FileManager.default.isExecutableFile(atPath: candidate) {
                        return candidate
                    }
                }
            }
        }

        return ""  // Will be detected at operation time
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    /// Returns an error message if exiftool was not found at startup.
    static var missingToolError: String? {
        guard !exifToolPath.isEmpty else {
            return "ExifTool not found. Install it with: brew install exiftool"
        }
        // Also verify it's still executable (in case it was uninstalled between runs)
        guard FileManager.default.isExecutableFile(atPath: exifToolPath) else {
            return "ExifTool at '\(exifToolPath)' is no longer executable."
        }
        return nil
    }

    /// Public helper to allow callers to check availability and show a helpful message.
    static func availabilityError() -> String? {
        return missingToolError
    }

    // MARK: - Shared Process Runner

    /// Result of a read operation — keeps raw stdout data so JSON decoding
    /// works without a String → Data round-trip that could corrupt encoding.
    struct ReadResult {
        let success: Bool
        let stdoutData: Data
    }

    /// Result of a write operation — returns captured text output.
    struct WriteResult {
        let success: Bool
        let output: String
    }

    // MARK: - Process Timeout Watchdog

    /// Per-invocation watchdog limits. Generous enough that a legitimately
    /// slow 200-file batch on a network volume finishes, finite enough that
    /// a wedged ExifTool (corrupt media, dropped volume) cannot block a
    /// background task — and with it `isLoading`/`isSaving` — forever.
    static let readTimeoutSeconds: TimeInterval = 300
    static let writeTimeoutSeconds: TimeInterval = 600

    /// Thread-safe flag set by the watchdog if it terminates the process.
    private final class TimeoutMarker: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var timedOut: Bool {
            lock.lock(); defer { lock.unlock() }
            return value
        }
        func mark() {
            lock.lock(); value = true; lock.unlock()
        }
    }

    /// Schedules termination of `process` after `seconds` if still running.
    /// Returns the work item (cancel it once the process exits normally)
    /// and the marker recording whether the watchdog fired.
    private static func scheduleTimeout(
        for process: Process,
        seconds: TimeInterval
    ) -> (item: DispatchWorkItem, marker: TimeoutMarker) {
        let marker = TimeoutMarker()
        let item = DispatchWorkItem {
            if process.isRunning {
                marker.mark()
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: item)
        return (item, marker)
    }

    /// Runs exiftool for a **read** operation (stdout is JSON data).
    /// - Parameter args: Command-line arguments for exiftool.
    /// - Returns: A ReadResult with the raw stdout data. stderr is discarded.
    static func runReadTool(with args: [String]) -> ReadResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exifToolPath)
        process.arguments = args

        let outPipe = Pipe()
        process.standardOutput = outPipe
        // Discard stderr for reads — exiftool may emit warnings there
        // but the JSON we need is always on stdout
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let (timeoutItem, timeoutMarker) = scheduleTimeout(for: process, seconds: readTimeoutSeconds)

            // Drain stdout on a background queue so the pipe buffer never
            // fills up. Calling waitUntilExit() before reading can deadlock
            // when output exceeds the ~64KB pipe buffer (common with 100+
            // files of JSON): the child blocks on write() and never exits,
            // so waitUntilExit() blocks forever and the app appears to hang.
            let outHandle = outPipe.fileHandleForReading
            let group = DispatchGroup()
            var data = Data()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                data = outHandle.readDataToEndOfFile()
                group.leave()
            }

            process.waitUntilExit()
            timeoutItem.cancel()
            group.wait()

            // ExifTool can return non-zero exit codes for warnings while
            // still producing valid JSON on stdout. We trust stdout data
            // if it's non-empty, even if exit code indicates a warning.
            // A watchdog termination voids that trust: partial JSON from a
            // killed process must not be decoded as if complete.
            let success = !timeoutMarker.timedOut && (!data.isEmpty || process.terminationStatus == 0)
            return ReadResult(success: success, stdoutData: data)
        } catch {
            return ReadResult(success: false, stdoutData: Data())
        }
    }

    /// Runs exiftool for a **write** operation (captures both stdout and stderr
    /// as text for error reporting).
    ///
    /// Tolerates exit code 1 as success because all write operations use `-m`
    /// (ignore minor errors). When `-m` is active, ExifTool still exits with
    /// code 1 for minor warnings even when all writes succeeded — treating it
    /// as failure would produce false "Save failed" / "Rename failed" messages
    /// with misleading verbose output in the status bar.
    ///
    /// - Parameter args: Command-line arguments for exiftool.
    /// - Returns: A WriteResult with success status and combined text output.
    static func runWriteTool(with args: [String]) -> WriteResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exifToolPath)
        process.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            let (timeoutItem, timeoutMarker) = scheduleTimeout(for: process, seconds: writeTimeoutSeconds)

            // Drain stdout and stderr on background queues so the pipe
            // buffers never fill up. Calling waitUntilExit() before reading
            // can deadlock when output exceeds the ~64KB pipe buffer (common
            // with 100+ files): the child blocks on write() and never exits,
            // so waitUntilExit() blocks forever and the app appears to hang.
            let outHandle = outPipe.fileHandleForReading
            let errHandle = errPipe.fileHandleForReading
            let group = DispatchGroup()
            var outData = Data()
            var errData = Data()

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outData = outHandle.readDataToEndOfFile()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errData = errHandle.readDataToEndOfFile()
                group.leave()
            }

            process.waitUntilExit()
            timeoutItem.cancel()
            group.wait()

            let output = String(data: outData, encoding: .utf8) ?? ""
            let errorOutput = String(data: errData, encoding: .utf8) ?? ""
            var combined = [output, errorOutput]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if timeoutMarker.timedOut {
                let note = "⌛ ExifTool timed out after \(Int(writeTimeoutSeconds))s and was terminated."
                combined = combined.isEmpty ? note : combined + "\n" + note
            }

            // ExifTool exit codes:
            //   0 = success (no warnings)
            //   1 = minor warnings (with -m flag, most minor errors are demoted to warnings)
            //   2+ = fatal errors
            // All write operations use -m, so treat exit code 1 as success.
            // A watchdog termination is always failure, whatever the status.
            let success = !timeoutMarker.timedOut && process.terminationStatus <= 1
            return WriteResult(success: success, output: combined)
        } catch {
            return WriteResult(success: false, output: error.localizedDescription)
        }
    }
}