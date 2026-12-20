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
import NIOWebDAV

/// The address of a WebDAV server and the directory on it that a client works in.
public struct WebDAVServerURL: Hashable, Sendable, CustomStringConvertible {
    public var isSecure: Bool
    /// The host name or IP address. IPv6 addresses have no brackets.
    public var host: String
    public var port: Int
    /// The absolute path of the base directory, decoded.
    public var path: String

    public init(isSecure: Bool, host: String, port: Int? = nil, path: String = "/") {
        self.isSecure = isSecure
        self.host = host
        self.port = port ?? (isSecure ? 443 : 80)
        self.path = path
    }

    /// Parse a URL such as `https://cloud.example.com/remote.php/dav/files/alice`.
    ///
    /// Throws if it contains a user name or password: these belong in ``WebDAVClient/Configuration/credentials``.
    public init(_ text: String) throws {
        guard let colon = text.firstIndex(of: ":"), text[colon...].hasPrefix("://") else {
            throw NIOWebDAVError.invalidPath("not an http or https URL")
        }
        switch text[..<colon].lowercased() {
        case "http", "dav", "webdav": self.isSecure = false
        case "https", "davs", "webdavs": self.isSecure = true
        default: throw NIOWebDAVError.invalidPath("not an http or https URL")
        }
        let rest = text[text.index(colon, offsetBy: 3)...]
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        // The text is left out because it can contain a password.
        guard !authority.contains("@") else { throw NIOWebDAVError.invalidPath("credentials in the URL") }

        var port = Substring()
        if authority.hasPrefix("["), let end = authority.firstIndex(of: "]") {
            self.host = String(authority[authority.index(after: authority.startIndex)..<end])
            port = authority[authority.index(after: end)...]
        } else {
            self.host = String(authority.prefix { $0 != ":" })
            port = authority.dropFirst(self.host.count)
        }
        self.port = self.isSecure ? 443 : 80
        if port.count > 1 {
            guard port.hasPrefix(":"), let number = UInt16(port.dropFirst()) else {
                throw NIOWebDAVError.invalidPath("invalid port in \(text)")
            }
            self.port = Int(number)
        }
        guard !self.host.isEmpty, !self.host.contains(where: { $0.isWhitespace }) else {
            throw NIOWebDAVError.invalidPath("invalid host in \(text)")
        }
        self.path = WebDAVPath.decode(rest.dropFirst(authority.count).prefix { $0 != "?" && $0 != "#" })
        if self.path.isEmpty { self.path = "/" }
    }

    /// The value of the `Host` header.
    var authority: String {
        let host = self.host.contains(":") ? "[\(self.host)]" : self.host
        return self.port == (self.isSecure ? 443 : 80) ? host : "\(host):\(self.port)"
    }

    /// The URL's scheme and authority, without a trailing slash.
    var origin: String { "\(self.isSecure ? "https" : "http")://\(self.authority)" }

    var isIPAddress: Bool { (try? SocketAddress(ipAddress: self.host, port: 0)) != nil }

    public var description: String {
        self.origin + (self.path.hasPrefix("/") ? "" : "/") + WebDAVPath.encode(self.path)
    }

    private var segments: [Substring] { self.path.split(separator: "/") }

    /// The request target for a path relative to the base directory.
    ///
    /// - parameter isDirectory: Add a trailing slash. Otherwise there is one only if `path` has one.
    func target(for path: String, isDirectory: Bool = false) throws -> String {
        let segments = path.split(separator: "/")
        // Servers resolve these, so they could lead out of the base directory.
        guard !segments.contains(where: { $0 == "." || $0 == ".." }), !path.utf8.contains(0) else {
            throw NIOWebDAVError.invalidPath(path)
        }
        let all = self.segments + segments
        guard !all.isEmpty else { return "/" }
        let hasSlash = isDirectory || path.hasSuffix("/") || segments.isEmpty
        return "/" + WebDAVPath.encode(all.joined(separator: "/")) + (hasSlash ? "/" : "")
    }

    /// The path of an href relative to the base directory, or `nil` if it is outside.
    func relativePath(ofHref href: String) -> String? {
        let segments = Self.segments(ofReference: href)
        let base = self.segments.map(String.init)
        guard segments.starts(with: base) else { return nil }
        return segments.dropFirst(base.count).joined(separator: "/")
    }

    /// The decoded components of the path of a URL or absolute path.
    static func segments(ofReference reference: String) -> [String] {
        WebDAVPath.path(ofReference: reference).split(separator: "/").map { WebDAVPath.decode($0) }
    }
}
