import Foundation
import GaeaPluginKit
import GaeaProtocol
import Testing

/// A worker that outlives its host: macOS released a held launch after the host had been killed, and the worker's first
/// line (hello) found the pipe broken. `FileHandle.write(_:)` raised there and the worker aborted with a crash report
/// (gaea-demo-worker 0.6.1, 2026-12-07). The connection must report the host gone instead, once, and drop the rest.
@Suite("A host that has gone")
struct HostGoneTests {
    final class Reasons: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ reason: String) { lock.lock(); items.append(reason); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// The pipe's read end closed, as when the host process is gone: no SIGPIPE, no exception, one report.
    @Test func aClosedReaderIsReportedNotRaised() throws {
        var fds: [Int32] = [0, 0]
        try #require(pipe(&fds) == 0)
        close(fds[0])
        defer { close(fds[1]) }
        let reasons = Reasons()
        let connection = GPPConnection.descriptor(fds[1]) { reasons.append($0) }
        connection.send(["type": "hello"])
        connection.send(["type": "memory"])
        #expect(reasons.all.count == 1)
        #expect(reasons.all.first?.contains("Broken pipe") == true, "\(reasons.all)")
    }

    /// The worker's own first line, the one that aborted: hello through a worker whose host has gone.
    @Test func helloToAGoneHost() async throws {
        var fds: [Int32] = [0, 0]
        try #require(pipe(&fds) == 0)
        close(fds[0])
        defer { close(fds[1]) }
        let reasons = Reasons()
        let worker = GPPWorker(definition: demoDefinition(), manifest: try Data(contentsOf: Spec.manifest("demo.json")),
                               connection: .descriptor(fds[1]) { reasons.append($0) },
                               engineFactory: fakeEngineFactory, onExit: { _ in })
        await worker.sendHello()
        #expect(reasons.all.count == 1)
    }

    /// A closed descriptor counts as the host gone too.
    @Test func aClosedDescriptorIsReported() {
        let reasons = Reasons()
        GPPConnection.descriptor(-1) { reasons.append($0) }.send(["type": "hello"])
        #expect(reasons.all.count == 1)
    }

    /// A reader that is there gets every line whole, newline-terminated, in order.
    @Test func aLiveReaderGetsTheLines() throws {
        var fds: [Int32] = [0, 0]
        try #require(pipe(&fds) == 0)
        let reasons = Reasons()
        let connection = GPPConnection.descriptor(fds[1]) { reasons.append($0) }
        connection.send(["type": "hello"])
        connection.send(["type": "memory"])
        close(fds[1])
        let data = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile()
        #expect(String(decoding: data, as: UTF8.self) == "{\"type\":\"hello\"}\n{\"type\":\"memory\"}\n")
        #expect(reasons.all.isEmpty)
    }
}
