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
import NIOPosix
import NIOSSL
import NIOWebDAV

/// A high-level async/await WebDAV client.
///
/// Paths are decoded strings relative to the configured URL, such as `"Photos/summer 2026.jpg"`; an
/// empty path is the base directory itself. It is safe to call methods concurrently from several tasks:
/// each request uses its own connection, up to ``Configuration/maximumConnections``, and idle
/// connections are reused.
///
/// ```swift
/// var config = WebDAVClient.Configuration(url: try .init("https://cloud.example.com/dav"))
/// config.credentials = .password(username: "alice", password: "secret")
///
/// try await WebDAVClient.withClient(config) { client in
///     for item in try await client.list() {
///         print(item.name)
///     }
/// }
/// ```
///
/// Error statuses throw ``NIOWebDAVError`` with type ``NIOWebDAVError/ErrorType/unsuccessfulStatus``;
/// the status is in ``NIOWebDAVError/status``.
@available(macOS 10.15, iOS 13, tvOS 13, watchOS 6, *)
public final class WebDAVClient: Sendable {
    /// How to authenticate.
    public struct Credentials: Sendable, CustomStringConvertible {
        enum Kind: Sendable {
            case password(username: String, password: String)
            case bearer(String)
        }

        let kind: Kind

        /// A user name and password, used with Digest or Basic authentication, whichever the server asks
        /// for. Digest is preferred. Basic over plain HTTP sends the password in the clear.
        public static func password(username: String, password: String) -> Credentials {
            Credentials(kind: .password(username: username, password: password))
        }

        /// A bearer token, sent with every request.
        public static func bearer(_ token: String) -> Credentials {
            Credentials(kind: .bearer(token))
        }

        public var description: String {
            switch self.kind {
            case .password(let username, _): return "password(username: \(username), password: <redacted>)"
            case .bearer: return "bearer(<redacted>)"
            }
        }
    }

    public struct Configuration: Sendable {
        /// The server and base directory.
        public var url: WebDAVServerURL
        /// `nil` (the default) means anonymous access.
        public var credentials: Credentials?
        /// TLS settings for `https` URLs.
        public var tlsConfiguration: TLSConfiguration
        /// The name used for SNI and to verify the server's certificate. If `nil`, the URL's host is used,
        /// unless it is an IP address, in which case the certificate must contain that address.
        public var serverHostname: String?
        /// Headers to add to every request, e.g. `User-Agent`.
        public var additionalHeaders: HTTPHeaders
        /// The timeout for opening a TCP connection. TLS is covered by ``responseTimeout``.
        public var connectTimeout: TimeAmount
        /// How long the server may go without sending or accepting any data while a request is active.
        /// It does not limit the total duration of a transfer.
        public var responseTimeout: TimeAmount
        /// How long to wait for `100 Continue` before sending an upload anyway. See ``WebDAVClient/upload(to:length:contentType:overwrite:ifMatch:locks:isolation:_:)``.
        public var continueTimeout: TimeAmount
        /// How long an unused connection is kept.
        public var idleTimeout: TimeAmount
        /// How many requests can be active at once. Further ones wait.
        public var maximumConnections: Int
        /// The largest response body to hold in memory, for listings and ``WebDAVClient/download(_:)``.
        public var maximumBufferedBodySize: Int

        public init(url: WebDAVServerURL, credentials: Credentials? = nil) {
            self.url = url
            self.credentials = credentials
            self.tlsConfiguration = .makeClientConfiguration()
            self.serverHostname = nil
            self.additionalHeaders = ["User-Agent": "swift-nio-webdav"]
            self.connectTimeout = .seconds(10)
            self.responseTimeout = .seconds(60)
            self.continueTimeout = .seconds(1)
            self.idleTimeout = .seconds(30)
            self.maximumConnections = 4
            self.maximumBufferedBodySize = 64 * 1024 * 1024
        }
    }

    /// Writes the body of a streaming upload.
    public struct UploadWriter: Sendable {
        fileprivate let connection: HTTPConnection

        /// Write a chunk. Returns once the network has accepted it, so memory use stays bounded.
        public func write(_ bytes: ByteBuffer) async throws {
            try await self.connection.write(bytes)
        }
    }

    public let configuration: Configuration
    private let pool: ConnectionPool
    private let authenticator: Authenticator

    /// Create a client. Nothing is sent until the first request. Call ``close()`` when done, or use
    /// ``withClient(_:group:isolation:_:)``, which does.
    ///
    /// Throws if the TLS configuration is invalid.
    public init(
        _ configuration: Configuration,
        group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) throws {
        let url = configuration.url
        try url.validate()
        var tls: (context: NIOSSLContext, hostname: String?)?
        if url.isSecure {
            tls = (
                try NIOSSLContext(configuration: configuration.tlsConfiguration),
                configuration.serverHostname ?? (url.isIPAddress ? nil : url.host)
            )
        }
        self.configuration = configuration
        self.authenticator = Authenticator(credentials: configuration.credentials)
        self.pool = ConnectionPool(
            settings: .init(
                host: url.host,
                port: url.port,
                tls: tls,
                connectTimeout: configuration.connectTimeout,
                responseTimeout: configuration.responseTimeout,
                idleTimeout: configuration.idleTimeout,
                maximumConnections: configuration.maximumConnections
            ),
            group: group
        )
    }

    /// Create a client, run `body`, then close the client, even if `body` throws.
    public static func withClient<Result>(
        _ configuration: Configuration,
        group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (WebDAVClient) async throws -> sending Result
    ) async throws -> sending Result {
        let client = try WebDAVClient(configuration, group: group)
        let result: Result
        do {
            result = try await body(client)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
        return result
    }

    /// Close all connections. Outstanding operations fail with ``NIOWebDAVError/ErrorType/clientClosed``.
    public func close() async {
        await self.pool.close()
    }

    // MARK: - Raw requests

    /// Send any request and return the response, without checking its status.
    ///
    /// ``WebDAVRequest/path`` is sent as it is: use ``requestTarget(for:)`` to get one for a relative path.
    /// Authentication is handled, and redirects of methods that only read are followed within the server.
    public func send(_ request: WebDAVRequest) async throws -> WebDAVResponse {
        let limit = self.configuration.maximumBufferedBodySize
        return try await self.perform(
            request,
            body: request.body.map { .replayable(length: UInt64($0.readableBytes)) } ?? .none,
            sendBody: { writer in
                if let body = request.body { try await writer.write(body) }
            },
            receive: { head, connection in
                WebDAVResponse(
                    status: head.status,
                    headers: head.headers,
                    body: try await connection.collectBody(limit: limit)
                )
            }
        )
    }

    /// The absolute, percent-encoded path for a path relative to the base URL.
    public func requestTarget(for path: String) throws -> String {
        try self.configuration.url.target(for: path)
    }

    // MARK: - Information

    /// Ask what the server supports (`OPTIONS`).
    ///
    /// Servers may answer without checking credentials. Use ``info(_:)`` to test a login.
    public func capabilities(of path: String = "") async throws -> WebDAVCapabilities {
        let response = try await self.send(.options(self.requestTarget(for: path))).requireSuccess()
        return WebDAVCapabilities(
            complianceClasses: response.headers[canonicalForm: "DAV"].map(String.init),
            allowedMethods: response.headers[canonicalForm: "Allow"].map(String.init)
        )
    }

    /// Get information about a file or directory.
    public func info(_ path: String = "") async throws -> WebDAVItem {
        let target = try self.requestTarget(for: path)
        let response = try await self.propfindOne(target, names: WebDAVItem.propertyNames)
        return WebDAVItem(response, path: path)
    }

    /// Whether a file or directory exists.
    public func exists(_ path: String) async throws -> Bool {
        do {
            _ = try await self.info(path)
            return true
        } catch let error as NIOWebDAVError where error.status == .notFound {
            return false
        }
    }

    /// List the contents of a directory. The directory itself is not included.
    public func list(_ path: String = "") async throws -> [WebDAVItem] {
        let url = self.configuration.url
        let target = try url.target(for: path, isDirectory: true)
        let response = try await self.send(.propfind(target, depth: .one, .properties(WebDAVItem.propertyNames)))
        guard let requested = WebDAVServerURL.decodedSegments(target) else {
            throw NIOWebDAVError.invalidPath(path)
        }
        let entries = try response.multistatus().responses.compactMap { entry -> ListingEntry? in
            ListingEntry(response: entry, requested: requested)
        }

        // Some reverse proxies rewrite the whole path, and some servers omit the collection
        // itself. Do not mistake the first subdirectory for the collection in the latter case.
        let own: ListingEntry?
        if let exact = entries.first(where: { $0.segments == requested }) {
            own = exact
        } else if entries.contains(where: { $0.isChild(of: requested) }) {
            own = nil
        } else {
            let directories = entries.filter { $0.response.isCollection }
            guard let root = directories.min(by: { $0.segments.count < $1.segments.count }),
                directories.allSatisfy({ $0.segments.starts(with: root.segments) })
            else {
                throw NIOWebDAVError.unexpectedResponse(response, reason: "the directory is missing from its listing")
            }
            own = root
        }
        if let own {
            if let status = own.response.status, !(200..<300).contains(status.code) {
                throw NIOWebDAVError.unsuccessfulStatus(WebDAVResponse(status: status))
            }
            guard own.response.isCollection else {
                throw NIOWebDAVError.unexpectedResponse(response, reason: "not a directory")
            }
        }

        // Only the immediate child name is trusted. Never use a server-provided path as a
        // subsequent request target, including when a reverse proxy has rewritten the hrefs.
        let parent = own?.segments ?? requested
        var seen = Set<[UInt8]>()
        return entries.compactMap { entry in
            guard entry.isChild(of: parent), let name = entry.segments.last,
                entry.origin == nil || entry.origin == (own?.origin ?? url.origin.lowercased()),
                entry.response.status.map({ (200..<300).contains($0.code) }) ?? true,
                seen.insert(Array(name.utf8)).inserted
            else { return nil }
            return WebDAVItem(entry.response, path: "\(path)/\(name)")
        }
    }

    private struct ListingEntry {
        let response: WebDAVMultistatus.Response
        let segments: [String]
        let origin: String?

        init?(response: WebDAVMultistatus.Response, requested: [String]) {
            let href = response.href
            guard !href.hasPrefix("//") else { return nil }
            let path = WebDAVPath.path(ofReference: href)
            guard let components = WebDAVServerURL.decodedSegments(path) else { return nil }
            if !href.hasPrefix("/"), path.hasPrefix("/") {
                guard let url = try? WebDAVServerURL(href) else { return nil }
                self.origin = url.origin.lowercased()
            } else {
                self.origin = nil
            }
            self.response = response
            self.segments = path.hasPrefix("/") ? components : requested + components
        }

        func isChild(of parent: [String]) -> Bool {
            self.segments.count == parent.count + 1 && self.segments.starts(with: parent)
        }
    }

    /// The storage quota that applies to a directory (RFC 4331).
    public func quota(of path: String = "") async throws -> WebDAVQuota {
        let names = ["quota-available-bytes", "quota-used-bytes"].map(WebDAVName.dav)
        let response = try await self.propfindOne(
            self.configuration.url.target(for: path, isDirectory: true),
            names: names
        )
        let values = names.map { response[$0].flatMap { UInt64($0.trimmedText) } }
        return WebDAVQuota(available: values[0], used: values[1])
    }

    // MARK: - Properties

    /// Get properties of a file or directory. Those that do not exist are left out.
    public func properties(_ names: [WebDAVName], of path: String) async throws -> [WebDAVName: WebDAVXMLElement] {
        let response = try await self.propfindOne(self.requestTarget(for: path), names: names)
        return Dictionary(response.properties.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Set and remove properties (`PROPPATCH`). Either all changes are made or none.
    public func updateProperties(
        _ update: WebDAVPropertyUpdate,
        of path: String,
        locks: [WebDAVLock] = []
    ) async throws {
        let request = try WebDAVRequest.proppatch(self.requestTarget(for: path), update)
        try await self.send(request.submitting(locks)).requireSuccess()
    }

    private func propfindOne(_ target: String, names: [WebDAVName]) async throws -> WebDAVMultistatus.Response {
        let response = try await self.send(.propfind(target, depth: .zero, .properties(names)))
        guard let first = try response.multistatus().responses.first else {
            throw NIOWebDAVError.unexpectedResponse(response, reason: "empty multistatus")
        }
        if let status = first.status, !(200..<300).contains(status.code) {
            throw NIOWebDAVError.unsuccessfulStatus(WebDAVResponse(status: status))
        }
        return first
    }

    // MARK: - Changes

    /// Create a directory (`MKCOL`). Its parent must exist. Fails with `405 Method Not Allowed` if the path exists.
    public func makeDirectory(_ path: String, locks: [WebDAVLock] = []) async throws {
        let target = try self.configuration.url.target(for: path, isDirectory: true)
        try await self.send(WebDAVRequest.mkcol(target).submitting(locks)).requireSuccess()
    }

    /// Delete a file, or a directory and everything in it (`DELETE`).
    ///
    /// If only some of the contents could be deleted, the error has type
    /// ``NIOWebDAVError/ErrorType/multistatusFailure``.
    public func delete(_ path: String, ifMatch etag: String? = nil, locks: [WebDAVLock] = []) async throws {
        // An empty path is more likely a mistake than a request to delete everything.
        guard path.contains(where: { $0 != "/" }) else { throw NIOWebDAVError.invalidPath(path) }
        var request = WebDAVRequest.delete(try self.requestTarget(for: path))
        if let etag { request.headers.add(name: "If-Match", value: etag) }
        try await self.send(request.submitting(locks)).requireSuccess()
    }

    /// Move or rename a file or directory (`MOVE`).
    ///
    /// - parameter overwrite: Replace the destination if it exists. Otherwise the server answers
    ///   `412 Precondition Failed`. Replacing a directory deletes its previous contents.
    public func move(
        _ source: String,
        to destination: String,
        overwrite: Bool = false,
        locks: [WebDAVLock] = []
    ) async throws {
        let (from, to) = try self.targets(source, destination)
        try await self.send(WebDAVRequest.move(from, to: to, overwrite: overwrite).submitting(locks)).requireSuccess()
    }

    /// Copy a file, or a directory and everything in it, on the server (`COPY`).
    ///
    /// - parameter overwrite: See ``move(_:to:overwrite:locks:)``.
    public func copy(
        _ source: String,
        to destination: String,
        overwrite: Bool = false,
        locks: [WebDAVLock] = []
    ) async throws {
        let (from, to) = try self.targets(source, destination)
        try await self.send(WebDAVRequest.copy(from, to: to, overwrite: overwrite).submitting(locks)).requireSuccess()
    }

    private func targets(_ source: String, _ destination: String) throws -> (from: String, to: String) {
        for path in [source, destination] where !path.contains(where: { $0 != "/" }) {
            throw NIOWebDAVError.invalidPath(path)
        }
        // If the source is marked as a directory, the destination must be too: nginx insists.
        let to = try self.configuration.url.target(for: destination, isDirectory: source.hasSuffix("/"))
        return (try self.requestTarget(for: source), self.configuration.url.origin + to)
    }

    // MARK: - Locks

    /// Lock a file or directory (`LOCK`). If it does not exist, servers create an empty file.
    ///
    /// Pass the lock to operations on the resource; they fail with `423 Locked` otherwise. Servers can
    /// shorten the timeout, so check ``WebDAVLock/timeout`` and call ``refresh(_:timeout:)`` before it ends.
    public func lock(
        _ path: String,
        scope: WebDAVLockScope = .exclusive,
        depth: WebDAVDepth = .infinity,
        timeout: WebDAVTimeout? = nil,
        owner: String? = nil
    ) async throws -> WebDAVLock {
        let target = try self.requestTarget(for: path)
        let request = try WebDAVRequest.lock(target, .init(scope: scope, owner: owner), depth: depth, timeout: timeout)
        let response = try await self.send(request).requireSuccess()
        let locks = WebDAVLock.locks(inPropertiesOf: try WebDAVXMLElement(parsing: response.body))
        // The body can also list shared locks held by others.
        guard let token = response.lockToken ?? (locks.count == 1 ? locks[0].token : nil) else {
            throw NIOWebDAVError.unexpectedResponse(response, reason: "no lock token")
        }
        var lock =
            locks.first { $0.token == token } ?? WebDAVLock(token: token, root: nil, scope: scope, depth: depth)
        lock.root = target
        return lock
    }

    /// Restart a lock's timeout. Returns the updated lock.
    public func refresh(_ lock: WebDAVLock, timeout: WebDAVTimeout? = nil) async throws -> WebDAVLock {
        let request = WebDAVRequest.refreshLock(try Self.target(of: lock), token: lock.token, timeout: timeout)
        let response = try await self.send(request).requireSuccess()
        var result = lock
        let locks = WebDAVLock.locks(inPropertiesOf: try WebDAVXMLElement(parsing: response.body))
        result.timeout = locks.first { $0.token == lock.token }?.timeout
        return result
    }

    /// Release a lock (`UNLOCK`).
    public func unlock(_ lock: WebDAVLock) async throws {
        try await self.send(.unlock(Self.target(of: lock), token: lock.token)).requireSuccess()
    }

    private static func target(of lock: WebDAVLock) throws -> String {
        guard let root = lock.root else { throw NIOWebDAVError.invalidPath("the lock has no root") }
        return WebDAVPath.path(ofReference: root)
    }

    // MARK: - Downloads

    /// Download a file into memory.
    ///
    /// Throws ``NIOWebDAVError/ErrorType/bodyTooLarge`` if it exceeds
    /// ``Configuration/maximumBufferedBodySize``. Use ``download(_:offset:ifMatch:isolation:chunkHandler:)`` for large files.
    public func download(_ path: String) async throws -> ByteBuffer {
        let limit = self.configuration.maximumBufferedBodySize
        var result = ByteBuffer()
        try await self.download(path) { chunk in
            guard result.readableBytes + chunk.readableBytes <= limit else {
                throw NIOWebDAVError.bodyTooLarge(limit: limit)
            }
            result.writeImmutableBuffer(chunk)
        }
        return result
    }

    /// Download a file, passing each chunk to `chunkHandler` as it arrives.
    ///
    /// Backpressure is applied: no more is read from the network until `chunkHandler` returns. If the
    /// connection is lost before the file is complete this throws, and the download can be resumed.
    ///
    /// - parameters:
    ///     - offset: Resume from this byte offset. Throws if the server does not support ranges.
    ///     - etag: Fail with `412 Precondition Failed` if the file has a different entity tag. Use it when
    ///       resuming, so that two versions of a file are not mixed.
    public func download(
        _ path: String,
        offset: UInt64 = 0,
        ifMatch etag: String? = nil,
        isolation: isolated (any Actor)? = #isolation,
        chunkHandler: (ByteBuffer) async throws -> Void
    ) async throws {
        var request = WebDAVRequest.get(try self.requestTarget(for: path))
        if offset > 0 { request.headers.add(name: "Range", value: "bytes=\(offset)-") }
        if let etag { request.headers.add(name: "If-Match", value: etag) }
        let limit = self.configuration.maximumBufferedBodySize

        try await self.perform(
            request,
            body: .none,
            sendBody: { _ in },
            receive: { head, connection in
                guard (200..<300).contains(head.status.code) else {
                    throw NIOWebDAVError.unsuccessfulStatus(
                        WebDAVResponse(
                            status: head.status,
                            headers: head.headers,
                            body: try await connection.collectBody(limit: limit)
                        )
                    )
                }
                let remaining = offset > 0 ? Self.rangeLength(head, offset: offset) : nil
                guard offset == 0 ? head.status == .ok : remaining != nil else {
                    throw NIOWebDAVError.unexpectedResponse(
                        WebDAVResponse(status: head.status, headers: head.headers),
                        reason: "the server did not return the requested file or range"
                    )
                }
                var received: UInt64 = 0
                while let chunk = try await connection.nextBodyChunk() {
                    received += UInt64(chunk.readableBytes)
                    if let remaining, received > remaining {
                        throw NIOWebDAVError.bodyLengthMismatch(expected: remaining, actual: received)
                    }
                    try await chunkHandler(chunk)
                }
                if let remaining, received != remaining {
                    throw NIOWebDAVError.bodyLengthMismatch(expected: remaining, actual: received)
                }
            }
        )
    }

    /// An open-ended range must start at the resume offset and run through the end of the file.
    private static func rangeLength(_ head: HTTPResponseHead, offset: UInt64) -> UInt64? {
        guard head.status == .partialContent, let range = head.headers.first(name: "Content-Range")?.lowercased(),
            range.hasPrefix("bytes \(offset)-")
        else { return nil }
        let fields = range.dropFirst("bytes \(offset)-".count).split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2, let end = UInt64(fields[0]), end >= offset,
            fields[1] == "*" || (end < UInt64.max && UInt64(fields[1]) == end + 1)
        else { return nil }
        let length = end - offset + 1
        if let declared = head.headers.first(name: "Content-Length"), UInt64(declared) != length { return nil }
        return length
    }

    // MARK: - Uploads

    /// Upload a file from memory (`PUT`).
    ///
    /// See ``upload(to:length:contentType:overwrite:ifMatch:locks:isolation:_:)`` for the parameters.
    ///
    /// - returns: The new entity tag, if the server sent it.
    @discardableResult
    public func upload(
        _ data: ByteBuffer,
        to path: String,
        contentType: String? = nil,
        overwrite: Bool = true,
        ifMatch etag: String? = nil,
        locks: [WebDAVLock] = []
    ) async throws -> String? {
        var request = try self.uploadRequest(path, contentType, overwrite: overwrite, ifMatch: etag, locks: locks)
        request.body = data
        return try await self.send(request).requireSuccess().headers.first(name: "ETag")
    }

    /// Upload a file whose contents are produced by `body` (`PUT`).
    ///
    /// `body` is run at most once. To make that possible the server is asked to confirm, with
    /// `Expect: 100-continue`, that it will accept the upload (and the credentials) before `body` starts.
    /// If the upload fails, or `body` throws, the state of the file depends on the server.
    ///
    /// - parameters:
    ///     - length: The exact number of bytes that `body` will write. If `nil`, chunked encoding is used,
    ///       which some servers refuse with `411 Length Required`.
    ///     - overwrite: If `false`, fail with `412 Precondition Failed` if the file exists.
    ///     - etag: Fail with `412 Precondition Failed` unless the file exists with this entity tag. Weak
    ///       tags (`W/"..."`), which Apache uses for files that just changed, never match.
    ///     - locks: Locks held on the file or its parent directory.
    /// - returns: The new entity tag, if the server sent it.
    @discardableResult
    public func upload(
        to path: String,
        length: UInt64?,
        contentType: String? = nil,
        overwrite: Bool = true,
        ifMatch etag: String? = nil,
        locks: [WebDAVLock] = [],
        isolation: isolated (any Actor)? = #isolation,
        _ body: (UploadWriter) async throws -> Void
    ) async throws -> String? {
        let request = try self.uploadRequest(path, contentType, overwrite: overwrite, ifMatch: etag, locks: locks)
        let limit = self.configuration.maximumBufferedBodySize
        if self.authenticator.awaitsChallenge {
            // Not every server checks credentials before it asks for the body, so log in with a request that
            // can be repeated. Other errors do not matter here: the upload itself may still be allowed.
            let base = try self.configuration.url.target(for: "", isDirectory: true)
            let response = try await self.send(.propfind(base, depth: .zero, .properties([.dav("resourcetype")])))
            if response.status == .unauthorized { throw NIOWebDAVError.unsuccessfulStatus(response) }
        }
        return try await self.perform(
            request,
            body: .stream(length: length),
            sendBody: body,
            receive: { head, connection in
                WebDAVResponse(
                    status: head.status,
                    headers: head.headers,
                    body: try await connection.collectBody(limit: limit)
                )
            }
        ).requireSuccess().headers.first(name: "ETag")
    }

    private func uploadRequest(
        _ path: String,
        _ contentType: String?,
        overwrite: Bool,
        ifMatch etag: String?,
        locks: [WebDAVLock]
    ) throws -> WebDAVRequest {
        guard !path.hasSuffix("/"), !path.isEmpty else { throw NIOWebDAVError.invalidPath(path) }
        var request = WebDAVRequest(method: .PUT, path: try self.requestTarget(for: path))
        if let contentType { request.headers.add(name: "Content-Type", value: contentType) }
        if !overwrite { request.headers.add(name: "If-None-Match", value: "*") }
        if let etag { request.headers.add(name: "If-Match", value: etag) }
        return request.submitting(locks)
    }

    // MARK: - Performing requests

    private enum BodyKind {
        case none
        /// Can be sent again, e.g. after an authentication challenge.
        case replayable(length: UInt64)
        case stream(length: UInt64?)
    }

    /// The progress of one attempt to send a request, which decides whether it can be repeated.
    private struct Attempt {
        var bodyStarted = false
        var responseStarted = false
    }

    private enum Outcome<Result: Sendable>: Sendable {
        case finished(Result)
        case challenged
        case redirected(String)
        case expectationFailed
    }

    /// Send a request and receive its response, repeating it if necessary.
    private func perform<Result: Sendable>(
        _ request: WebDAVRequest,
        body: BodyKind,
        isolation: isolated (any Actor)? = #isolation,
        sendBody: (UploadWriter) async throws -> Void,
        receive: (HTTPResponseHead, HTTPConnection) async throws -> Result
    ) async throws -> Result {
        var request = request
        for (name, value) in self.configuration.additionalHeaders where !request.headers.contains(name: name) {
            request.headers.add(name: name, value: value)
        }
        // Large bodies also ask first, because servers can close the connection instead of reading a body
        // that they refuse, which would lose the response.
        var expectsContinue: Bool
        switch body {
        case .none: expectsContinue = false
        case .replayable(let length): expectsContinue = length > 256 * 1024
        case .stream(let length): expectsContinue = length != 0
        }
        var wasChallenged = false
        var challenges = 0
        var redirects = 0
        var needsFreshConnection = false

        while true {
            let (connection, isReused) = try await self.pool.checkout(fresh: needsFreshConnection)
            let authorization = self.authenticator.authorization(method: request.method, uri: request.path)
            var attempt = Attempt()
            let outcome: Outcome<Result>
            do {
                outcome = try await withTaskCancellationHandler(
                    operation: {
                        try Task.checkCancellation()
                        return try await self.exchange(
                            request,
                            authorization: authorization,
                            body: body,
                            expectsContinue: expectsContinue,
                            wasChallenged: wasChallenged,
                            mayAuthenticate: challenges < 3,
                            mayRedirect: redirects < 5,
                            on: connection,
                            attempt: &attempt,
                            sendBody: sendBody,
                            receive: receive
                        )
                    },
                    onCancel: { connection.close(CancellationError()) },
                    isolation: isolation
                )
            } catch {
                await self.pool.release(connection)
                if Task.isCancelled { throw CancellationError() }
                // The server can close an idle connection just as it is reused. If nothing was sent, any
                // request can be repeated; otherwise the server may have acted on it, so only those
                // without side effects are.
                let nothingSent = error is StaleConnection
                let isRepeatable =
                    Self.isReadOnly(request.method) && !attempt.responseStarted && Self.isConnectionLoss(error)
                if isReused, nothingSent || isRepeatable {
                    needsFreshConnection = !nothingSent
                    continue
                }
                throw nothingSent ? NIOWebDAVError.connectionClosed : error
            }
            await self.pool.release(connection)
            try Task.checkCancellation()

            switch outcome {
            case .finished(let result):
                return result
            case .challenged:
                wasChallenged = true
                challenges += 1
            case .redirected(let target):
                request.path = target
                redirects += 1
                wasChallenged = false
            case .expectationFailed:
                expectsContinue = false
            }
        }
    }

    /// Send a request once on a connection.
    private func exchange<Result: Sendable>(
        _ request: WebDAVRequest,
        authorization: String?,
        body: BodyKind,
        expectsContinue: Bool,
        wasChallenged: Bool,
        mayAuthenticate: Bool,
        mayRedirect: Bool,
        on connection: HTTPConnection,
        attempt: inout Attempt,
        isolation: isolated (any Actor)? = #isolation,
        sendBody: (UploadWriter) async throws -> Void,
        receive: (HTTPResponseHead, HTTPConnection) async throws -> Result
    ) async throws -> Outcome<Result> {
        var head = request.head(host: self.configuration.url.authority)
        if let authorization { head.headers.replaceOrAdd(name: "Authorization", value: authorization) }
        if expectsContinue { head.headers.replaceOrAdd(name: "Expect", value: "100-continue") }
        var hasBody = true
        var declaredLength: UInt64?
        switch body {
        case .none: hasBody = false
        case .replayable(let length): declaredLength = length
        case .stream(let length): declaredLength = length
        }
        if let declaredLength { head.headers.replaceOrAdd(name: "Content-Length", value: "\(declaredLength)") }
        try await connection.start(head, hasBody: hasBody, declaredLength: declaredLength)

        var responseHead: HTTPResponseHead?
        if expectsContinue {
            // Older servers ignore Expect, so do not wait for long.
            let part = try await connection.nextPart(within: self.configuration.continueTimeout)
            if case .head(let head) = part, head.status.code >= 200 {
                guard head.status.code >= 300 else {
                    throw NIOWebDAVError.unexpectedResponse(
                        WebDAVResponse(status: head.status, headers: head.headers),
                        reason: "upload accepted before the body was sent"
                    )
                }
                responseHead = head
            }
        }
        if responseHead == nil {
            if hasBody {
                attempt.bodyStarted = true
                do {
                    try await sendBody(UploadWriter(connection: connection))
                    try await connection.finishRequest()
                } catch {
                    // If the server refused the upload midway, its response says why.
                    guard try await connection.hasEarlyResponse() else { throw error }
                }
            }
            while responseHead == nil {
                if case .head(let head) = try await connection.nextPart(), head.status.code >= 200 {
                    responseHead = head
                }
            }
        }
        attempt.responseStarted = true
        let response = responseHead!

        // The body can be sent again unless part of a stream was consumed.
        var canRepeat = true
        if case .stream = body, attempt.bodyStarted { canRepeat = false }
        if canRepeat {
            if mayAuthenticate, response.status == .unauthorized,
                self.authenticator.handleChallenge(
                    response.headers,
                    sent: authorization,
                    wasChallenged: wasChallenged
                )
            {
                try await self.discardBody(on: connection)
                return .challenged
            }
            if expectsContinue, response.status == .expectationFailed {
                try await self.discardBody(on: connection)
                return .expectationFailed
            }
            if mayRedirect, Self.isReadOnly(request.method), let target = self.redirectTarget(response) {
                try await self.discardBody(on: connection)
                return .redirected(target)
            }
        }
        return .finished(try await receive(response, connection))
    }

    private func discardBody(on connection: HTTPConnection) async throws {
        _ = try await connection.collectBody(limit: self.configuration.maximumBufferedBodySize)
    }

    /// Where to repeat a request, if the response redirects to another path on the same server. Redirects
    /// to other servers are not followed, because that would send them the credentials.
    private func redirectTarget(_ response: HTTPResponseHead) -> String? {
        guard [301, 302, 307, 308].contains(response.status.code),
            let location = response.headers.first(name: "Location")
        else { return nil }
        return self.configuration.url.redirectTarget(location)
    }

    private static func isReadOnly(_ method: HTTPMethod) -> Bool {
        [.GET, .HEAD, .OPTIONS, .PROPFIND].contains(method)
    }

    private static func isConnectionLoss(_ error: any Error) -> Bool {
        error is IOError || error is ChannelError || (error as? NIOWebDAVError)?.type == .connectionClosed
    }
}

extension WebDAVRequest {
    /// This request with the tokens of the given locks.
    fileprivate func submitting(_ locks: [WebDAVLock]) -> WebDAVRequest {
        var request = self
        if !locks.isEmpty { request.ifHeader = WebDAVIfHeader(locks: locks) }
        return request
    }
}
