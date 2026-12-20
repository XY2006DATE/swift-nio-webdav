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
import NIOEmbedded
import NIOHTTP1
import XCTest

@testable import NIOWebDAV

final class ClientHandlerTests: XCTestCase {
    private var channel: EmbeddedChannel!

    override func setUpWithError() throws {
        self.channel = EmbeddedChannel()
        try self.channel.pipeline.syncOperations.addHTTPClientHandlers()
        try self.channel.pipeline.syncOperations.addHandler(NIOWebDAVClientHandler(host: "h:81", maximumBodySize: 10))
        try self.channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 81)).wait()
    }

    override func tearDown() {
        _ = try? self.channel.finish(acceptAlreadyClosed: true)
    }

    private func sent() throws -> String {
        var result = ""
        while case .byteBuffer(let bytes)? = try self.channel.readOutbound(as: IOData.self) {
            result += String(buffer: bytes)
        }
        return result
    }

    private func receive(_ text: String) throws {
        try self.channel.writeInbound(ByteBuffer(string: text))
    }

    func testWireFormat() throws {
        _ = self.channel.sendWebDAVRequest(.copy("/a%20b", to: "http://h/c", overwrite: false, depth: .zero))
        XCTAssertEqual(
            try self.sent(),
            "COPY /a%20b HTTP/1.1\r\nDestination: http://h/c\r\nOverwrite: F\r\nDepth: 0\r\nHost: h:81\r\n\r\n"
        )
        try self.receive("HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
        _ = self.channel.sendWebDAVRequest(.put("/e", body: ByteBuffer()))
        XCTAssertEqual(try self.sent(), "PUT /e HTTP/1.1\r\nHost: h:81\r\nContent-Length: 0\r\n\r\n")
    }

    func testRequestsAreSentOneAtATime() throws {
        let first = self.channel.sendWebDAVRequest(.get("/1"))
        let second = self.channel.sendWebDAVRequest(.delete("/2"))
        XCTAssertTrue(try self.sent().hasPrefix("GET /1 "))
        try self.receive("HTTP/1.1 102 Processing\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nab")
        XCTAssertEqual(try self.sent(), "")
        try self.receive("cd")
        XCTAssertEqual(String(buffer: try first.wait().body), "abcd")
        XCTAssertTrue(try self.sent().hasPrefix("DELETE /2 "))
        try self.receive("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        XCTAssertEqual(try second.wait().status, .notFound)
    }

    private func assertFails(
        _ future: EventLoopFuture<WebDAVResponse>,
        _ type: NIOWebDAVError.ErrorType,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try future.wait(), line: line) {
            XCTAssertEqual(($0 as? NIOWebDAVError)?.type, type, "\($0)", line: line)
        }
    }

    func testConnectionCloseFailsQueuedRequests() throws {
        let first = self.channel.sendWebDAVRequest(.get("/1"))
        let second = self.channel.sendWebDAVRequest(.get("/2"))
        try self.receive("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(try first.wait().status, .ok)
        self.assertFails(second, .connectionClosed)
        XCTAssertFalse(self.channel.isActive)
        self.assertFails(self.channel.sendWebDAVRequest(.get("/3")), .connectionClosed)
    }

    func testBodyLimit() throws {
        let future = self.channel.sendWebDAVRequest(.get("/1"))
        XCTAssertThrowsError(try self.receive("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n01234567890"))
        self.assertFails(future, .bodyTooLarge)
    }

    func testHeaderInjectionIsRefused() throws {
        var request = WebDAVRequest.get("/")
        request.headers.add(name: "X", value: "a\r\nEvil: 1")
        let future = self.channel.sendWebDAVRequest(request)
        XCTAssertFalse(try self.sent().contains("Evil"))
        _ = try? self.channel.finish()
        XCTAssertThrowsError(try future.wait())
    }
}

private final class Responder: ChannelInboundHandler {
    typealias InboundIn = WebDAVRequest
    typealias OutboundOut = WebDAVResponse

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let request = self.unwrapInboundIn(data)
        let body = ByteBuffer(string: "\(request.method) \(request.path) \(request.body?.readableBytes ?? 0)")
        context.writeAndFlush(self.wrapOutboundOut(WebDAVResponse(status: .ok, body: body)), promise: nil)
    }
}

final class ServerCodecTests: XCTestCase {
    private func exchange(_ text: String, isActiveAfter: Bool = true, line: UInt = #line) throws -> String {
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }
        try channel.pipeline.syncOperations.configureHTTPServerPipeline()
        try channel.pipeline.syncOperations.addHandlers([NIOWebDAVServerCodec(maximumBodySize: 10), Responder()])
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 80)).wait()
        do {
            try channel.writeInbound(ByteBuffer(string: text))
        } catch is HTTPParserError where !isActiveAfter {
            // NIO's decoder reports that the codec closed the connection in the middle of a request.
        }
        XCTAssertEqual(channel.isActive, isActiveAfter, line: line)
        var result = ""
        while case .byteBuffer(let bytes)? = try channel.readOutbound(as: IOData.self) {
            result += String(buffer: bytes)
        }
        return result
    }

    func testPipelinedRequests() throws {
        XCTAssertEqual(
            try self.exchange(
                "PUT /a HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\nabcPROPFIND /b HTTP/1.1\r\nHost: h\r\n\r\n"
            ),
            "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nPUT /a 3HTTP/1.1 200 OK\r\nContent-Length: 13\r\n\r\nPROPFIND /b 0"
        )
    }

    func testExpectContinue() throws {
        let output = try self.exchange(
            "PUT /a HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\nabc"
        )
        XCTAssertTrue(output.hasPrefix("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n"), output)
    }

    func testBodyLimit() throws {
        for framing in [
            "Content-Length: 11\r\n\r\n", "Transfer-Encoding: chunked\r\n\r\nb\r\n01234567890\r\n0\r\n\r\n",
        ] {
            let output = try self.exchange("PUT /a HTTP/1.1\r\nHost: h\r\n\(framing)", isActiveAfter: false)
            XCTAssertTrue(output.hasPrefix("HTTP/1.1 413 "), output)
        }
    }

    func testHeadHasNoBody() throws {
        XCTAssertEqual(
            try self.exchange("HEAD /a HTTP/1.1\r\nHost: h\r\n\r\n"),
            "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n"
        )
    }
}
