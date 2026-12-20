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

import NIOWebDAV

/// A file or directory on a WebDAV server.
public struct WebDAVItem: Hashable, Sendable {
    /// The path relative to the client's base URL, decoded, without a leading slash. Directories end in a
    /// slash, which some servers (nginx) require. Pass it to ``WebDAVClient``'s methods as it is.
    public var path: String
    /// The last component of the path.
    public var name: String
    public var isDirectory: Bool
    /// The size in bytes. Usually `nil` for directories.
    public var size: UInt64?
    public var contentType: String?
    /// The entity tag including its quotes. It changes when the contents do.
    public var etag: String?
    public var lastModified: WebDAVTimestamp?
    public var creationDate: WebDAVTimestamp?
    /// The name to show to users, if the server has one. It need not match ``name``.
    public var displayName: String?
    /// The URL or path exactly as the server sent it.
    public var href: String

    init(_ response: WebDAVMultistatus.Response, path: String) {
        self.isDirectory = response.isCollection
        let segments = path.split(separator: "/")
        self.name = segments.last.map(String.init) ?? ""
        self.path = segments.joined(separator: "/") + (self.isDirectory && !segments.isEmpty ? "/" : "")
        self.size = response.contentLength
        self.contentType = response.contentType
        self.etag = response.etag
        self.lastModified = response.lastModified
        self.creationDate = response.creationDate
        self.displayName = response.displayName
        self.href = response.href
    }

    static let propertyNames: [WebDAVName] = [
        "resourcetype", "getcontentlength", "getcontenttype", "getetag", "getlastmodified", "creationdate",
        "displayname",
    ].map(WebDAVName.dav)
}

/// What a server supports, from its answer to `OPTIONS`.
public struct WebDAVCapabilities: Hashable, Sendable {
    /// The compliance classes of the `DAV` header, e.g. `"1"`, `"2"`. Empty if this is not a WebDAV server.
    public var complianceClasses: [String]
    /// The methods of the `Allow` header.
    public var allowedMethods: [String]

    public var isWebDAV: Bool { !self.complianceClasses.isEmpty }
    public var supportsLocking: Bool { self.complianceClasses.contains("2") }
}

/// The storage quota of a directory (RFC 4331), in bytes.
public struct WebDAVQuota: Hashable, Sendable {
    /// `nil` if it is unknown or unlimited.
    public var available: UInt64?
    public var used: UInt64?
}
