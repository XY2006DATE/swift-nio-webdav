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

#if os(macOS)
import Foundation
import NIOCore
import NIOWebDAV
import NIOWebDAVAsync
import XCTest

/// Runs ``ClientTests`` against Apache's mod_dav, which comes with macOS.
class ApacheBasicTests: ClientTests {
    private var process: Process?
    private var serverDirectory: URL!

    var authenticationConfiguration: String {
        "AuthType Basic\nAuthBasicProvider file\nAuthUserFile \"\(self.serverDirectory.path)/users\""
    }

    /// The password file for user `alice` with password `secret`.
    var users: String { "alice:{SHA}5en6G6MezRroT3XKqkdPOmY/BfQ=\n" }

    override func startServer() async throws {
        let httpd = URL(fileURLWithPath: "/usr/sbin/httpd")
        let modules = "/usr/libexec/apache2"
        guard FileManager.default.isExecutableFile(atPath: httpd.path),
            FileManager.default.fileExists(atPath: "\(modules)/mod_dav_fs.so")
        else { throw XCTSkip("Apache is not installed") }

        self.serverDirectory = try makeTemporaryDirectory()
        let directory = self.serverDirectory.path
        // Let the system choose a port, then give it to Apache. Another process could take it in between.
        let port = try await {
            let server = try await startExampleServer(root: self.root)
            defer { server.close(promise: nil) }
            return server.localAddress!.port!
        }()
        try self.users.write(toFile: "\(directory)/users", atomically: true, encoding: .utf8)
        let modulesToLoad = [
            "mpm_prefork", "unixd", "authn_core", "authn_file", "authz_core", "authz_user", "auth_basic", "auth_digest",
            "dav", "dav_fs", "dav_lock",
        ]
        try """
        \(modulesToLoad.map { "LoadModule \($0)_module \(modules)/mod_\($0).so" }.joined(separator: "\n"))
        ServerName localhost
        ServerRoot "\(directory)"
        Listen 127.0.0.1:\(port)
        PidFile "\(directory)/pid"
        ErrorLog "\(directory)/error.log"
        Mutex "file:\(directory)"
        DavLockDB "\(directory)/locks"
        DocumentRoot "\(self.root.path)"
        <Directory "\(self.root.path)">
          Dav On
          AuthName "test, \\"realm\\""
          \(self.authenticationConfiguration)
          Require valid-user
        </Directory>
        """.write(toFile: "\(directory)/httpd.conf", atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = httpd
        process.arguments = ["-D", "FOREGROUND", "-f", "\(directory)/httpd.conf"]
        try process.run()
        self.process = process

        self.configuration = .init(
            url: try WebDAVServerURL("http://127.0.0.1:\(port)/dav%20base"),
            credentials: .password(username: "alice", password: "secret")
        )
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: "\(directory)/pid"),
                (try? await WebDAVClient.withClient(self.configuration, { try await $0.info() })) != nil
            {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let log = try? String(contentsOfFile: "\(directory)/error.log", encoding: .utf8)
        XCTFail("Apache did not start: \(log ?? "no log")")
    }

    override func tearDown() async throws {
        if let process, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        if let directory = self.serverDirectory { try FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }
}

final class ApacheDigestTests: ApacheBasicTests {
    override var authenticationConfiguration: String {
        super.authenticationConfiguration
            .replacingOccurrences(of: "Basic\nAuthBasicProvider", with: "Digest\nAuthDigestProvider")
    }

    /// The hash is MD5 of `alice:test, "realm":secret`.
    override var users: String { "alice:test, \"realm\":36b9d61e5a2bd27459cbdd4f1143b90e\n" }
}
#endif
