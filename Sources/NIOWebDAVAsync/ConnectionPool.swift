//===----------------------------------------------------------------------===//
//
// This source file is part of the NIOWebDAV open source project
//
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebDAV

/// Keeps idle connections for reuse and limits how many are open.
@available(macOS 10.15, iOS 13, tvOS 13, watchOS 6, *)
final class ConnectionPool: Sendable {
    struct Settings: Sendable {
        var host: String
        var port: Int
        var tls: (context: NIOSSLContext, hostname: String?)?
        var connectTimeout: TimeAmount
        var responseTimeout: TimeAmount
        var idleTimeout: TimeAmount
        var maximumConnections: Int
    }

    private struct State {
        var idle: [HTTPConnection] = []
        var leased: [ObjectIdentifier: HTTPConnection] = [:]
        var connecting: [UInt64: EventLoopPromise<HTTPConnection>] = [:]
        /// How many more operations may hold a connection.
        var permits: Int
        var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
        var nextWaiterID: UInt64 = 0
        var isClosed = false
    }

    private let settings: Settings
    private let group: EventLoopGroup
    private let state: NIOLockedValueBox<State>

    init(settings: Settings, group: EventLoopGroup) {
        self.settings = settings
        self.group = group
        self.state = NIOLockedValueBox(State(permits: max(1, settings.maximumConnections)))
    }

    /// Take a connection, waiting if too many are in use. It must be given back with ``release(_:)``.
    ///
    /// - parameter fresh: Do not reuse a connection.
    /// - returns: The connection, and whether it was used before.
    func checkout(fresh: Bool) async throws -> (connection: HTTPConnection, isReused: Bool) {
        try await self.acquirePermit()
        do {
            try Task.checkCancellation()
            let idle = try self.state.withLockedValue { state -> HTTPConnection? in
                if state.isClosed { throw NIOWebDAVError.clientClosed }
                // The most recently used one is the least likely to be closed by the server.
                guard let connection = state.idle.popLast() else { return nil }
                if !fresh { state.leased[connection.id] = connection }
                return connection
            }
            if let idle {
                if !fresh { return (idle, true) }
                // Keep within the limit.
                idle.close(NIOWebDAVError.connectionClosed)
            }
            let connection = try await self.connect()
            let isClosed = self.state.withLockedValue { state in
                if !state.isClosed { state.leased[connection.id] = connection }
                return state.isClosed
            }
            if isClosed {
                connection.close(NIOWebDAVError.clientClosed)
                throw NIOWebDAVError.clientClosed
            }
            return (connection, false)
        } catch {
            self.releasePermit()
            throw error
        }
    }

    /// Give back a connection. It is kept only if its last exchange is complete.
    func release(_ connection: HTTPConnection) async {
        let isReusable = await connection.finishExchange(idleTimeout: self.settings.idleTimeout)
        let isClosed = self.state.withLockedValue { state in
            state.leased[connection.id] = nil
            // Connections that closed while idle are only dropped here, so they cannot pile up.
            state.idle.removeAll { !$0.channel.isActive }
            if isReusable && !state.isClosed { state.idle.append(connection) }
            return state.isClosed
        }
        if isClosed { connection.close(NIOWebDAVError.clientClosed) }
        self.releasePermit()
    }

    /// Close all connections. Outstanding requests fail.
    func close() async {
        let (connections, connecting, waiters) = self.state.withLockedValue { state in
            state.isClosed = true
            defer {
                state.idle = []
                state.connecting = [:]
                state.waiters = []
            }
            return (state.idle + state.leased.values, state.connecting.values, state.waiters)
        }
        for promise in connecting { promise.fail(NIOWebDAVError.clientClosed) }
        for waiter in waiters { waiter.continuation.resume(throwing: NIOWebDAVError.clientClosed) }
        for connection in connections { connection.close(NIOWebDAVError.clientClosed) }
        for connection in connections { try? await connection.channel.closeFuture.get() }
    }

    // MARK: - Permits

    private func acquirePermit() async throws {
        let id = self.state.withLockedValue { state in
            state.nextWaiterID += 1
            return state.nextWaiterID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result = self.state.withLockedValue { state -> Result<Void, any Error>? in
                    if state.isClosed { return .failure(NIOWebDAVError.clientClosed) }
                    // Checked under the lock, so that a cancellation is either seen here or finds the waiter.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.permits > 0 {
                        state.permits -= 1
                        return .success(())
                    }
                    state.waiters.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = self.state.withLockedValue { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func releasePermit() {
        // The permit passes directly to the next waiter, if there is one.
        let next = self.state.withLockedValue { state -> CheckedContinuation<Void, any Error>? in
            if state.waiters.isEmpty {
                state.permits += 1
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume()
    }

    // MARK: - Connecting

    private func connect() async throws -> HTTPConnection {
        let settings = self.settings
        let loop = self.group.next()
        let (id, promise) = try self.state.withLockedValue { state in
            if state.isClosed { throw NIOWebDAVError.clientClosed }
            state.nextWaiterID += 1
            let promise = loop.makePromise(of: HTTPConnection.self)
            state.connecting[state.nextWaiterID] = promise
            return (state.nextWaiterID, promise)
        }
        let attempt = ClientBootstrap(group: loop)
            .connectTimeout(settings.connectTimeout)
            .channelOption(.socketOption(.so_keepalive), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    if let tls = settings.tls {
                        try pipeline.addHandler(NIOSSLClientHandler(context: tls.context, serverHostname: tls.hostname))
                    }
                    // Added one by one because addHTTPClientHandlers() drops `100 Continue`.
                    try pipeline.addHandlers([
                        HTTPRequestEncoder(),
                        ByteToMessageHandler(
                            HTTPResponseDecoder(
                                leftOverBytesStrategy: .dropBytes,
                                informationalResponseStrategy: .forward
                            )
                        ),
                        NIOHTTPRequestHeadersValidator(),
                        HTTPConnectionHandler(eventLoop: channel.eventLoop),
                    ])
                }
            }
            .connect(host: settings.host, port: settings.port)
            .flatMapThrowing { channel in
                HTTPConnection(
                    channel: channel,
                    handler: try channel.pipeline.syncOperations.handler(type: HTTPConnectionHandler.self),
                    timeout: settings.responseTimeout
                )
            }
        // Keep the actual connect future separate from the caller's cancellable wait. If
        // cancellation wins, a later TCP success still needs to close its channel.
        attempt.whenComplete { result in
            if let waiting = self.state.withLockedValue({ $0.connecting.removeValue(forKey: id) }) {
                waiting.completeWith(result)
            } else if case .success(let connection) = result {
                connection.close(CancellationError())
            }
        }

        return try await withTaskCancellationHandler {
            try await promise.futureResult.get()
        } onCancel: {
            self.state.withLockedValue { $0.connecting.removeValue(forKey: id) }?.fail(CancellationError())
        }
    }
}
