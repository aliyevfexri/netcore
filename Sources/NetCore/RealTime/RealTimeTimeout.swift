//
//  RealTimeTimeout.swift
//  NetCore
//

import Foundation

/// Runs `operation`, but stops waiting after `seconds` and throws `RealTimeError.timedOut`.
///
/// - The operation is not awaited past the timeout (some handshakes never return); its late result is
///   dropped and the caller stops the transport in `onTimeout`.
/// - If the calling task is cancelled first, it throws `RealTimeError.cancelled` right away and also
///   calls `onTimeout`, so the transport is stopped the same way.
/// - `seconds` of `nil` or `0` sets no time limit; a cancellation still ends the wait as above.
///
/// Public so transports in other packages (a Socket.IO adapter, say) get the same behaviour.
public func withRealTimeTimeout<T: Sendable>(
    seconds: TimeInterval?,
    operation: @escaping @Sendable () async throws -> T,
    onTimeout: @escaping @Sendable () async -> Void
) async throws -> T {
    let limit = seconds.flatMap { $0 > 0 ? $0 : nil }
    let gate = RealTimeTimeoutGate<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            // A caller cancelled before the call settles the gate first: then the operation never starts.
            guard gate.set(continuation) else { return }
            gate.track(Task {
                do {
                    gate.finish(.success(try await operation()))
                } catch {
                    gate.finish(.failure(error))
                }
            })
            guard let limit else { return }
            gate.track(Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                } catch {
                    return
                }
                if gate.finish(.failure(RealTimeError.timedOut)) {
                    await onTimeout()
                }
            })
        }
    } onCancel: {
        if gate.finish(.failure(RealTimeError.cancelled)) {
            Task { await onTimeout() }
        }
    }
}

/// Settles once: the first of the operation, the timer and a cancellation wins. Settling cancels the
/// tasks it tracks, so a finished timer does not keep sleeping.
private final class RealTimeTimeoutGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?
    private var tasks: [Task<Void, Never>] = []

    /// A result that came before the continuation (a cancellation on entry) is delivered at once.
    /// `true` while the gate is still open.
    func set(_ continuation: CheckedContinuation<T, Error>) -> Bool {
        lock.lock()
        guard let result else {
            self.continuation = continuation
            lock.unlock()
            return true
        }
        lock.unlock()
        continuation.resume(with: result)
        return false
    }

    func track(_ task: Task<Void, Never>) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            task.cancel()
            return
        }
        tasks.append(task)
        lock.unlock()
    }

    /// `true` only for the call that settled the gate.
    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return false
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        let tasks = self.tasks
        self.tasks = []
        lock.unlock()
        tasks.forEach { $0.cancel() }
        continuation?.resume(with: result)
        return true
    }
}

/// Lets transports encode a list of differently typed arguments with one `JSONEncoder` call.
public struct AnyRealTimeEncodable: Encodable, Sendable {
    private let value: any Encodable & Sendable

    public init(_ value: any Encodable & Sendable) {
        self.value = value
    }

    public func encode(to encoder: Encoder) throws {
        // Through a container, so the encoder's strategies apply to a bare `Date`, `Data`, `URL` or
        // `Decimal` too; `value.encode(to:)` would write a `Date` as seconds since 2001.
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}
