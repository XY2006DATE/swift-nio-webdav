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

/// The server side of WebDAV: turns HTTP messages into ``WebDAVRequest``s, and ``WebDAVResponse``s into HTTP.
///
/// Put it after NIO's HTTP/1.1 server handlers, which `configureHTTPServerPipeline()` adds and which hold
/// back pipelined requests until the previous one is answered. Write exactly one response per request.
///
/// Bodies are held in memory. Requests with a body larger than `maximumBodySize` are answered with
/// `413 Payload Too Large`. `Expect: 100-continue` is handled here.
public final class NIOWebDAVServerCodec: ChannelDuplexHandler {
    public typealias InboundIn = HTTPServerRequestPart
    public typealias InboundOut = WebDAVRequest
    public typealias OutboundIn = WebDAVResponse
    public typealias OutboundOut = HTTPServerResponsePart

    private enum State {
        case idle
        case receiving(WebDAVRequest, keepAlive: Bool)
        case awaitingResponse(HTTPMethod, keepAlive: Bool)
        /// A response that ends the connection was sent; anything else from the client is ignored.
        case closing
    }

    private var state: State = .idle
    private let maximumBodySize: Int

    public init(maximumBodySize: Int = 1024 * 1024) {
        self.maximumBodySize = maximumBodySize
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch (self.state, self.unwrapInboundIn(data)) {
        case (.idle, .head(let head)):
            let length = head.headers.first(name: "Content-Length").flatMap { Int($0) } ?? 0
            guard length <= self.maximumBodySize else {
                return self.refuse(head.method, context: context)
            }
            if head.headers[canonicalForm: "Expect"].contains(where: { $0.lowercased() == "100-continue" }) {
                context.writeAndFlush(
                    self.wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .continue))),
                    promise: nil
                )
            }
            let request = WebDAVRequest(method: head.method, path: head.uri, headers: head.headers)
            self.state = .receiving(request, keepAlive: head.isKeepAlive)

        case (.receiving(var request, let keepAlive), .body(var bytes)):
            guard (request.body?.readableBytes ?? 0) + bytes.readableBytes <= self.maximumBodySize else {
                return self.refuse(request.method, context: context)
            }
            self.state = .idle  // Drops a reference to the body, so that appending does not copy it.
            request.body.setOrWriteBuffer(&bytes)
            self.state = .receiving(request, keepAlive: keepAlive)

        case (.receiving(let request, let keepAlive), .end):
            self.state = .awaitingResponse(request.method, keepAlive: keepAlive)
            context.fireChannelRead(self.wrapInboundOut(request))

        case (.idle, _), (.receiving, _), (.awaitingResponse, _), (.closing, _):
            ()
        }
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard case .awaitingResponse(let method, let keepAlive) = self.state else {
            promise?.fail(NIOWebDAVError.unexpectedResponse(nil, reason: "no request is awaiting a response"))
            return
        }
        self.respond(
            self.unwrapOutboundIn(data),
            to: method,
            keepAlive: keepAlive,
            context: context,
            promise: promise
        )
    }

    private func refuse(_ method: HTTPMethod, context: ChannelHandlerContext) {
        self.respond(
            WebDAVResponse(status: .payloadTooLarge),
            to: method,
            keepAlive: false,
            context: context,
            promise: nil
        )
        context.flush()
    }

    private func respond(
        _ response: WebDAVResponse,
        to method: HTTPMethod,
        keepAlive: Bool,
        context: ChannelHandlerContext,
        promise: EventLoopPromise<Void>?
    ) {
        var head = HTTPResponseHead(version: .http1_1, status: response.status, headers: response.headers)
        // A handler that answers HEAD without a body sets the length itself.
        if method != .HEAD || !head.headers.contains(name: "Content-Length") {
            head.headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.readableBytes)")
        }
        if !keepAlive { head.headers.replaceOrAdd(name: "Connection", value: "close") }

        self.state = keepAlive ? .idle : .closing
        context.write(self.wrapOutboundOut(.head(head)), promise: nil)
        if method != .HEAD, response.body.readableBytes > 0 {
            context.write(self.wrapOutboundOut(.body(.byteBuffer(response.body))), promise: nil)
        }
        let end = context.write(self.wrapOutboundOut(.end(nil)))
        end.cascade(to: promise)
        if !keepAlive {
            let channel = context.channel
            end.whenComplete { _ in channel.close(promise: nil) }
        }
    }
}

@available(*, unavailable)
extension NIOWebDAVServerCodec: Sendable {}
