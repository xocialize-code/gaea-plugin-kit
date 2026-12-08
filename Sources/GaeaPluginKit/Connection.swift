import Foundation
import GaeaProtocol

/// The worker's end of the pipe: writes one line per message, and matches the host's replies to the
/// requests the worker itself sends (the plugin store, GPP-1 §3.6).
public final class GPPConnection: @unchecked Sendable {
    private let write: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var nextRequest = 0
    private var pending: [String: CheckedContinuation<[String: JSONValue], Never>] = [:]

    /// `write` receives each line, newline included, already serialized; it must not reorder them.
    public init(write: @escaping @Sendable (Data) -> Void) {
        self.write = write
    }

    /// stdout, kept for GPP alone: the process's stdout is moved to a private descriptor that only this connection
    /// writes, and file descriptor 1 is pointed at stderr. So a library that `print`s (MLXServeCore's weight prewarmer
    /// does) lands in the worker's log instead of in the middle of the protocol. Call it once, before anything prints.
    ///
    /// A host that has gone (killed, or crashed, while macOS held this worker's launch) can't read the lines, so the
    /// first write that finds the pipe broken calls `onHostGone` (by default: one line to stderr, then exit 0) instead of
    /// raising. `FileHandle.write(_:)` raised an Objective-C exception there, and the worker aborted with a crash report.
    public static func standardOutput(onHostGone: @escaping @Sendable (String) -> Void = GPPConnection.exitQuietly)
        -> GPPConnection {
        fflush(stdout)
        _ = fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1)  // the log's pipe goes to the same host
        let gpp = dup(STDOUT_FILENO)
        guard gpp >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
            return descriptor(STDOUT_FILENO, onHostGone: onHostGone)
        }
        return descriptor(gpp, onHostGone: onHostGone)
    }

    /// A connection that writes each line to `fd` with `write(2)`. When the reader has gone (`EPIPE`, or the descriptor
    /// is closed) it calls `onHostGone` once, with the reason, and drops every line after; it never raises, and the
    /// descriptor is set not to send SIGPIPE whatever the process's own disposition.
    public static func descriptor(_ fd: Int32, onHostGone: @escaping @Sendable (String) -> Void) -> GPPConnection {
        if fd >= 0 { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }
        let gone = Latch()
        return GPPConnection { data in
            guard !gone.isSet else { return }
            let error = writeAll(fd, data)
            guard error != 0 else { return }
            if hostGoneErrors.contains(error) {
                if gone.set() { onHostGone("the host stopped reading (\(String(cString: strerror(error))))") }
            } else {
                log("could not write a GPP line: \(String(cString: strerror(error)))")
            }
        }
    }

    /// What `standardOutput()` does when the host has gone: there is nobody left to report to, so say so in the log
    /// and exit 0, which leaves no crash report.
    public static let exitQuietly: @Sendable (String) -> Void = { reason in
        log("\(reason); exiting")
        exit(0)
    }

    static let hostGoneErrors: Set<Int32> = [EPIPE, EBADF, ECONNRESET, ENOTCONN]

    /// Write all of `data` to `fd`, retrying interrupted and partial writes. 0, else the errno that stopped it.
    static func writeAll(_ fd: Int32, _ data: Data) -> Int32 {
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int32 in
            guard var p = buffer.baseAddress else { return 0 }
            var left = buffer.count
            while left > 0 {
                let n = Darwin.write(fd, p, left)
                if n >= 0 {
                    p += n
                    left -= n
                    continue
                }
                let error = errno
                if error == EINTR { continue }
                if error == EAGAIN {
                    var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&poller, 1, 1000)
                    continue
                }
                return error
            }
            return 0
        }
    }

    /// Set once, by whoever gets there first.
    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        /// True for the call that set it.
        func set() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if value { return false }
            value = true
            return true
        }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    /// Send one message. Messages are written whole and in call order.
    public func send(_ message: [String: JSONValue]) {
        guard var data = try? Self.encoder.encode(message) else {
            log("could not encode a \(message["type"]?.stringValue ?? "?") message")
            return
        }
        data.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        write(data)
    }

    /// Send a worker request and wait for the host's reply (`storage.result` or `error`).
    func request(_ message: [String: JSONValue]) async -> [String: JSONValue] {
        await withCheckedContinuation { continuation in
            lock.lock()
            nextRequest += 1
            let id = "w\(nextRequest)"
            pending[id] = continuation
            lock.unlock()
            var message = message
            message["id"] = .string(id)
            send(message)
        }
    }

    /// Route a host reply to the worker request it answers. False when it answers nothing.
    func resolve(_ reply: [String: JSONValue]) -> Bool {
        guard let re = reply["re"]?.stringValue else { return false }
        lock.lock()
        let continuation = pending.removeValue(forKey: re)
        lock.unlock()
        continuation?.resume(returning: reply)
        return continuation != nil
    }

    func answersWorkerRequest(_ re: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending[re] != nil
    }
}

/// Log to stderr, which Gaea keeps in the plugin's log. Best effort: stderr is a pipe to the host too, and a host that
/// has gone must not turn a log line into an exception (`FileHandle.write(_:)` raises on a broken pipe).
public func log(_ message: String) {
    _ = GPPConnection.writeAll(STDERR_FILENO, Data("[gaea-plugin] \(message)\n".utf8))
}

/// The plugin's own namespaced store in `gaea.sqlite`, reached through the host (GPP-1 §3.6). The
/// plugin never opens the database itself (G-5, G-16).
public struct PluginStorage: Sendable {
    let connection: GPPConnection

    public struct Item: Sendable, Equatable {
        public var key: String
        public var value: JSONValue
    }

    public func get(_ namespace: String, _ key: String) async throws -> JSONValue? {
        let reply = try await call(["type": "storage.get", "namespace": .string(namespace), "key": .string(key)])
        return reply["found"]?.boolValue == true ? (reply["value"] ?? .null) : nil
    }

    public func put(_ namespace: String, _ key: String, _ value: JSONValue) async throws {
        if let size = try? JSONEncoder().encode(value).count, size > GPP.maxStorageValueBytes {
            throw GPPError(.storageFailed, "Value is larger than 1 MiB (\(size) bytes); not sent.")
        }
        _ = try await call(["type": "storage.put", "namespace": .string(namespace), "key": .string(key),
                            "value": value])
    }

    public func delete(_ namespace: String, _ key: String) async throws {
        _ = try await call(["type": "storage.delete", "namespace": .string(namespace), "key": .string(key)])
    }

    /// One page of keys in key order, and whether more follow.
    public func query(_ namespace: String, prefix: String? = nil, after: String? = nil,
                      limit: Int? = nil) async throws -> (items: [Item], more: Bool) {
        var message: [String: JSONValue] = ["type": "storage.query", "namespace": .string(namespace)]
        if let prefix { message["prefix"] = .string(prefix) }
        if let after { message["after"] = .string(after) }
        if let limit { message["limit"] = .int(Int64(limit)) }
        let reply = try await call(message)
        let items = (reply["items"]?.arrayValue ?? []).compactMap { item -> Item? in
            guard let key = item["key"]?.stringValue else { return nil }
            return Item(key: key, value: item["value"] ?? .null)
        }
        return (items, reply["more"]?.boolValue ?? false)
    }

    private func call(_ message: [String: JSONValue]) async throws -> [String: JSONValue] {
        let reply = await connection.request(message)
        if reply["type"]?.stringValue == "error" {
            throw GPPError(GPP.ErrorCode(rawValue: reply["code"]?.stringValue ?? "") ?? .storageFailed,
                           reply["message"]?.stringValue ?? "storage request failed",
                           retryable: reply["retryable"]?.boolValue ?? false)
        }
        return reply
    }
}

/// What every plugin hook sees: the operator's settings, the folders, and the store.
public struct WorkerContext: Sendable {
    public var settings: [String: JSONValue]
    /// The shared model store (G-9), `configure.models_root`.
    public var modelsRoot: URL
    /// The plugin's own cache, `configure.cache_root`; also the working directory.
    public var cacheRoot: URL
    public var storage: PluginStorage

    /// A setting's value, else its manifest default.
    public func setting(_ key: String) -> JSONValue? { settings[key] }
}

/// What a running job sees: progress, streamed chunks, cancellation.
public final class RunContext: @unchecked Sendable {
    public let worker: WorkerContext
    let job: Job
    private let connection: GPPConnection
    private let lock = NSLock()
    private(set) var lastStep: Int?
    private(set) var lastOf: Int?
    private var streamIndex: [String: Int] = [:]
    private var streamFinal: Set<String> = []

    init(worker: WorkerContext, job: Job, connection: GPPConnection) {
        self.worker = worker
        self.job = job
        self.connection = connection
    }

    /// Report progress. `stage` is the worker's own phase (`denoise`). The kit sends `fraction` only
    /// when given; for an engine run it passes `step / of`.
    public func progress(_ stage: String, step: Int? = nil, of: Int? = nil, fraction: Double? = nil,
                         message: String? = nil) {
        var m: [String: JSONValue] = ["type": "progress", "re": .string(job.requestID), "job": .string(job.job),
                                      "stage": .string(GPP.isName(stage) ? stage : GPP.stageName(stage))]
        if let step { m["step"] = .int(Int64(max(0, step))) }
        if let of, of >= 1 { m["of"] = .int(Int64(of)) }
        if let fraction { m["fraction"] = .double(min(1, max(0, fraction))) }
        if let message { m["message"] = .string(message) }
        lock.lock()
        if let step { lastStep = step }
        if let of { lastOf = of }
        lock.unlock()
        connection.send(m)
    }

    /// A preview of the run so far (a frame, a draft), an image already written under `output_dir` (GPP-1 §3.3). Gaea
    /// sends it as the MES job's preview and deletes the file. It rides a `progress` line, at the run's latest step.
    public func preview(_ file: URL, mediaType: String = "image/png", stage: String = "preview") {
        var m: [String: JSONValue] = ["type": "progress", "re": .string(job.requestID), "job": .string(job.job),
                                      "stage": .string(GPP.isName(stage) ? stage : GPP.stageName(stage)),
                                      "preview": ["path": .string(file.path), "media_type": .string(mediaType)]]
        lock.lock()
        if let lastStep { m["step"] = .int(Int64(lastStep)) }
        if let lastOf { m["of"] = .int(Int64(lastOf)) }
        lock.unlock()
        connection.send(m)
    }

    /// One piece of a streamed output, already written under `output_dir` (MES RFC 0002).
    public func chunk(output: String, index: Int, file: URL, mediaType: String, final: Bool = false) {
        var m: [String: JSONValue] = ["type": "chunk", "re": .string(job.requestID), "job": .string(job.job),
                                      "output": .string(output), "index": .int(Int64(index)),
                                      "path": .string(file.path), "media_type": .string(mediaType)]
        if final { m["final"] = true }
        connection.send(m)
    }

    /// Samples of an output the host asked to stream (`job.streams`, GPP-1 §3.3), sent as one `chunk`: written to a
    /// `pcm_f32le` file under `output_dir` and named in the line, never carried in it. `samples` are floats in [-1, 1],
    /// interleaved when `channels` is 2, at the model's own `sampleRate`; Gaea converts them to the client's format.
    /// Chunks are numbered from 0 per output; mark the last one `final` (an empty final chunk is allowed).
    public func emit(_ output: String, samples: [Float], sampleRate: Int, channels: Int = 1, final: Bool = false) throws {
        guard samples.count % channels == 0 else {
            throw GPPError(.internal, "A chunk of \(output) has \(samples.count) samples, not whole \(channels)-channel frames.")
        }
        try emit(output, pcm: samples.withUnsafeBufferPointer { Data(buffer: $0) }, encoding: GPP.pcmF32, sampleRate: sampleRate,
                 channels: channels, final: final)
    }

    /// Samples a model already made as 16-bit integers (a package's WAV), sent as they are: Gaea passes them to a client
    /// that asked for `pcm_s16le` at the same rate untouched. `pcm` is little-endian, interleaved, whole frames.
    public func emit(_ output: String, int16 pcm: Data, sampleRate: Int, channels: Int = 1, final: Bool = false) throws {
        guard pcm.count % (2 * channels) == 0 else {
            throw GPPError(.internal, "A chunk of \(output) has \(pcm.count) bytes, not whole 16-bit \(channels)-channel frames.")
        }
        try emit(output, pcm: pcm, encoding: GPP.pcmS16, sampleRate: sampleRate, channels: channels, final: final)
    }

    private func emit(_ output: String, pcm: Data, encoding: String, sampleRate: Int, channels: Int, final: Bool) throws {
        guard job.streams.contains(output) else { throw GPPError(.internal, "The host didn't ask to stream \(output).") }
        guard sampleRate > 0, (1...2).contains(channels) else {
            throw GPPError(.internal, "A chunk of \(output) has a bad layout: \(channels) channels at \(sampleRate) Hz.")
        }
        lock.lock()
        if streamFinal.contains(output) {
            lock.unlock()
            throw GPPError(.internal, "\(output) already sent its final chunk.")
        }
        let index = streamIndex[output, default: 0]
        streamIndex[output] = index + 1
        if final { streamFinal.insert(output) }
        lock.unlock()
        let directory = job.outputDir.appending(path: "stream", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "\(output)-\(index).\(encoding == GPP.pcmS16 ? "s16" : "f32")")
        try pcm.write(to: file)
        var m: [String: JSONValue] = ["type": "chunk", "re": .string(job.requestID), "job": .string(job.job),
                                      "output": .string(output), "index": .int(Int64(index)), "path": .string(file.path),
                                      "media_type": "audio/pcm", "encoding": .string(encoding),
                                      "sample_rate": .int(Int64(sampleRate)), "channels": .int(Int64(channels))]
        if final { m["final"] = true }
        connection.send(m)
    }

    /// Throws `CancellationError` once the host has sent `cancel` (or `shutdown`).
    public func checkCancellation() throws { try Task.checkCancellation() }

    public var isCancelled: Bool { Task.isCancelled }

    /// "Cancelled at step 3 of 10." from the last progress reported.
    var cancelMessage: String {
        lock.lock()
        defer { lock.unlock() }
        if let step = lastStep, let of = lastOf { return "Cancelled at step \(min(step + 1, of)) of \(of)." }
        return "Cancelled."
    }
}
