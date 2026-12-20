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

/// The state machine that drives the client side of a connection.
///
/// Requests are sent one at a time: many servers mishandle HTTP pipelining. It is generic over the
/// request's bookkeeping so that it can be tested without a channel.
struct WebDAVClientStateMachine<Request> {
    private enum State {
        case idle
        case awaitingHead(Request)
        case receivingBody(Request, WebDAVResponse, keepAlive: Bool)
        case closed
    }

    enum SendAction {
        case write(Request)
        case queued
        case fail(Request)
    }

    enum ReceiveAction {
        case none
        /// The response is complete. If `next` is set it must be written. If `close` is true the server
        /// is closing the connection, and the requests in `failing` can never be sent.
        case complete(Request, WebDAVResponse, next: Request?, close: Bool, failing: [Request])
    }

    private var state: State = .idle
    private var queue = CircularBuffer<Request>()
    private let maximumBodySize: Int

    init(maximumBodySize: Int) {
        self.maximumBodySize = maximumBodySize
    }

    mutating func send(_ request: Request) -> SendAction {
        switch self.state {
        case .idle:
            self.state = .awaitingHead(request)
            return .write(request)
        case .awaitingHead, .receivingBody:
            self.queue.append(request)
            return .queued
        case .closed:
            return .fail(request)
        }
    }

    mutating func receive(_ part: HTTPClientResponsePart) throws -> ReceiveAction {
        switch (self.state, part) {
        case (.closed, _):
            return .none
        case (.awaitingHead, .head(let head)) where (100..<200).contains(head.status.code):
            return .none
        case (.awaitingHead(let request), .head(let head)):
            let response = WebDAVResponse(status: head.status, headers: head.headers)
            self.state = .receivingBody(request, response, keepAlive: head.isKeepAlive)
            return .none
        case (.receivingBody(let request, var response, let keepAlive), .body(var bytes)):
            guard response.body.readableBytes + bytes.readableBytes <= self.maximumBodySize else {
                throw NIOWebDAVError.bodyTooLarge(limit: self.maximumBodySize)
            }
            // Drop the state's reference to the buffer so that appending does not copy it.
            self.state = .idle
            response.body.writeBuffer(&bytes)
            self.state = .receivingBody(request, response, keepAlive: keepAlive)
            return .none
        case (.receivingBody(let request, let response, let keepAlive), .end):
            guard keepAlive else {
                return .complete(request, response, next: nil, close: true, failing: self.close(excludingCurrent: true))
            }
            let next = self.queue.popFirst()
            self.state = next.map { .awaitingHead($0) } ?? .idle
            return .complete(request, response, next: next, close: false, failing: [])
        case (.idle, _), (.awaitingHead, _), (.receivingBody, _):
            throw NIOWebDAVError.unexpectedResponse(nil, reason: "no request is awaiting this response")
        }
    }

    /// Stop accepting requests and return those that did not complete, in order.
    mutating func close() -> [Request] {
        self.close(excludingCurrent: false)
    }

    private mutating func close(excludingCurrent: Bool) -> [Request] {
        var failing = Array(self.queue)
        self.queue.removeAll()
        switch self.state {
        case .awaitingHead(let request), .receivingBody(let request, _, _):
            if !excludingCurrent { failing.insert(request, at: 0) }
        case .idle, .closed:
            ()
        }
        self.state = .closed
        return failing
    }
}
