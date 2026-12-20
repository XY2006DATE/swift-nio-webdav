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
import NIOPosix
import NIOSSL
import NIOWebDAV
import XCTest

@testable import NIOWebDAVAsync

/// End-to-end tests of ``WebDAVClient``'s operations. Subclasses run the same tests against other servers.
class ClientTests: XCTestCase {
    var root: URL!
    /// The client's base directory, relative to the server's root.
    var base: URL!
    var configuration: WebDAVClient.Configuration!
    private var server: Channel?

    override func setUp() async throws {
        self.root = try makeTemporaryDirectory()
        self.base = self.root.appendingPathComponent("dav base")
        try FileManager.default.createDirectory(at: self.base, withIntermediateDirectories: true)
        try await self.startServer()
    }

    override func tearDown() async throws {
        try await self.server?.close().get()
        try FileManager.default.removeItem(at: self.root)
    }

    func startServer() async throws {
        let server = try await startExampleServer(root: self.root, username: "ali:ce", password: "pässword")
        self.server = server
        self.configuration = .init(
            url: try WebDAVServerURL("http://127.0.0.1:\(server.localAddress!.port!)/dav%20base"),
            credentials: .password(username: "ali:ce", password: "pässword")
        )
    }

    private func withClient(_ body: (WebDAVClient) async throws -> Void) async throws {
        try await WebDAVClient.withClient(self.configuration) { try await body($0) }
    }

    private func contents(_ path: String) throws -> ByteBuffer {
        ByteBuffer(bytes: try Data(contentsOf: self.base.appendingPathComponent(path)))
    }

    func testCapabilities() async throws {
        try await self.withClient { client in
            let capabilities = try await client.capabilities()
            XCTAssertTrue(capabilities.isWebDAV)
            XCTAssertTrue(capabilities.supportsLocking)
        }
    }

    func testFilesAndDirectories() async throws {
        try await self.withClient { client in
            let empty = try await client.list()
            XCTAssertEqual(empty, [])

            let name = "中文 a+b%20&#?;=é.txt"
            try await client.makeDirectory("目录 1")
            try await client.upload(ByteBuffer(string: "hello"), to: "目录 1/\(name)")
            try await client.makeDirectory("目录 1/sub")
            XCTAssertEqual(try self.contents("目录 1/\(name)"), ByteBuffer(string: "hello"))

            for path in ["目录 1", "目录 1/", "/目录 1/"] {
                let items = try await client.list(path).sorted { $0.name < $1.name }
                XCTAssertEqual(items.map(\.name), ["sub", name])
                XCTAssertEqual(items.map(\.path), ["目录 1/sub/", "目录 1/\(name)"])
                XCTAssertEqual(items.map(\.isDirectory), [true, false])
                XCTAssertEqual(items[1].size, 5)
                XCTAssertNotNil(items[1].etag)
                let age = Date().timeIntervalSince1970 - Double(items[1].lastModified!.secondsSinceEpoch)
                XCTAssertLessThan(abs(age), 60)
            }

            let item = try await client.info("目录 1/\(name)")
            XCTAssertEqual(item.size, 5)
            let directory = try await client.info("目录 1")
            XCTAssertEqual(directory.path, "目录 1/")
            let base = try await client.info()
            XCTAssertTrue(base.isDirectory)

            try await client.move("目录 1/\(name)", to: "moved.txt")
            try await client.copy("目录 1/", to: "copy")
            let copied = try await client.list("copy").map(\.name)
            XCTAssertEqual(copied, ["sub"])
            try await client.delete("目录 1/")
            let exists = (try await client.exists("目录 1"), try await client.exists("moved.txt"))
            XCTAssertTrue(exists == (false, true))
        }
    }

    func testErrors() async throws {
        try await self.withClient { client in
            try await client.upload(ByteBuffer(string: "a"), to: "a")
            try await client.upload(ByteBuffer(string: "b"), to: "b")
            await assertFails(.unsuccessfulStatus, status: .notFound) { try await client.list("missing") }
            await assertFails(.unsuccessfulStatus, status: .notFound) { try await client.download("missing") }
            await assertFails(.unsuccessfulStatus, status: .notFound) { try await client.delete("missing") }
            await assertFails(.unsuccessfulStatus, status: .preconditionFailed) { try await client.move("a", to: "b") }
            await assertFails(.unsuccessfulStatus, status: .preconditionFailed) {
                try await client.upload(ByteBuffer(), to: "a", overwrite: false)
            }
            await assertFails(.unsuccessfulStatus, status: .conflict) { try await client.makeDirectory("x/y") }
            for path in ["../a", "x/../../a", "./a", "a\0"] {
                await assertFails(.invalidPath) { try await client.info(path) }
            }
            await assertFails(.invalidPath) { try await client.delete("/") }
            await assertFails(.invalidPath) { try await client.upload(ByteBuffer(), to: "dir/") }
            try await client.move("a", to: "b", overwrite: true)
            XCTAssertEqual(try self.contents("b"), ByteBuffer(string: "a"))
        }
    }

    func testStreamingTransfers() async throws {
        let data = pattern(3 * 1024 * 1024 + 17)
        try await self.withClient { client in
            for length in [UInt64(data.readableBytes), nil] {
                try await client.upload(to: "big.bin", length: length) { writer in
                    var rest = data
                    try await writer.write(ByteBuffer())  // Must not end a chunked body.
                    while let chunk = rest.readSlice(length: min(100_000, rest.readableBytes)), chunk.readableBytes > 0
                    {
                        try await writer.write(chunk)
                    }
                }
                XCTAssertEqual(try self.contents("big.bin"), data)
                try await client.delete("big.bin")
            }
            try await client.upload(data, to: "big.bin")

            for offset in [0, 1_000_000] {
                var received = ByteBuffer()
                try await client.download("big.bin", offset: UInt64(offset)) { received.writeImmutableBuffer($0) }
                XCTAssertEqual(received, data.getSlice(at: offset, length: data.readableBytes - offset))
            }
            await assertFails(.unsuccessfulStatus, status: .rangeNotSatisfiable) {
                try await client.download("big.bin", offset: 1 << 40) { _ in }
            }
            await assertFails(.unsuccessfulStatus, status: .preconditionFailed) {
                try await client.download("big.bin", ifMatch: "\"other\"") { _ in }
            }
            try await client.upload(ByteBuffer(), to: "empty")
            let empty = try await client.download("empty")
            XCTAssertEqual(empty.readableBytes, 0)
        }
    }

    func testUploadLengthMismatch() async throws {
        try await self.withClient { client in
            for length in [UInt64(3), 5] {
                await assertFails(.bodyLengthMismatch) {
                    try await client.upload(to: "f", length: length) { try await $0.write(ByteBuffer(string: "1234")) }
                }
            }
            // The client must still work after it had to drop the connection.
            _ = try await client.list()
        }
    }

    func testConditionalUpload() async throws {
        try await self.withClient { client in
            try await client.upload(ByteBuffer(string: "1"), to: "f")
            var etag = try await client.info("f").etag!
            // Apache's entity tags are weak, and so never match, until a file is some seconds old.
            for _ in 0..<50 where etag.hasPrefix("W/") {
                try await Task.sleep(nanoseconds: 100_000_000)
                etag = try await client.info("f").etag!
            }
            await assertFails(.unsuccessfulStatus, status: .preconditionFailed) {
                try await client.upload(ByteBuffer(string: "22"), to: "f", ifMatch: "\"other\"")
            }
            XCTAssertEqual(try self.contents("f"), ByteBuffer(string: "1"))
            try await client.upload(ByteBuffer(string: "22"), to: "f", ifMatch: etag)
            XCTAssertEqual(try self.contents("f"), ByteBuffer(string: "22"))
        }
    }

    func testProperties() async throws {
        try await self.withClient { client in
            let a = WebDAVName(namespace: "urn:x", localName: "a")
            let b = WebDAVName(namespace: "urn:y", localName: "b")
            try await client.upload(ByteBuffer(string: "1"), to: "f")
            try await client.updateProperties(
                .init([.set(.init(a, text: "1 < 2 & 你好")), .set(.init(b, text: "b"))]),
                of: "f"
            )
            try await client.updateProperties(.init([.remove(b)]), of: "f")
            let properties = try await client.properties([a, b, .dav("getcontentlength")], of: "f")
            XCTAssertEqual(properties[a]?.text, "1 < 2 & 你好")
            XCTAssertNil(properties[b])
            XCTAssertEqual(properties[.dav("getcontentlength")]?.text, "1")
            // A protected property cannot be set, and the whole update fails.
            await assertFails(.multistatusFailure) {
                try await client.updateProperties(
                    .init([.set(.init(.dav("getetag"), text: "x")), .remove(a)]),
                    of: "f"
                )
            }
            let after = try await client.properties([a], of: "f")
            XCTAssertNotNil(after[a])
        }
    }

    func testLocks() async throws {
        try await self.withClient { client in
            try await client.makeDirectory("d")
            try await client.upload(ByteBuffer(string: "1"), to: "d/f")
            let lock = try await client.lock("d/f", timeout: .seconds(300), owner: "me")
            XCTAssertEqual(lock.scope, .exclusive)
            XCTAssertNotNil(lock.timeout)
            await assertFails(.unsuccessfulStatus, status: .locked) {
                try await client.upload(ByteBuffer(string: "2"), to: "d/f")
            }
            await assertFails(.unsuccessfulStatus, status: .locked) { try await client.lock("d/f") }
            try await client.upload(ByteBuffer(string: "2"), to: "d/f", locks: [lock])
            try await client.upload(to: "d/f", length: 1, locks: [lock]) { try await $0.write(ByteBuffer(string: "3")) }
            let refreshed = try await client.refresh(lock, timeout: .seconds(600))
            XCTAssertEqual(refreshed.token, lock.token)
            try await client.unlock(refreshed)
            try await client.delete("d/f")

            // A lock on a directory protects its members.
            let directoryLock = try await client.lock("d/")
            await assertFails(.unsuccessfulStatus, status: .locked) {
                try await client.upload(ByteBuffer(string: "1"), to: "d/new")
            }
            try await client.upload(ByteBuffer(string: "1"), to: "d/new", locks: [directoryLock])
            try await client.move("d/new", to: "d/newer", locks: [directoryLock])
            try await client.unlock(directoryLock)
            try await client.delete("d/")
        }
    }

    func testConcurrentOperations() async throws {
        self.configuration.maximumConnections = 3
        try await self.withClient { client in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<40 {
                    group.addTask {
                        let data = pattern(index * 1000)
                        try await client.upload(data, to: "f\(index)")
                        let received = try await client.download("f\(index)")
                        XCTAssertEqual(received, data)
                    }
                }
                try await group.waitForAll()
            }
            let count = try await client.list().count
            XCTAssertEqual(count, 40)
        }
    }

    func testWrongPassword() async throws {
        self.configuration.credentials = .password(username: "ali:ce", password: "wrong")
        try await self.withClient { client in
            await assertFails(.unsuccessfulStatus, status: .unauthorized) { try await client.list() }
            let started = NIOLockedValueBox(false)
            await assertFails(.unsuccessfulStatus, status: .unauthorized) {
                try await client.upload(to: "f", length: 1) { _ in started.withLockedValue { $0 = true } }
            }
            XCTAssertFalse(started.withLockedValue { $0 })
        }
    }
}

/// The same operations over HTTPS.
final class TLSClientTests: ClientTests {
    private var tlsServer: Channel!

    override func startServer() async throws {
        self.tlsServer = try await startExampleServer(root: self.root, tls: TestCertificates.serverContext())
        self.configuration = .init(url: .init(isSecure: true, host: "localhost", port: self.port, path: "dav base"))
        self.configuration.tlsConfiguration = try TestCertificates.clientConfiguration()
        // Resolve nothing: the server listens on IPv4 only.
        self.configuration.url.host = "127.0.0.1"
        self.configuration.serverHostname = "localhost"
    }

    private var port: Int { self.tlsServer.localAddress!.port! }

    override func tearDown() async throws {
        try await self.tlsServer.close().get()
        try await super.tearDown()
    }

    /// The example server only checks passwords in the superclass's setup.
    override func testWrongPassword() async throws {}

    func testUntrustedCertificatesAreRefused() async throws {
        var untrusted = self.configuration!
        untrusted.tlsConfiguration = .makeClientConfiguration()
        var wrongName = self.configuration!
        wrongName.serverHostname = nil  // 127.0.0.1 is not in the certificate.
        for configuration in [untrusted, wrongName] {
            do {
                _ = try await WebDAVClient.withClient(configuration) { try await $0.list() }
                XCTFail("the certificate was accepted")
            } catch {
                XCTAssertFalse(error is NIOWebDAVError, "\(error)")
            }
        }
    }
}
