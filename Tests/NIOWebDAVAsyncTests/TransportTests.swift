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

import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOWebDAV
import XCTest

@testable import NIOWebDAVAsync

/// Tests of how ``WebDAVClient`` copes with servers that close, stall, refuse or redirect.
final class TransportTests: XCTestCase {
    private static let ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"

    private func withServer(
        _ script: @escaping @Sendable (ScriptedConnection, Int) async throws -> Void,
        configure: (inout WebDAVClient.Configuration) -> Void = { _ in },
        _ body: (WebDAVClient) async throws -> Void
    ) async throws {
        let server = try await ScriptedServer(script)
        defer { server.stop() }
        var configuration = WebDAVClient.Configuration(
            url: .init(isSecure: false, host: "127.0.0.1", port: server.port)
        )
        configuration.responseTimeout = .seconds(5)
        configure(&configuration)
        do {
            try await WebDAVClient.withClient(configuration) { try await body($0) }
        } catch {
            // XCTest would describe the most recently thrown error, which can be one from the server.
            XCTFail("\(error)")
        }
    }

    func testConnectionsAreReused() async throws {
        let connections = NIOLockedValueBox(0)
        try await self.withServer { connection, _ in
            connections.withLockedValue { $0 += 1 }
            while try await connection.readHead() != nil { try await connection.send(Self.ok) }
        } _: { client in
            for _ in 0..<5 { _ = try await client.download("f") }
            XCTAssertEqual(connections.withLockedValue { $0 }, 1)
        }
    }

    func testServerClosesAfterEachResponse() async throws {
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            try await connection.send(Self.ok)
        } _: { client in
            // Without a Connection header the client learns of it only when it notices the close, or too late.
            for _ in 0..<30 { _ = try await client.download("f") }
        }
    }

    func testReadsAreRepeatedIfAReusedConnectionCloses() async throws {
        try await self.withServer { connection, index in
            _ = try await connection.readHead()
            try await connection.send(Self.ok)
            if index > 0 { return }
            _ = try await connection.readHead()  // Close without an answer.
        } _: { client in
            _ = try await client.download("f")
            _ = try await client.download("f")
        }
    }

    func testChangesAreNotRepeated() async throws {
        let deletes = NIOLockedValueBox(0)
        try await self.withServer { connection, _ in
            while let head = try await connection.readHead() {
                if head.hasPrefix("DELETE") {
                    deletes.withLockedValue { $0 += 1 }
                    return
                }
                try await connection.send(Self.ok)
            }
        } _: { client in
            _ = try await client.download("f")
            await assertFails(.connectionClosed) { try await client.delete("f") }
            XCTAssertEqual(deletes.withLockedValue { $0 }, 1)
        }
    }

    func testTruncatedDownloadFails() async throws {
        for framing in ["Content-Length: 10\r\n\r\nabc", "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n"] {
            try await self.withServer { connection, _ in
                _ = try await connection.readHead()
                try await connection.send("HTTP/1.1 200 OK\r\n\(framing)")
            } _: { client in
                var received = ""
                await assertFails(.connectionClosed) {
                    try await client.download("f") { received += String(buffer: $0) }
                }
                XCTAssertEqual(received, "abc")
            }
        }
    }

    func testSilentServerTimesOut() async throws {
        try await self.withServer {
            connection,
            _ in
            _ = try await connection.readHead()
            _ = try await connection.readHead()
        } configure: {
            $0.responseTimeout = .milliseconds(200)
        } _: { client in
            await assertFails(.timeout) { try await client.download("f") }
        }
    }

    func testServerThatStopsReadingTimesOut() async throws {
        try await self.withServer {
            connection,
            _ in
            _ = try await connection.readHead()
            try await connection.send("HTTP/1.1 100 Continue\r\n\r\n")
            try await Task.sleep(nanoseconds: 10_000_000_000)
        } configure: {
            $0.responseTimeout = .milliseconds(300)
        } _: { client in
            await assertFails(.timeout) {
                try await client.upload(to: "f", length: nil) { writer in
                    while true { try await writer.write(ByteBuffer(repeating: 0, count: 1 << 20)) }
                }
            }
        }
    }

    func testCancellation() async throws {
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            try await connection.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")
            _ = try await connection.readHead()
        } configure: {
            $0.maximumConnections = 1
        } _: { client in
            let started = AsyncStream<Void>.makeStream()
            let active = Task { try await client.download("f") { _ in started.continuation.yield() } }
            var iterator = started.stream.makeAsyncIterator()
            await iterator.next()
            let waiting = Task { try await client.download("g") }  // Waits for a connection.
            waiting.cancel()
            active.cancel()
            for result in [await active.result.map { _ in }, await waiting.result.map { _ in }] {
                XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
            }
        }
    }

    func testCloseFailsOutstandingOperations() async throws {
        let started = AsyncStream<Void>.makeStream()
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            started.continuation.yield()
            _ = try await connection.readHead()
        } _: { client in
            let active = Task { try await client.download("f") }
            var iterator = started.stream.makeAsyncIterator()
            await iterator.next()
            await client.close()
            await assertFails(.clientClosed) { try await active.value }
            await assertFails(.clientClosed) { try await client.download("f") }
        }
    }

    func testCancellationDoesNotDrainBufferedResponse() async throws {
        try await self.withServer { connection, _ in
            while try await connection.readHead() != nil { try await connection.send(Self.ok) }
        } configure: {
            $0.maximumConnections = 1
        } _: { client in
            let task = Task {
                try await client.download("f") { _ in withUnsafeCurrentTask { $0?.cancel() } }
            }
            let result = await task.result
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
            let next = try await client.download("g")
            XCTAssertEqual(String(buffer: next), "ok")
            await assertFails(.clientClosed) {
                try await client.download("h") { _ in await client.close() }
            }
        }
    }

    func testResumeChecksRangeEndAndBodyLength() async throws {
        for range in ["2-4/10", "2-4/5", "2-0/5", "2-invalid", "2-4/*"] {
            try await self.withServer { connection, _ in
                _ = try await connection.readHead()
                try await connection.send(
                    "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(range)\r\nContent-Length: 2\r\n\r\nok"
                )
            } _: { client in
                await assertFails(.unexpectedResponse) {
                    try await client.download("f", offset: 2) { _ in XCTFail("invalid bytes delivered") }
                }
            }
        }
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            try await connection.send(
                "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-4/5\r\n"
                    + "Transfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n"
            )
        } _: { client in
            await assertFails(.bodyLengthMismatch) { try await client.download("f", offset: 2) { _ in } }
        }
    }

    func testUploadCannotSucceedBeforeSendingData() async throws {
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            try await connection.send("HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
        } _: { client in
            await assertFails(.unexpectedResponse) {
                try await client.upload(to: "file", length: 5) { _ in XCTFail("server already replied") }
            }
        }
    }

    func testDownloadAppliesBackpressure() async throws {
        let sent = NIOLockedValueBox(0)
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            try await connection.send("HTTP/1.1 200 OK\r\nContent-Length: \(100 << 20)\r\n\r\n")
            let chunk = String(repeating: "x", count: 1 << 20)
            for _ in 0..<100 {
                try await connection.send(chunk)
                sent.withLockedValue { $0 += 1 }
            }
            _ = try await connection.readHead()
        } _: { client in
            var isFirst = true
            var received = 0
            try await client.download("f") { chunk in
                received += chunk.readableBytes
                if isFirst {
                    isFirst = false
                    try await Task.sleep(nanoseconds: 500_000_000)
                    // Socket buffers hold some, but not all.
                    XCTAssertLessThan(sent.withLockedValue { $0 }, 50)
                }
            }
            XCTAssertEqual(received, 100 << 20)
        }
    }

    // MARK: - Uploads

    private func upload(_ client: WebDAVClient, runs: NIOLockedValueBox<Int>) async throws {
        try await client.upload(to: "f", length: 3) { writer in
            runs.withLockedValue { $0 += 1 }
            try await writer.write(ByteBuffer(string: "abc"))
        }
    }

    func testUploadIsAuthenticatedBeforeTheBodyIsSent() async throws {
        let runs = NIOLockedValueBox(0)
        try await self.withServer { connection, _ in
            let head = try await connection.readHead()!
            guard head.contains("Authorization: Basic dTpw\r\n") else {
                // Closes the connection, because the body of an upload would be missing.
                return try await connection.send(
                    "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\n\r\n"
                )
            }
            if head.hasPrefix("PROPFIND") {
                return try await connection.send("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
            }
            try await connection.send("HTTP/1.1 100 Continue\r\n\r\n")
            let body = try await connection.readBody(3)
            XCTAssertEqual(body, "abc")
            try await connection.send("HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
        } configure: {
            $0.credentials = .password(username: "u", password: "p")
        } _: { client in
            try await self.upload(client, runs: runs)
            XCTAssertEqual(runs.withLockedValue { $0 }, 1)
        }
    }

    func testServersThatIgnoreOrRefuseExpect() async throws {
        for refuses in [false, true] {
            let runs = NIOLockedValueBox(0)
            try await self.withServer { connection, _ in
                let head = try await connection.readHead()!
                if refuses, head.contains("Expect:") {
                    return try await connection.send("HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\n\r\n")
                }
                _ = try await connection.readBody(3)
                try await connection.send("HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
            } configure: {
                $0.continueTimeout = .milliseconds(100)
            } _: { client in
                try await self.upload(client, runs: runs)
                XCTAssertEqual(runs.withLockedValue { $0 }, 1)
            }
        }
    }

    func testErrorDuringUploadStopsIt() async throws {
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            try await connection.send("HTTP/1.1 100 Continue\r\n\r\n")
            _ = try await connection.readBody(1000)
            try await connection.send("HTTP/1.1 507 Insufficient Storage\r\nContent-Length: 0\r\n\r\n")
            _ = try await Task.sleep(nanoseconds: 5_000_000_000)  // Does not read the rest.
        } _: { client in
            await assertFails(.unsuccessfulStatus, status: .insufficientStorage) {
                try await client.upload(to: "f", length: nil) { writer in
                    while true { try await writer.write(ByteBuffer(repeating: 0, count: 1 << 16)) }
                }
            }
        }
    }

    // MARK: - Redirects and authentication

    func testRedirects() async throws {
        try await self.withServer { connection, _ in
            while let head = try await connection.readHead() {
                let location: String
                switch head.split(separator: " ")[1] {
                case "/a": location = "/b%20c"
                case "/b%20c":
                    try await connection.send(Self.ok)
                    continue
                case "/loop": location = "/loop"
                default: location = "http://other.example/"
                }
                try await connection.send("HTTP/1.1 301 Moved\r\nLocation: \(location)\r\nContent-Length: 0\r\n\r\n")
            }
        } _: { client in
            let body = try await client.download("a")
            XCTAssertEqual(String(buffer: body), "ok")
            await assertFails(.unsuccessfulStatus, status: .movedPermanently) { try await client.download("loop") }
            await assertFails(.unsuccessfulStatus, status: .movedPermanently) { try await client.download("other") }
            await assertFails(.unsuccessfulStatus, status: .movedPermanently) { try await client.delete("a") }
        }
    }

    func testEndlessStaleChallengesEnd() async throws {
        try await self.withServer { connection, _ in
            while try await connection.readHead() != nil {
                try await connection.send(
                    "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Digest realm=\"r\", nonce=\"n\", stale=true\r\n"
                        + "Content-Length: 0\r\n\r\n"
                )
            }
        } configure: {
            $0.credentials = .password(username: "u", password: "p")
        } _: { client in
            await assertFails(.unsuccessfulStatus, status: .unauthorized) { try await client.download("f") }
        }
    }

    func testRedirectsCannotLeaveBaseDirectory() async throws {
        for target in ["/dav-other/f", "/dav/%2e%2e/file", "/dav/..%2ffile", "//elsewhere.test/dav"] {
            try await self.withServer { connection, _ in
                while let head = try await connection.readHead() {
                    XCTAssertTrue(head.hasPrefix("GET /dav/file "))
                    try await connection.send(
                        "HTTP/1.1 302 Found\r\nLocation: \(target)\r\nContent-Length: 0\r\n\r\n"
                    )
                }
            } configure: {
                $0.url.path = "/dav/"
                $0.credentials = .bearer("test-token")
            } _: { client in
                await assertFails(.unsuccessfulStatus, status: .found) { try await client.download("file") }
            }
        }
    }

    func testListingOnlyReturnsDistinctImmediateChildren() async throws {
        let hrefs = [
            "/dav/a/", "/dav/a/%E4%BD%A0%20x", "100%25.txt", "/dav/a/ok/", "/dav/a/ok/",
            "/dav/sibling", "/dav/a/ok/child", "/dav/a/..", "/dav/a/%2e%2E", "/dav/a%2Ffake",
            "/dav/a/b%2Fc", "/dav/a/%5Cescape", "/dav/a/%00", "http://other.test/dav/a/other",
        ]
        let entries = hrefs.map { href in
            let type = href.hasSuffix("/") ? "<collection/>" : ""
            return "<response><href>\(href)</href><propstat><prop><resourcetype>\(type)</resourcetype></prop>"
                + "<status>HTTP/1.1 200 OK</status></propstat></response>"
        }
        for omitSelf in [false, true] {
            let xml = "<multistatus xmlns='DAV:'>" + entries.dropFirst(omitSelf ? 1 : 0).joined() + "</multistatus>"
            try await self.withServer { connection, _ in
                _ = try await connection.readHead()
                try await connection.send(
                    "HTTP/1.1 207 Multi-Status\r\nContent-Length: \(xml.utf8.count)\r\n\r\n\(xml)"
                )
            } configure: {
                $0.url.path = "/dav"
            } _: { client in
                let items = try await client.list("/a/")
                XCTAssertEqual(items.map(\.path), ["a/你 x", "a/100%.txt", "a/ok/"])
                XCTAssertEqual(try client.requestTarget(for: items[0].path), "/dav/a/%E4%BD%A0%20x")
            }
        }
    }

    func testMissingMultistatusIsNotASuccessfulChange() async throws {
        for entry in ["", "<response><href>/item</href></response>"] {
            let xml = "<multistatus xmlns='DAV:'>\(entry)</multistatus>"
            try await self.withServer { connection, _ in
                while try await connection.readHead() != nil {
                    try await connection.send(
                        "HTTP/1.1 207 Multi-Status\r\nContent-Length: \(xml.utf8.count)\r\n\r\n\(xml)"
                    )
                }
            } _: { client in
                await assertFails(.unexpectedResponse) { try await client.delete("item") }
                await assertFails(.unexpectedResponse) { try await client.move("item", to: "new") }
            }
        }
    }

    /// A reverse proxy can serve a directory under another path without rewriting the hrefs.
    func testListingWithRewrittenPaths() async throws {
        func entry(_ href: String, _ type: String) -> String {
            "<response><href>\(href)</href><propstat><prop><resourcetype>\(type)</resourcetype></prop>"
                + "<status>HTTP/1.1 200 OK</status></propstat></response>"
        }
        let xml =
            "<multistatus xmlns='DAV:'>" + entry("http://in/x/d/", "<collection/>") + entry("http://in/x/d/a%20b", "")
            + entry("http://in/x/d/s/", "<collection/>") + "</multistatus>"
        try await self.withServer { connection, _ in
            _ = try await connection.readHead()
            try await connection.send(
                "HTTP/1.1 207 Multi-Status\r\nContent-Length: \(xml.utf8.count)\r\n\r\n\(xml)"
            )
        } _: { client in
            let items = try await client.list("d")
            XCTAssertEqual(items.map(\.path), ["d/a b", "d/s/"])
        }
    }
}

final class AuthenticationTests: XCTestCase {
    func testChallengeParsing() {
        let challenges = AuthenticationChallenge.parse(
            "Negotiate, Digest realm=\"a, \\\"b\\\"\", nonce = abc==, qop=\"auth,auth-int\",Basic realm=\"x\""
        )
        XCTAssertEqual(challenges.map(\.scheme), ["negotiate", "digest", "basic"])
        XCTAssertEqual(challenges[1].parameters["realm"], "a, \"b\"")
        XCTAssertEqual(challenges[1].parameters["qop"], "auth,auth-int")
        XCTAssertEqual(challenges[2].parameters, ["realm": "x"])
        for text in ["", ",", "=", "Digest =", "Digest realm=\"", "Digest realm=\"\\"] {
            _ = AuthenticationChallenge.parse(text)
        }
    }

    /// The examples of RFC 7616 section 3.9.1.
    func testDigestVectors() throws {
        for (algorithm, response) in [
            ("MD5", "8ca523f5e9506fed4657c9700eebdbec"),
            ("SHA-256", "753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1"),
        ] {
            let challenge = AuthenticationChallenge.parse(
                "Digest realm=\"http-auth@example.org\", qop=\"auth, auth-int\", algorithm=\(algorithm), "
                    + "nonce=\"7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v\", opaque=\"FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS\""
            )[0]
            var digest = try XCTUnwrap(DigestAuthentication(challenge, username: "Mufasa", password: "Circle of Life"))
            digest.makeClientNonce = { "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ" }
            let header = digest.authorization(method: "GET", uri: "/dir/index.html")
            XCTAssertTrue(header.contains("response=\"\(response)\""), header)
            XCTAssertTrue(digest.authorization(method: "GET", uri: "/").contains("nc=00000002"))
        }
    }

    func testBase64() {
        for text in ["", "a", "ab", "abc", "abcd", "päss:wörd~~~???"] {
            XCTAssertEqual(base64(Array(text.utf8)), Data(text.utf8).base64EncodedString())
        }
    }

    func testURLs() throws {
        let url = try WebDAVServerURL("https://h.example:8443/a%20b/%E4%BD%A0/?q")
        XCTAssertEqual(url, WebDAVServerURL(isSecure: true, host: "h.example", port: 8443, path: "/a b/你/"))
        XCTAssertEqual(url.description, "https://h.example:8443/a%20b/%E4%BD%A0/")
        XCTAssertEqual(try url.target(for: "c d"), "/a%20b/%E4%BD%A0/c%20d")
        XCTAssertEqual(try url.target(for: ""), "/a%20b/%E4%BD%A0/")
        XCTAssertEqual(try WebDAVServerURL("http://[::1]:80").authority, "[::1]")
        XCTAssertEqual(try WebDAVServerURL("HTTP://h").path, "/")
        XCTAssertEqual(url.redirectTarget("https://H.EXAMPLE:8443/a%20b/你/dir/"), "/a%20b/%E4%BD%A0/dir/")
        XCTAssertEqual(url.redirectTarget("/a%20b/你/?q=1#frag"), "/a%20b/%E4%BD%A0/?q=1")
        XCTAssertNil(url.redirectTarget("http://h.example:8443/a%20b/你/file"))
        XCTAssertNil(url.redirectTarget("https://h.example:8443/a%20b/你/%2e%2e/file"))
        XCTAssertNil(url.redirectTarget("https://h.example:8443/other"))
        XCTAssertThrowsError(try WebDAVClient(.init(url: .init(isSecure: false, host: "h", path: "/x/../"))))
        XCTAssertThrowsError(try url.target(for: "x\\..\\file"))
        for text in [
            "", "h", "ftp://h", "http://", "http://u:secret@h/", "http://h:99999/", "http://h:x/", "http://[::1",
            "http://h:0/", "http://h:/", "http://h/a/../x", "https://h/a/%2E%2e", "https://h/a%2Fb",
            "http://h:bad/?secret", "http://h/a%5Cb", "http://h/a%00b",
        ] {
            XCTAssertThrowsError(try WebDAVServerURL(text), text) { XCTAssertFalse("\($0)".contains("secret")) }
        }
    }
}
