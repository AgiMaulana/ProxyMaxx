import Foundation
import FlowKit
import RuleKit

/// Outcome chosen for a paused breakpoint exchange.
public enum BreakpointResolution: Sendable {
    /// Continue forwarding the (possibly edited) request.
    case resumeRequest(HTTPRequest)
    /// Short-circuit the request and reply to the client with this response.
    case respond(HTTPResponse)
    /// Continue delivering the (possibly edited) response to the client.
    case resumeResponse(HTTPResponse)
    /// Unpause an opaque tunnel and flush any held bytes.
    case resumeTunnel
    /// Abort the paused exchange and fail/reset it.
    case abort
}

/// Thread-safe coordinator for exchanges paused at breakpoint rules across all
/// transport surfaces (`HTTPForwardHandler`, `HTTP2FrameRelay`, `HTTP2ProxyHandler`,
/// and `TunnelRelayHandler`).
public final class BreakpointController: @unchecked Sendable {
    private struct PendingEntry {
        let snapshot: BreakpointPauseSnapshot
        let onResolve: @Sendable (BreakpointResolution) -> Void
    }

    private let lock = NSLock()
    private var entries: [UUID: PendingEntry] = [:]
    private var order: [UUID] = []

    /// Invoked whenever the list of paused exchanges changes. Called outside the lock on
    /// arbitrary threads.
    public var onChange: (([BreakpointPauseSnapshot]) -> Void)?

    /// Invoked immediately when a new exchange pauses. Called outside the lock on
    /// arbitrary threads.
    public var onPause: ((BreakpointPauseSnapshot) -> Void)?

    public init() {}

    /// Currently paused exchanges, oldest first.
    public func pendingSnapshots() -> [BreakpointPauseSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { entries[$0]?.snapshot }
    }

    /// Snapshot of one currently paused exchange, or nil if it already resolved.
    public func snapshot(id: UUID) -> BreakpointPauseSnapshot? {
        lock.lock(); defer { lock.unlock() }
        return entries[id]?.snapshot
    }

    /// Pause a request before dialling or relaying upstream.
    @discardableResult
    public func pauseRequest(
        id: UUID = UUID(),
        flowID: UUID?,
        ruleName: String,
        request: HTTPRequest,
        onResolve: @escaping @Sendable (BreakpointResolution) -> Void
    ) -> UUID {
        enqueue(
            snapshot: BreakpointPauseSnapshot(
                id: id,
                flowID: flowID,
                ruleName: ruleName,
                phase: .request,
                request: request,
                response: nil
            ),
            onResolve: onResolve
        )
    }

    /// Pause a response after receiving it and before writing it to the client.
    @discardableResult
    public func pauseResponse(
        id: UUID = UUID(),
        flowID: UUID?,
        ruleName: String,
        request: HTTPRequest,
        response: HTTPResponse,
        onResolve: @escaping @Sendable (BreakpointResolution) -> Void
    ) -> UUID {
        enqueue(
            snapshot: BreakpointPauseSnapshot(
                id: id,
                flowID: flowID,
                ruleName: ruleName,
                phase: .response,
                request: request,
                response: response
            ),
            onResolve: onResolve
        )
    }

    /// Pause an opaque pass-through tunnel before relaying buffered bytes.
    @discardableResult
    public func pauseTunnel(
        id: UUID = UUID(),
        flowID: UUID?,
        ruleName: String,
        request: HTTPRequest,
        onResolve: @escaping @Sendable (BreakpointResolution) -> Void
    ) -> UUID {
        enqueue(
            snapshot: BreakpointPauseSnapshot(
                id: id,
                flowID: flowID,
                ruleName: ruleName,
                phase: .tunnel,
                request: request,
                response: nil
            ),
            onResolve: onResolve
        )
    }

    /// Resolve a paused exchange with an explicit `BreakpointResolution`.
    @discardableResult
    public func resolve(id: UUID, with resolution: BreakpointResolution) -> Bool {
        lock.lock()
        guard let entry = entries.removeValue(forKey: id) else {
            lock.unlock()
            return false
        }
        order.removeAll { $0 == id }
        let snapshots = order.compactMap { entries[$0]?.snapshot }
        let onChange = self.onChange
        lock.unlock()

        onChange?(snapshots)
        entry.onResolve(resolution)
        return true
    }

    /// Resume a paused exchange, optionally supplying an edited request or response.
    @discardableResult
    public func resume(
        id: UUID,
        editedRequest: HTTPRequest? = nil,
        editedResponse: HTTPResponse? = nil
    ) -> Bool {
        lock.lock()
        guard let entry = entries[id] else {
            lock.unlock()
            return false
        }
        let resolution: BreakpointResolution
        switch entry.snapshot.phase {
        case .request:
            resolution = .resumeRequest(editedRequest ?? entry.snapshot.request)
        case .response:
            resolution = .resumeResponse(editedResponse ?? entry.snapshot.response ?? HTTPResponse(statusCode: 200))
        case .tunnel:
            resolution = .resumeTunnel
        }
        lock.unlock()
        return resolve(id: id, with: resolution)
    }

    /// Answer a paused request (or replace a paused response) with a custom response.
    @discardableResult
    public func respond(id: UUID, with response: HTTPResponse) -> Bool {
        lock.lock()
        guard let entry = entries[id] else {
            lock.unlock()
            return false
        }
        let resolution: BreakpointResolution
        switch entry.snapshot.phase {
        case .request:
            resolution = .respond(response)
        case .response:
            resolution = .resumeResponse(response)
        case .tunnel:
            lock.unlock()
            return false
        }
        lock.unlock()
        return resolve(id: id, with: resolution)
    }

    /// Abort a paused exchange.
    @discardableResult
    public func abort(id: UUID) -> Bool {
        resolve(id: id, with: .abort)
    }

    /// Drop a paused exchange because its client connection or stream already ended.
    public func cancel(id: UUID) {
        lock.lock()
        guard entries.removeValue(forKey: id) != nil else {
            lock.unlock()
            return
        }
        order.removeAll { $0 == id }
        let snapshots = order.compactMap { entries[$0]?.snapshot }
        let onChange = self.onChange
        lock.unlock()

        onChange?(snapshots)
    }

    /// Resume every currently paused exchange unmodified.
    public func resumeAll() {
        let drained = drainAll()
        for entry in drained {
            switch entry.snapshot.phase {
            case .request:
                entry.onResolve(.resumeRequest(entry.snapshot.request))
            case .response:
                entry.onResolve(.resumeResponse(entry.snapshot.response ?? HTTPResponse(statusCode: 200)))
            case .tunnel:
                entry.onResolve(.resumeTunnel)
            }
        }
    }

    /// Abort every currently paused exchange (used when stopping the proxy or by the user).
    public func abortAll() {
        let drained = drainAll()
        for entry in drained {
            entry.onResolve(.abort)
        }
    }

    private func enqueue(
        snapshot: BreakpointPauseSnapshot,
        onResolve: @escaping @Sendable (BreakpointResolution) -> Void
    ) -> UUID {
        lock.lock()
        entries[snapshot.id] = PendingEntry(snapshot: snapshot, onResolve: onResolve)
        order.append(snapshot.id)
        let snapshots = order.compactMap { entries[$0]?.snapshot }
        let onPause = self.onPause
        let onChange = self.onChange
        lock.unlock()

        onPause?(snapshot)
        onChange?(snapshots)
        return snapshot.id
    }

    private func drainAll() -> [PendingEntry] {
        lock.lock()
        let drained = order.compactMap { entries[$0] }
        entries.removeAll()
        order.removeAll()
        let onChange = self.onChange
        lock.unlock()

        onChange?([])
        return drained
    }
}
