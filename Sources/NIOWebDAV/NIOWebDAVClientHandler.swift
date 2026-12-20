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

/// A request to be sent by ``NIOWebDAVClientHandler``, with the promise that receives its response.
///
/// ``Channel/sendWebDAVRequest(_:)`` writes one for you.
public struct WebDAVClientRequest: Sendable {
    public var request: WebDAVRequest

    /// Completed with the response. Error statuses succeed the promise: they are protocol-level
    /// answers. Use ``WebDAVResponse/requireSuccess()`` to turn them into errors.
    public var responsePromise: EventLoopPromise<WebDAVResponse>?

    public init(request: WebDAVRequest, responsePromise: EventLoopPromise<WebDAVResponse>?) {
        self.request = request
        self.responsePromise = responsePromise
    }
}

/// A `ChannelDuplexHandler` that implements the client side of WebDAV.
///
/// Put it after NIO's HTTP/1.1 client handlers, which `addHTTPClientHandlers()` adds. Requests are sent
/// one at a time, in the order they are written; those written while another is outstanding are queued.
///
/// Bodies are held in memory. For streaming, reconnection and authentication use `WebDAVClient` from
/// the `NIOWebDAVAsync` module.
public final class NIOWebDAVClientHandler {
    private typealias Pending = (request: WebDAVClientRequest, writePromise: EventLoopPromise<Void>?)

    private var stateMachine: WebDAVClientStateMachine<Pending>
    private let host: String

    /// Construct a new ``NIOWebDAVClientHandler``.
    ///
    /// - parameters:
    ///     - host: The value of the `Host` header: the server's name, with the port if it is not the default.
    ///     - maximumBodySize: The largest response body to accept.
    public init(host: String, maximumBodySize: Int = 64 * 1024 * 1024) {
        self.host = host
        self.stateMachine = WebDAVClientStateMachine(maximumBodySize: maximumBodySize)
    }
}

@available(*, unavailable)
extension NIOWebDAVClientHandler: Sendable {}

extension NIOWebDAVClientHandler: ChannelDuplexHandler {
    public typealias InboundIn = HTTPClientResponsePart
    public typealias InboundOut = Never
    public typealias OutboundIn = WebDAVClientRequest
    public typealias OutboundOut = HTTPClientRequestPart

    public func handlerRemoved(context: ChannelHandlerContext) {
        self.failAll(NIOWebDAVError.handlerRemoved)
    }

    public func channelInactive(context: ChannelHandlerContext) {
        self.failAll(NIOWebDAVError.connectionClosed)
        context.fireChannelInactive()
    }

    /// Errors from earlier handlers, such as a TLS failure or malformed HTTP, are fatal to the connection.
    public func errorCaught(context: ChannelHandlerContext, error: Error) {
        self.failAll(error)
        context.fireErrorCaught(error)
        context.close(promise: nil)
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        do {
            switch try self.stateMachine.receive(self.unwrapInboundIn(data)) {
            case .none:
                ()
            case .complete(let pending, let response, let next, let close, let failing):
                // Write the next request first, so that order is kept if the promise's callbacks send more.
                if let next { self.write(next, context: context) }
                if next != nil { context.flush() }
                if close { context.close(promise: nil) }
                pending.request.responsePromise?.succeed(response)
                Self.fail(failing, with: NIOWebDAVError.connectionClosed)
            }
        } catch {
            self.failAll(error)
            context.fireErrorCaught(error)
            context.close(promise: nil)
        }
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch self.stateMachine.send((self.unwrapOutboundIn(data), promise)) {
        case .write(let pending): self.write(pending, context: context)
        case .queued: ()
        case .fail(let pending): Self.fail([pending], with: NIOWebDAVError.connectionClosed)
        }
    }

    private func write(_ pending: Pending, context: ChannelHandlerContext) {
        let request = pending.request.request
        context.write(self.wrapOutboundOut(.head(request.head(host: self.host))), promise: nil)
        if let body = request.body, body.readableBytes > 0 {
            context.write(self.wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        }
        context.write(self.wrapOutboundOut(.end(nil)), promise: pending.writePromise)
    }

    private func failAll(_ error: Error) {
        Self.fail(self.stateMachine.close(), with: error)
    }

    private static func fail(_ requests: [Pending], with error: Error) {
        for pending in requests {
            pending.writePromise?.fail(error)
            pending.request.responsePromise?.fail(error)
        }
    }
}

extension WebDAVRequest {
    /// The HTTP head for this request, with `Host` and, if the length of the body is known, `Content-Length`.
    public func head(host: String) -> HTTPRequestHead {
        var headers = self.headers
        headers.replaceOrAdd(name: "Host", value: host)
        // Without a Content-Length NIO would send PUT requests chunked, which many servers refuse.
        if let body = self.body {
            headers.replaceOrAdd(name: "Content-Length", value: "\(body.readableBytes)")
        }
        return HTTPRequestHead(version: .http1_1, method: self.method, uri: self.path, headers: headers)
    }
}

extension Channel {
    /// Send a request through the ``NIOWebDAVClientHandler`` in this channel's pipeline.
    ///
    /// Safe to call from any thread.
    ///
    /// - returns: A future for the response. Error statuses succeed the future.
    public func sendWebDAVRequest(_ request: WebDAVRequest) -> EventLoopFuture<WebDAVResponse> {
        let promise = self.eventLoop.makePromise(of: WebDAVResponse.self)
        self.writeAndFlush(WebDAVClientRequest(request: request, responsePromise: promise)).cascadeFailure(to: promise)
        return promise.futureResult
    }
}
