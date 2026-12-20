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
import NIOHTTP1

/// A complete WebDAV request. Clients serialize it and servers parse it.
///
/// The static functions build each method's request; the typed properties read and write WebDAV's headers.
public struct WebDAVRequest: Hashable, Sendable {
    public var method: HTTPMethod
    /// The request target: an absolute, percent-encoded path. Use ``WebDAVPath/encode(_:)`` to make one.
    public var path: String
    public var headers: HTTPHeaders
    public var body: ByteBuffer?

    public init(method: HTTPMethod, path: String, headers: HTTPHeaders = [:], body: ByteBuffer? = nil) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: WebDAVRequest, rhs: WebDAVRequest) -> Bool {
        lhs.method == rhs.method && lhs.path == rhs.path && lhs.headers == rhs.headers && lhs.body == rhs.body
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(self.method.rawValue)
        hasher.combine(self.path)
        hasher.combine(self.body)
    }

    private mutating func setXMLBody(_ element: WebDAVXMLElement) throws {
        self.body = try element.serialized()
        self.headers.replaceOrAdd(name: "Content-Type", value: "application/xml; charset=\"utf-8\"")
    }
}

// MARK: - Requests

extension WebDAVRequest {
    public static func options(_ path: String) -> WebDAVRequest {
        WebDAVRequest(method: .OPTIONS, path: path)
    }

    public static func get(_ path: String) -> WebDAVRequest {
        WebDAVRequest(method: .GET, path: path)
    }

    public static func put(_ path: String, body: ByteBuffer) -> WebDAVRequest {
        WebDAVRequest(method: .PUT, path: path, body: body)
    }

    public static func delete(_ path: String) -> WebDAVRequest {
        WebDAVRequest(method: .DELETE, path: path)
    }

    public static func mkcol(_ path: String) -> WebDAVRequest {
        WebDAVRequest(method: .MKCOL, path: path)
    }

    /// - parameter destination: An absolute, percent-encoded URL.
    public static func copy(
        _ path: String,
        to destination: String,
        overwrite: Bool = true,
        depth: WebDAVDepth = .infinity
    ) -> WebDAVRequest {
        var request = WebDAVRequest(method: .COPY, path: path)
        request.destination = destination
        request.overwrite = overwrite
        request.depth = depth
        return request
    }

    /// - parameter destination: An absolute, percent-encoded URL.
    public static func move(_ path: String, to destination: String, overwrite: Bool = true) -> WebDAVRequest {
        var request = WebDAVRequest(method: .MOVE, path: path)
        request.destination = destination
        request.overwrite = overwrite
        return request
    }

    public static func propfind(_ path: String, depth: WebDAVDepth, _ body: WebDAVPropfind) throws -> WebDAVRequest {
        var request = WebDAVRequest(method: .PROPFIND, path: path)
        request.depth = depth
        try request.setXMLBody(body.element)
        return request
    }

    public static func proppatch(_ path: String, _ update: WebDAVPropertyUpdate) throws -> WebDAVRequest {
        var request = WebDAVRequest(method: .PROPPATCH, path: path)
        try request.setXMLBody(update.element)
        return request
    }

    public static func lock(
        _ path: String,
        _ info: WebDAVLockInfo,
        depth: WebDAVDepth = .infinity,
        timeout: WebDAVTimeout? = nil
    ) throws -> WebDAVRequest {
        var request = WebDAVRequest(method: .LOCK, path: path)
        request.depth = depth
        request.timeout = timeout
        try request.setXMLBody(info.element)
        return request
    }

    /// A `LOCK` request without a body, which refreshes an existing lock.
    public static func refreshLock(_ path: String, token: String, timeout: WebDAVTimeout? = nil) -> WebDAVRequest {
        var request = WebDAVRequest(method: .LOCK, path: path)
        request.timeout = timeout
        request.ifHeader = WebDAVIfHeader(lists: [.init(conditions: [.init(.token(token))])])
        return request
    }

    public static func unlock(_ path: String, token: String) -> WebDAVRequest {
        var request = WebDAVRequest(method: .UNLOCK, path: path)
        request.lockToken = token
        return request
    }
}

// MARK: - Headers

extension WebDAVRequest {
    private mutating func setHeader(_ name: String, _ value: String?) {
        self.headers.remove(name: name)
        if let value { self.headers.add(name: name, value: value) }
    }

    /// The `Depth` header. `nil` if it is missing or invalid.
    public var depth: WebDAVDepth? {
        get { self.headers.first(name: "Depth").flatMap { WebDAVDepth(rawValue: $0.lowercased()) } }
        set { self.setHeader("Depth", newValue?.rawValue) }
    }

    /// The `Destination` header, an absolute URL or path, percent-encoded.
    public var destination: String? {
        get { self.headers.first(name: "Destination") }
        set { self.setHeader("Destination", newValue) }
    }

    /// The `Overwrite` header. The default is `true`.
    public var overwrite: Bool {
        get { self.headers.first(name: "Overwrite")?.uppercased() != "F" }
        set { self.setHeader("Overwrite", newValue ? "T" : "F") }
    }

    /// The `Timeout` header.
    public var timeout: WebDAVTimeout? {
        get { self.headers.first(name: "Timeout").flatMap { WebDAVTimeout($0) } }
        set { self.setHeader("Timeout", newValue?.description) }
    }

    /// The `Lock-Token` header, without its angle brackets.
    public var lockToken: String? {
        get { self.headers.first(name: "Lock-Token").map(WebDAVResponse.unbracket) }
        set { self.setHeader("Lock-Token", newValue.map { "<\($0)>" }) }
    }

    /// The `If` header. `nil` if it is missing or invalid; use ``WebDAVIfHeader/init(parsing:)`` to tell the difference.
    public var ifHeader: WebDAVIfHeader? {
        get { self.headers.first(name: "If").flatMap { try? WebDAVIfHeader(parsing: $0) } }
        set { self.setHeader("If", newValue?.value) }
    }
}

// MARK: - Bodies

extension WebDAVRequest {
    private func xmlBody() throws -> WebDAVXMLElement? {
        guard let body = self.body, body.readableBytes > 0 else { return nil }
        return try WebDAVXMLElement(parsing: body)
    }

    /// The body of a `PROPFIND` request. An empty body asks for all properties.
    public func propfind() throws -> WebDAVPropfind {
        try self.xmlBody().map { try WebDAVPropfind($0) } ?? .all()
    }

    /// The body of a `PROPPATCH` request.
    public func propertyUpdate() throws -> WebDAVPropertyUpdate {
        guard let element = try self.xmlBody() else { throw NIOWebDAVError.invalidMessage("missing body") }
        return try WebDAVPropertyUpdate(element)
    }

    /// The body of a `LOCK` request, or `nil` if there is none, which means an existing lock is refreshed.
    public func lockInfo() throws -> WebDAVLockInfo? {
        try self.xmlBody().map { try WebDAVLockInfo($0) }
    }
}

/// A complete WebDAV response.
public struct WebDAVResponse: Sendable {
    public var status: HTTPResponseStatus
    public var headers: HTTPHeaders
    public var body: ByteBuffer

    public init(status: HTTPResponseStatus, headers: HTTPHeaders = [:], body: ByteBuffer = ByteBuffer()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// A response with an XML body.
    public init(status: HTTPResponseStatus, headers: HTTPHeaders = [:], xml: WebDAVXMLElement) throws {
        self.init(status: status, headers: headers, body: try xml.serialized())
        self.headers.replaceOrAdd(name: "Content-Type", value: "application/xml; charset=\"utf-8\"")
    }

    /// A `207 Multi-Status` response.
    public init(_ multistatus: WebDAVMultistatus) throws {
        try self.init(status: .multiStatus, xml: multistatus.element)
    }

    /// Whether the status is 2xx. A `207` response can still contain failures; see ``requireSuccess()``.
    public var isSuccess: Bool { (200..<300).contains(self.status.code) }

    /// The `Lock-Token` header, without its angle brackets.
    public var lockToken: String? { self.headers.first(name: "Lock-Token").map(Self.unbracket) }

    /// Return this response if the whole operation succeeded, otherwise throw.
    ///
    /// Errors within a `207 Multi-Status` body, such as a collection that was only partly deleted, also throw.
    /// Do not use this for `PROPFIND`, where a missing property is reported as an error in the same way.
    @discardableResult
    public func requireSuccess() throws -> WebDAVResponse {
        guard self.isSuccess else { throw NIOWebDAVError.unsuccessfulStatus(self) }
        if self.status == .multiStatus {
            let responses = try self.multistatus().responses
            guard !responses.isEmpty, responses.allSatisfy({ $0.status != nil || !$0.propertyStatuses.isEmpty }) else {
                throw NIOWebDAVError.unexpectedResponse(self, reason: "missing operation status in multistatus")
            }
            let failures = responses.filter { !$0.isSuccess }
            guard failures.isEmpty else { throw NIOWebDAVError.multistatusFailure(self, failures: failures) }
        }
        return self
    }

    /// Parse the body of a `207 Multi-Status` response. Throws if this is a different response.
    public func multistatus() throws -> WebDAVMultistatus {
        guard self.isSuccess else { throw NIOWebDAVError.unsuccessfulStatus(self) }
        guard self.status == .multiStatus else {
            throw NIOWebDAVError.unexpectedResponse(self, reason: "expected 207 Multi-Status")
        }
        return try WebDAVMultistatus(WebDAVXMLElement(parsing: self.body))
    }

    static func unbracket(_ value: String) -> String {
        let trimmed = value.trimmingXMLWhitespace()
        return trimmed.hasPrefix("<") && trimmed.hasSuffix(">") ? String(trimmed.dropFirst().dropLast()) : trimmed
    }
}
