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
import NIOSSL
import NIOWebDAV
import NIOWebDAVAsync

func printError(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    printError("Usage: \(arguments[0]) <url> info|ls|get|put|rm|mv|cp|mkdir [arguments...]")
    exit(1)
}
let operands = Array(arguments.dropFirst(3))
let environment = ProcessInfo.processInfo.environment

do {
    var configuration = WebDAVClient.Configuration(url: try WebDAVServerURL(arguments[1]))
    if let username = environment["WEBDAV_USER"] {
        configuration.credentials = .password(username: username, password: environment["WEBDAV_PASSWORD"] ?? "")
    }
    if let caFile = environment["WEBDAV_CA_FILE"] {
        configuration.tlsConfiguration.trustRoots = .file(caFile)
    }
    configuration.serverHostname = environment["WEBDAV_TLS_HOSTNAME"]

    try await WebDAVClient.withClient(configuration) { client in
        switch (arguments[2], operands.count) {
        case ("info", 0):
            let capabilities = try await client.capabilities()
            print("DAV: \(capabilities.complianceClasses.joined(separator: ", "))")
            print("Allow: \(capabilities.allowedMethods.joined(separator: ", "))")
        case ("ls", 0...1):
            for item in try await client.list(operands.first ?? "") {
                let size = item.size.map { String($0) } ?? "-"
                let padded = size.padding(toLength: 12, withPad: " ", startingAt: 0)
                print(
                    "\(item.isDirectory ? "d" : "-") \(padded) \(item.lastModified?.internetDate ?? "-") \(item.name)"
                )
            }
        case ("get", 1):
            // Stream to stdout rather than buffering the whole file.
            try await client.download(operands[0]) { chunk in
                FileHandle.standardOutput.write(Data(chunk.readableBytesView))
            }
        case ("put", 2):
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: operands[0]))
            let length = try file.seekToEnd()
            try file.seek(toOffset: 0)
            try await client.upload(to: operands[1], length: length) { writer in
                while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    try await writer.write(ByteBuffer(bytes: chunk))
                }
            }
            print("uploaded \(length) bytes to \(operands[1])")
        case ("rm", 1):
            try await client.delete(operands[0])
        case ("mv", 2):
            try await client.move(operands[0], to: operands[1])
        case ("cp", 2):
            try await client.copy(operands[0], to: operands[1])
        case ("mkdir", 1):
            try await client.makeDirectory(operands[0])
        default:
            printError("unknown command or wrong number of arguments")
            exit(1)
        }
    }
} catch {
    printError("error: \(error)")
    exit(1)
}
