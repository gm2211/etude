import CStockfish
import Foundation

/// One Stockfish engine running inside this process, spoken to in UCI like a child process would be.
/// Several instances can run at once; each has its own input queue and output stream.
public final class InProcessStockfish: @unchecked Sendable {
    public enum StartError: Error { case alreadyStarted, threadFailed }

    /// Receives the engine's lines on its threads. Kept alive (retained by the C side's context) until the
    /// engine is destroyed, so a late line never reaches freed memory.
    private final class Sink: @unchecked Sendable {
        let continuation: AsyncStream<String>.Continuation
        let onExit: (@Sendable () -> Void)?
        private let lock = NSLock()
        private var open = true

        init(continuation: AsyncStream<String>.Continuation, onExit: (@Sendable () -> Void)?) {
            self.continuation = continuation
            self.onExit = onExit
        }

        var isOpen: Bool {
            lock.lock(); defer { lock.unlock() }
            return open
        }

        func line(_ s: String) {
            lock.lock(); defer { lock.unlock() }
            if open { continuation.yield(s) }
        }

        /// Stops delivering lines; the stream ends now.
        func close() {
            lock.lock(); open = false; lock.unlock()
            continuation.finish()
        }

        /// The engine's loop ended (quit or fatal error).
        func ended() {
            close()
            onExit?()
        }
    }

    private struct Handle: @unchecked Sendable {
        let engine: OpaquePointer
        let sink: Unmanaged<Sink>
    }

    private let lock = NSLock()
    private var engine: OpaquePointer?
    private var sink: Unmanaged<Sink>?
    private var running = false

    public init() {}

    deinit { terminate() }

    /// True from `start()` until the engine's loop ends or `terminate()` is called.
    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running && (sink?.takeUnretainedValue().isOpen ?? false)
    }

    /// Starts the engine. Output arrives line by line on the returned stream, which finishes when the engine
    /// ends; `onExit` is called once when the engine's loop has ended (from an engine thread), also after `terminate()`.
    public func start(onExit: (@Sendable () -> Void)? = nil) throws -> AsyncStream<String> {
        lock.lock(); defer { lock.unlock() }
        guard engine == nil else { throw StartError.alreadyStarted }
        let (stream, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .unbounded)
        let box = Unmanaged.passRetained(Sink(continuation: continuation, onExit: onExit))
        let callback: sf_line_callback = { ctx, line in
            guard let ctx else { return }
            let sink = Unmanaged<Sink>.fromOpaque(ctx).takeUnretainedValue()
            if let line { sink.line(String(cString: line)) } else { sink.ended() }
        }
        guard let e = sf_engine_create(callback, box.toOpaque()) else {
            box.release()
            continuation.finish()
            throw StartError.threadFailed
        }
        engine = e
        sink = box
        running = true
        return stream
    }

    /// Queues one UCI command. Ignored when the engine is not running.
    public func send(_ command: String) {
        lock.lock(); defer { lock.unlock() }
        guard running, let engine else { return }
        sf_engine_send(engine, command)
    }

    /// Ends the engine without blocking the caller: the stream finishes now, and the engine quits, stopping any
    /// search, and is freed on a background thread.
    public func terminate() {
        guard let (engine, sink) = detach() else { return }
        let handle = Handle(engine: engine, sink: sink)
        Thread.detachNewThread {
            sf_engine_destroy(handle.engine)
            handle.sink.release()
        }
    }

    /// Like `terminate()`, but returns only once the engine and its search threads are gone.
    public func terminateAndWait() {
        guard let (engine, sink) = detach() else { return }
        sf_engine_destroy(engine)
        sink.release()
    }

    private func detach() -> (OpaquePointer, Unmanaged<Sink>)? {
        lock.lock()
        guard let e = engine, let s = sink else { lock.unlock(); return nil }
        engine = nil
        sink = nil
        running = false
        lock.unlock()
        s.takeUnretainedValue().close()
        return (e, s)
    }
}
