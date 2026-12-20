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
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebDAV
import NIOWebDAVAsync
import XCTest

@testable import NIOWebDAVServer

/// A test-only certificate authority and a server certificate it issued for `localhost` only (no IP
/// address, so that connecting to 127.0.0.1 can test hostname checks). Never use them for anything else.
enum TestCertificates {
    static let caPEM = """
        -----BEGIN CERTIFICATE-----
        MIIBjzCCATWgAwIBAgIUGwjTWh9GL9wyEkLz2qXgMQV9QoswCgYIKoZIzj0EAwIw
        HDEaMBgGA1UEAwwRTklPV2ViREFWIFRlc3QgQ0EwIBcNMjYxMjIwMDYwMTAzWhgP
        MjEyNjExMjYwNjAxMDNaMBwxGjAYBgNVBAMMEU5JT1dlYkRBViBUZXN0IENBMFkw
        EwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEKOHdtijrjoqYzfXh4STFyuHSLZc9ETad
        DT44nZENA/nLPRK0KzzAT+m0OnT0JgQNzNOMgPFM6prvqbGmq/JFBKNTMFEwHQYD
        VR0OBBYEFOIIVB8Ow3s9LRFbTq0oOZ6wpHflMB8GA1UdIwQYMBaAFOIIVB8Ow3s9
        LRFbTq0oOZ6wpHflMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDSAAwRQIh
        ALpg5RSjhTaL5MztOD7ZZXwnOB7VZgTWpCxHXLiWrioTAiB+EZmLxp2lfiSXxluV
        zuBBqXnXILGTZKlOk7RVC1NW1w==
        -----END CERTIFICATE-----
        """

    static let serverCertificatePEM = """
        -----BEGIN CERTIFICATE-----
        MIIBrDCCAVKgAwIBAgIUFOtFtZAPxnctK0YsH0t2do0alxkwCgYIKoZIzj0EAwIw
        HDEaMBgGA1UEAwwRTklPV2ViREFWIFRlc3QgQ0EwIBcNMjYxMjIwMDYwMTAzWhgP
        MjEyNjExMjYwNjAxMDNaMBQxEjAQBgNVBAMMCWxvY2FsaG9zdDBZMBMGByqGSM49
        AgEGCCqGSM49AwEHA0IABPOp0Ak3x5ciKvKvh4+7MRpCNzMh1UzgxpOGv1eukfHp
        /1tS1yj/6Qq9hvrUoJJQzwDtSHmGxmjZiQwI3LPQPlqjeDB2MBQGA1UdEQQNMAuC
        CWxvY2FsaG9zdDAJBgNVHRMEAjAAMBMGA1UdJQQMMAoGCCsGAQUFBwMBMB0GA1Ud
        DgQWBBRUrCEauHhkRiti3zzNmL7BCsudvjAfBgNVHSMEGDAWgBTiCFQfDsN7PS0R
        W06tKDmesKR35TAKBggqhkjOPQQDAgNIADBFAiB8EV818/aFf4K2s4kNCCkrTSHe
        Uol8w/XcBLhq/zXUkQIhAJLyRUF6Fbi1Fiih7WYR09TP2fHHD/f7s3ohRlHyND/t
        -----END CERTIFICATE-----
        """

    static let serverKeyPEM = """
        -----BEGIN PRIVATE KEY-----
        MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg7x62cpkPRLxPle6o
        bLTcX5IUqRj7qSzfN2pNZzY+I+uhRANCAATzqdAJN8eXIiryr4ePuzEaQjczIdVM
        4MaThr9XrpHx6f9bUtco/+kKvYb61KCSUM8A7Uh5hsZo2YkMCNyz0D5a
        -----END PRIVATE KEY-----
        """

    static func serverContext() throws -> NIOSSLContext {
        try NIOSSLContext(
            configuration: .makeServerConfiguration(
                certificateChain: [
                    .certificate(try NIOSSLCertificate(bytes: Array(serverCertificatePEM.utf8), format: .pem))
                ],
                privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(serverKeyPEM.utf8), format: .pem))
            )
        )
    }

    /// A client configuration that trusts only the test CA.
    static func clientConfiguration() throws -> TLSConfiguration {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([try NIOSSLCertificate(bytes: Array(caPEM.utf8), format: .pem)])
        return configuration
    }
}

/// Start the example server on a free port.
func startExampleServer(
    root: URL,
    tls: NIOSSLContext? = nil,
    username: String? = nil,
    password: String? = nil
)
    async throws -> Channel
{
    let store = FileStore(root: root, username: username, password: password)
    return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                if let tls { try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls)) }
                try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                try channel.pipeline.syncOperations.addHandlers([
                    NIOWebDAVServerCodec(maximumBodySize: 32 * 1024 * 1024), FileStoreHandler(store: store),
                ])
            }
        }
        .bind(host: "127.0.0.1", port: 0).get()
}

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("NIOWebDAVTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

func assertFails<T>(
    _ type: NIOWebDAVError.ErrorType,
    status: HTTPResponseStatus? = nil,
    line: UInt = #line,
    _ body: () async throws -> T
) async {
    do {
        _ = try await body()
        XCTFail("expected \(type)", line: line)
    } catch let error as NIOWebDAVError {
        // Servers can also report an error of the parent or a member in a multistatus.
        if let status, error.type == .multistatusFailure {
            XCTAssertTrue(error.failures.contains { $0.status?.code == status.code }, "\(error)", line: line)
            return
        }
        XCTAssertEqual(error.type, type, "\(error)", line: line)
        if let status { XCTAssertEqual(error.status?.code, status.code, "\(error)", line: line) }
    } catch {
        XCTFail("unexpected error \(error)", line: line)
    }
}

func pattern(_ count: Int) -> ByteBuffer {
    ByteBuffer(bytes: (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
}

/// One connection to a ``ScriptedServer``.
final class ScriptedConnection {
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    private let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    private var buffer = ByteBuffer()

    init(_ inbound: NIOAsyncChannelInboundStream<ByteBuffer>, _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>) {
        self.iterator = inbound.makeAsyncIterator()
        self.outbound = outbound
    }

    /// Read a request head. Returns `nil` if the client closed the connection.
    func readHead() async throws -> String? {
        while true {
            let text = String(buffer: self.buffer)
            if let end = text.range(of: "\r\n\r\n") {
                let head = String(text[..<end.upperBound])
                self.buffer.moveReaderIndex(forwardBy: head.utf8.count)
                return head
            }
            guard try await self.readMore() else { return nil }
        }
    }

    func readBody(_ count: Int) async throws -> String? {
        while self.buffer.readableBytes < count { guard try await self.readMore() else { return nil } }
        return self.buffer.readString(length: count)
    }

    private func readMore() async throws -> Bool {
        guard var bytes = try await self.iterator.next() else { return false }
        self.buffer.writeBuffer(&bytes)
        return true
    }

    func drain() async throws {
        while try await self.iterator.next() != nil {}
    }

    func send(_ text: String) async throws {
        try await self.outbound.write(ByteBuffer(string: text))
    }
}

/// A TCP server that runs a script for each connection, to imitate servers that behave badly. The
/// connection closes when the script returns.
final class ScriptedServer: Sendable {
    let port: Int
    private let task: Task<Void, any Error>

    /// - parameter script: Gets the connection and its index.
    init(_ script: @escaping @Sendable (ScriptedConnection, Int) async throws -> Void) async throws {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                        wrappingChannelSynchronously: channel,
                        configuration: .init(isOutboundHalfClosureEnabled: true)
                    )
                }
            }
        self.port = server.channel.localAddress!.port!
        self.task = Task {
            try await withThrowingDiscardingTaskGroup { group in
                try await server.executeThenClose { clients in
                    var index = 0
                    for try await client in clients {
                        group.addTask { [index] in
                            try? await client.executeThenClose { inbound, outbound in
                                let connection = ScriptedConnection(inbound, outbound)
                                try await script(connection, index)
                                // A full close could discard what was just written. Half-close and wait
                                // for the client to close too.
                                outbound.finish()
                                try await connection.drain()
                            }
                        }
                        index += 1
                    }
                }
            }
        }
    }

    func stop() { self.task.cancel() }
}
