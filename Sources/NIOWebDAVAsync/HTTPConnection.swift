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

import NIOCore
import NIOHTTP1
import NIOWebDAV

/// The server answered with an error before the whole request body was sent, so the rest is not wanted.
struct EarlyResponse: Error {}

/// The connection was already closed when a request was about to be sent, so nothing was sent.
struct StaleConnection: Error {}

/// Runs one request at a time on an HTTP/1.1 connection, streaming both bodies with backpressure.
///
/// The response is pulled with ``nextPart(timeout:)``: while received parts are waiting to be consumed,
/// `read` events are held back, so nothing more is read from the socket. Nothing is held back when no
/// request is active, so that the server closing an idle connection is noticed.
final class HTTPConnectionHandler: ChannelDuplexHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias InboundOut = Never
    typealias OutboundIn = HTTPClientRequestPart
    typealias OutboundOut = HTTPClientRequestPart

    private struct Exchange {
        var declaredLength: UInt64?
        var sentLength: UInt64 = 0
        var requestDone = false
        var responseDone = false
        var keepAlive = true
        var status: UInt?
    }

    private let loop: EventLoop
    private var context: ChannelHandlerContext?
    private var exchange: Exchange?
    /// Why the connection cannot be used any more. Parts received earlier can still be consumed.
    private var failure: (any Error)?
    private var parts = CircularBuffer<HTTPClientResponsePart>()
    private var readIsHeld = false
    private var partPromise: EventLoopPromise<HTTPClientResponsePart?>?
    private var writePromise: EventLoopPromise<Void>?
    private var partTimeout: Scheduled<Void>?
    private var idleTimeout: Scheduled<Void>?

    init(eventLoop: EventLoop) {
        self.loop = eventLoop
    }

    // MARK: Called by HTTPConnection on the event loop

    /// - parameter hasBody: If false, the request is sent completely, and ``finishRequest()`` must not be called.
    func start(_ head: HTTPRequestHead, hasBody: Bool, declaredLength: UInt64?) throws {
        self.idleTimeout?.cancel()
        self.idleTimeout = nil
        guard self.failure == nil, self.exchange == nil, let context = self.context, context.channel.isActive else {
            throw StaleConnection()
        }
        self.exchange = Exchange(declaredLength: declaredLength, requestDone: !hasBody)
        context.write(self.wrapOutboundOut(.head(head)), promise: nil)
        if !hasBody { context.write(self.wrapOutboundOut(.end(nil)), promise: nil) }
        context.flush()
    }

    func write(_ bytes: ByteBuffer, timeout: TimeAmount) -> EventLoopFuture<Void> {
        let loop = self.loop
        if let failure = self.failure { return loop.makeFailedFuture(failure) }
        guard let context = self.context, var exchange = self.exchange, !exchange.requestDone else {
            return loop.makeFailedFuture(NIOWebDAVError.connectionClosed)
        }
        if self.hasEarlyResponse { return loop.makeFailedFuture(EarlyResponse()) }
        exchange.sentLength += UInt64(bytes.readableBytes)
        if let declared = exchange.declaredLength, exchange.sentLength > declared {
            return loop.makeFailedFuture(
                NIOWebDAVError.bodyLengthMismatch(expected: declared, actual: exchange.sentLength)
            )
        }
        self.exchange = exchange

        let promise = loop.makePromise(of: Void.self)
        self.writePromise = promise
        let timer = loop.assumeIsolated().scheduleTask(in: timeout) {
            self.fail(NIOWebDAVError.timeout("the server stopped accepting data"))
        }
        promise.futureResult.whenComplete { _ in timer.cancel() }
        context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(bytes))), promise: promise)
        return promise.futureResult
    }

    func finishRequest() throws {
        if let failure = self.failure {
            // The server can answer and close the connection before it has the whole request. Use that answer.
            guard self.exchange?.status != nil else { throw failure }
            self.exchange!.requestDone = true
            return
        }
        guard let context = self.context, let exchange = self.exchange else { throw NIOWebDAVError.connectionClosed }
        if let declared = exchange.declaredLength, exchange.sentLength != declared {
            throw NIOWebDAVError.bodyLengthMismatch(expected: declared, actual: exchange.sentLength)
        }
        self.exchange!.requestDone = true
        context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
    }

    /// Whether the server answered with an error although the request is incomplete.
    var hasEarlyResponse: Bool {
        guard let exchange = self.exchange, !exchange.requestDone, let status = exchange.status else { return false }
        return status >= 300
    }

    /// - parameter failsOnTimeout: If false, `nil` is returned on timeout and the connection stays usable.
    func nextPart(timeout: TimeAmount, failsOnTimeout: Bool) -> EventLoopFuture<HTTPClientResponsePart?> {
        let loop = self.loop
        // Received parts stay available after the connection closed and this handler was removed.
        if let part = self.parts.popFirst() {
            if self.parts.isEmpty, let context = self.context { self.releaseRead(context: context) }
            return loop.makeSucceededFuture(part)
        }
        if let failure = self.failure { return loop.makeFailedFuture(failure) }

        let promise = loop.makePromise(of: HTTPClientResponsePart?.self)
        self.partPromise = promise
        self.partTimeout = loop.assumeIsolated().scheduleTask(in: timeout) {
            if failsOnTimeout {
                self.fail(NIOWebDAVError.timeout("no response within \(timeout.nanoseconds / 1_000_000) ms"))
            } else {
                self.takePartPromise()?.succeed(nil)
            }
        }
        return promise.futureResult
    }

    /// End the exchange. Returns whether another request can be sent; if not, the connection is closed.
    func finishExchange(idleTimeout: TimeAmount) -> Bool {
        guard let context = self.context, self.failure == nil, let exchange = self.exchange,
            exchange.requestDone, exchange.responseDone, exchange.keepAlive, self.parts.isEmpty
        else {
            self.fail(NIOWebDAVError.connectionClosed)
            return false
        }
        self.exchange = nil
        self.idleTimeout = context.eventLoop.assumeIsolated().scheduleTask(in: idleTimeout) {
            self.fail(NIOWebDAVError.connectionClosed)
        }
        return true
    }

    /// Fail whatever is outstanding and close the connection.
    func fail(_ error: any Error) {
        // A deliberate cancellation must not drain an already buffered successful response.
        if error is CancellationError || (error as? NIOWebDAVError)?.type == .clientClosed {
            self.parts.removeAll()
            self.failure = error
        }
        if self.failure == nil { self.failure = error }
        self.idleTimeout?.cancel()
        self.idleTimeout = nil
        self.takePartPromise()?.fail(error)
        self.writePromise?.fail(error)
        self.writePromise = nil
        self.context?.close(promise: nil)
    }

    // MARK: ChannelHandler

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.fail(NIOWebDAVError.connectionClosed)
        self.context = nil
    }

    func channelInactive(context: ChannelHandlerContext) {
        self.fail(NIOWebDAVError.connectionClosed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // Truncated HTTP: the connection closed in the middle of a response.
        if case .some(.invalidEOFState) = error as? HTTPParserError {
            self.fail(NIOWebDAVError.connectionClosed)
        } else {
            self.fail(error)
        }
    }

    func read(context: ChannelHandlerContext) {
        if self.parts.isEmpty {
            context.read()
        } else {
            self.readIsHeld = true
        }
    }

    private func releaseRead(context: ChannelHandlerContext) {
        if self.readIsHeld {
            self.readIsHeld = false
            context.read()
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = self.unwrapInboundIn(data)
        guard self.failure == nil else { return }
        guard var exchange = self.exchange, !exchange.responseDone else {
            return self.fail(NIOWebDAVError.unexpectedResponse(nil, reason: "no request is awaiting this response"))
        }
        switch part {
        case .head(let head) where (100..<200).contains(head.status.code):
            ()
        case .head(let head):
            exchange.status = head.status.code
            exchange.keepAlive = head.isKeepAlive
        case .body:
            ()
        case .end:
            exchange.responseDone = true
        }
        self.exchange = exchange
        if let promise = self.takePartPromise() {
            promise.succeed(part)
        } else {
            self.parts.append(part)
        }
        if self.hasEarlyResponse {
            self.writePromise?.fail(EarlyResponse())
            self.writePromise = nil
        }
    }

    private func takePartPromise() -> EventLoopPromise<HTTPClientResponsePart?>? {
        self.partTimeout?.cancel()
        self.partTimeout = nil
        defer { self.partPromise = nil }
        return self.partPromise
    }
}

@available(*, unavailable)
extension HTTPConnectionHandler: Sendable {}

/// Async access to a channel with an ``HTTPConnectionHandler``.
@available(macOS 10.15, iOS 13, tvOS 13, watchOS 6, *)
struct HTTPConnection: Sendable {
    let channel: Channel
    private let handler: NIOLoopBound<HTTPConnectionHandler>
    private let timeout: TimeAmount

    /// Must be called on the channel's event loop.
    init(channel: Channel, handler: HTTPConnectionHandler, timeout: TimeAmount) {
        self.channel = channel
        self.handler = NIOLoopBound(handler, eventLoop: channel.eventLoop)
        self.timeout = timeout
    }

    var id: ObjectIdentifier { ObjectIdentifier(self.channel) }

    private func submit<Result: Sendable>(
        _ body: @escaping @Sendable (HTTPConnectionHandler) throws -> Result
    ) async throws -> Result {
        try await self.channel.eventLoop.submit { try body(self.handler.value) }.get()
    }

    func start(_ head: HTTPRequestHead, hasBody: Bool, declaredLength: UInt64?) async throws {
        try await self.submit { try $0.start(head, hasBody: hasBody, declaredLength: declaredLength) }
    }

    /// Write part of the request body. Returns once it was handed to the operating system.
    func write(_ bytes: ByteBuffer) async throws {
        // Small pieces, so that the timeout measures progress. Empty ones would end a chunked body.
        var bytes = bytes
        while let piece = bytes.readSlice(length: min(bytes.readableBytes, 256 * 1024)), piece.readableBytes > 0 {
            try await self.channel.eventLoop.flatSubmit {
                self.handler.value.write(piece, timeout: self.timeout)
            }.get()
        }
    }

    func finishRequest() async throws {
        try await self.submit { try $0.finishRequest() }
    }

    func hasEarlyResponse() async throws -> Bool {
        try await self.submit { $0.hasEarlyResponse }
    }

    func nextPart() async throws -> HTTPClientResponsePart {
        try Task.checkCancellation()
        let part = try await self.channel.eventLoop.flatSubmit {
            self.handler.value.nextPart(timeout: self.timeout, failsOnTimeout: true)
        }.get()
        return part!  // Only nil on a timeout that does not fail.
    }

    /// The next part, or `nil` if there is none within `timeout`.
    func nextPart(within timeout: TimeAmount) async throws -> HTTPClientResponsePart? {
        try await self.channel.eventLoop.flatSubmit {
            self.handler.value.nextPart(timeout: timeout, failsOnTimeout: false)
        }.get()
    }

    /// The next part of the response body, or `nil` at its end.
    func nextBodyChunk() async throws -> ByteBuffer? {
        while true {
            switch try await self.nextPart() {
            case .body(let bytes): return bytes
            case .end: return nil
            case .head: continue
            }
        }
    }

    func collectBody(limit: Int) async throws -> ByteBuffer {
        var result = ByteBuffer()
        while var chunk = try await self.nextBodyChunk() {
            guard result.readableBytes + chunk.readableBytes <= limit else {
                throw NIOWebDAVError.bodyTooLarge(limit: limit)
            }
            result.writeBuffer(&chunk)
        }
        return result
    }

    func finishExchange(idleTimeout: TimeAmount) async -> Bool {
        (try? await self.submit { $0.finishExchange(idleTimeout: idleTimeout) }) ?? false
    }

    func close(_ error: any Error) {
        self.channel.eventLoop.execute { self.handler.value.fail(error) }
    }
}
