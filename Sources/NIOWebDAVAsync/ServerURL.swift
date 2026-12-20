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
            guard self.host.contains(":") else { throw NIOWebDAVError.invalidPath("invalid IPv6 address") }
            port = authority[authority.index(after: end)...]
        } else {
            self.host = String(authority.prefix { $0 != ":" })
            port = authority.dropFirst(self.host.count)
        }
        self.port = self.isSecure ? 443 : 80
        if !port.isEmpty {
            guard port.hasPrefix(":"), port.dropFirst().utf8.allSatisfy({ (48...57).contains($0) }),
                let number = UInt16(port.dropFirst()), number > 0
            else { throw NIOWebDAVError.invalidPath("invalid port") }
            self.port = Int(number)
        }
        let encoded = String(rest.dropFirst(authority.count).prefix { $0 != "?" && $0 != "#" })
        guard let base = Self.decodedSegments(encoded) else {
            throw NIOWebDAVError.invalidPath("invalid base path")
        }
        self.path = "/" + base.joined(separator: "/") + (!base.isEmpty && encoded.hasSuffix("/") ? "/" : "")
        try self.validate()
    }

    // A URL constructed from individual fields is mutable. Validate again at the client boundary.
    func validate() throws {
        guard (1...65535).contains(self.port), !self.host.isEmpty,
            !self.host.utf8.contains(where: { $0 <= 32 || $0 == 127 || "/\\?#@[]".utf8.contains($0) }),
            !self.host.contains(where: { $0.isWhitespace }),
            !self.host.contains(":") || self.isIPAddress
        else { throw NIOWebDAVError.invalidPath("invalid host or port") }
        guard self.segments.allSatisfy(Self.isSafeSegment) else {
            throw NIOWebDAVError.invalidPath("invalid base path")
        }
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

    private var segments: [String] { Self.split(self.path) }

    private static func split(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func isSafeSegment(_ name: String) -> Bool {
        name != "." && name != ".." && !name.utf8.contains { $0 < 32 || $0 == 127 || $0 == 47 || $0 == 92 }
    }

    // Split before decoding. Encoded slashes must not turn one href into a different path.
    static func decodedSegments(_ path: String) -> [String]? {
        let segments = Self.split(path).map { WebDAVPath.decode($0) }
        return segments.allSatisfy(Self.isSafeSegment) ? segments : nil
    }

    /// The request target for a path relative to the base directory.
    ///
    /// - parameter isDirectory: Add a trailing slash. Otherwise there is one only if `path` has one.
    func target(for path: String, isDirectory: Bool = false) throws -> String {
        let segments = Self.split(path)
        // Servers resolve these, so they could lead out of the base directory.
        guard segments.allSatisfy(Self.isSafeSegment) else {
            throw NIOWebDAVError.invalidPath(path)
        }
        let all = self.segments + segments
        guard !all.isEmpty else { return "/" }
        let hasSlash = isDirectory || path.hasSuffix("/") || segments.isEmpty
        return "/" + WebDAVPath.encode(all.joined(separator: "/")) + (hasSlash ? "/" : "")
    }

    /// Redirects may retain credentials only within this origin and its configured base path.
    func redirectTarget(_ location: String) -> String? {
        guard !location.hasPrefix("//") else { return nil }
        if !location.hasPrefix("/") {
            guard let other = try? WebDAVServerURL(location),
                self.isSecure == other.isSecure, self.port == other.port,
                self.host.lowercased() == other.host.lowercased()
            else { return nil }
        }
        let encoded = WebDAVPath.path(ofReference: location)
        guard encoded.hasPrefix("/"), !encoded.hasPrefix("//"),
            let path = Self.decodedSegments(encoded),
            path.starts(with: self.segments, by: { $0.utf8.elementsEqual($1.utf8) })
        else { return nil }
        let query = location.prefix { $0 != "#" }.drop { $0 != "?" }
        return "/" + WebDAVPath.encode(path.joined(separator: "/"))
            + (!path.isEmpty && encoded.hasSuffix("/") ? "/" : "")
            + query
    }
}
