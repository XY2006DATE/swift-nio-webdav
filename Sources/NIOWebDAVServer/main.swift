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

var positional: [String] = []
var certificatePath: String?
var keyPath: String?
var argumentIterator = CommandLine.arguments.dropFirst().makeIterator()
while let argument = argumentIterator.next() {
    switch argument {
    case "--cert": certificatePath = argumentIterator.next()
    case "--key": keyPath = argumentIterator.next()
    default: positional.append(argument)
    }
}

guard !positional.isEmpty, (certificatePath == nil) == (keyPath == nil) else {
    print("Usage: NIOWebDAVServer <root directory> [port] [host] [--cert cert.pem --key key.pem]")
    print("Set WEBDAV_USER and WEBDAV_PASSWORD to require a login.")
    exit(1)
}
let root = URL(fileURLWithPath: positional[0], isDirectory: true).standardizedFileURL
let port = positional.count >= 2 ? Int(positional[1]) ?? 8080 : 8080
let host = positional.count >= 3 ? positional[2] : "127.0.0.1"

let tlsContext: NIOSSLContext? = try certificatePath.map { certificatePath in
    try NIOSSLContext(
        configuration: .makeServerConfiguration(
            certificateChain: try NIOSSLCertificate.fromPEMFile(certificatePath).map { .certificate($0) },
            privateKey: .privateKey(try NIOSSLPrivateKey(file: keyPath!, format: .pem))
        )
    )
}

let environment = ProcessInfo.processInfo.environment
let store = FileStore(root: root, username: environment["WEBDAV_USER"], password: environment["WEBDAV_PASSWORD"])
let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
    .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
    .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
            if let tlsContext {
                try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tlsContext))
            }
            try channel.pipeline.syncOperations.configureHTTPServerPipeline()
            try channel.pipeline.syncOperations.addHandlers([
                NIOWebDAVServerCodec(maximumBodySize: 256 * 1024 * 1024), FileStoreHandler(store: store),
            ])
        }
    }
    .bind(host: host, port: port)
    .get()

print(
    "NIOWebDAVServer serving \(root.path) on \(tlsContext == nil ? "http" : "https")://\(host):\(server.localAddress!.port!)/"
)
try await server.closeFuture.get()
