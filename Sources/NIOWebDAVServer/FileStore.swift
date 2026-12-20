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
import NIOWebDAV

/// Answers WebDAV requests from a directory. It is meant for demonstration and tests.
///
/// Locks and dead properties are kept in memory, and all requests are handled one after another.
final class FileStore: Sendable {
    private struct State {
        var locks: [WebDAVLock] = []
        var expiry: [String: Date] = [:]
        /// Dead properties by decoded path.
        var properties: [String: [WebDAVName: WebDAVXMLElement]] = [:]
    }

    /// Ends the handling of a request with an error response.
    private struct Failure: Error {
        var response: WebDAVResponse
        init(_ status: HTTPResponseStatus) { self.response = WebDAVResponse(status: status) }
        init(_ status: HTTPResponseStatus, condition: String) throws {
            self.response = try WebDAVResponse(
                status: status,
                xml: WebDAVXMLElement(.dav("error"), elements: [WebDAVXMLElement(.dav(condition))])
            )
        }
    }

    private let root: URL
    /// The accepted value of `Authorization`, or `nil` to accept everyone.
    private let authorization: String?
    private let state = NIOLockedValueBox(State())

    init(root: URL, username: String? = nil, password: String? = nil) {
        self.root = root.resolvingSymlinksInPath()
        self.authorization = username.map {
            "Basic " + Data("\($0):\(password ?? "")".utf8).base64EncodedString()
        }
    }

    func respond(to request: WebDAVRequest) -> WebDAVResponse {
        if let authorization, request.headers.first(name: "Authorization") != authorization {
            return WebDAVResponse(
                status: .unauthorized,
                headers: ["WWW-Authenticate": "Basic realm=\"NIOWebDAVServer\", charset=\"UTF-8\""]
            )
        }
        return self.state.withLockedValue { state in
            do {
                return try self.handle(request, state: &state)
            } catch let failure as Failure {
                return failure.response
            } catch is NIOWebDAVError {
                return WebDAVResponse(status: .badRequest)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                return WebDAVResponse(status: .notFound)
            } catch CocoaError.fileWriteNoPermission, CocoaError.fileReadNoPermission {
                return WebDAVResponse(status: .forbidden)
            } catch CocoaError.fileWriteOutOfSpace {
                return WebDAVResponse(status: .insufficientStorage)
            } catch {
                return WebDAVResponse(status: .internalServerError)
            }
        }
    }

    private func handle(_ request: WebDAVRequest, state: inout State) throws -> WebDAVResponse {
        let now = Date()
        state.locks.removeAll { lock in state.expiry[lock.token].map { $0 < now } ?? false }

        let path = try self.resourcePath(request.path)
        try self.checkPreconditions(request, path: path, state: state)
        switch request.method {
        case .OPTIONS:
            return WebDAVResponse(
                status: .ok,
                headers: [
                    "DAV": "1, 2",
                    "MS-Author-Via": "DAV",
                    "Allow":
                        "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, COPY, MOVE, PROPFIND, PROPPATCH, LOCK, UNLOCK",
                ]
            )
        case .GET, .HEAD: return try self.get(request, path: path)
        case .PUT: return try self.put(request, path: path, state: state)
        case .DELETE:
            guard path != "/" else { throw Failure(.forbidden) }
            guard self.exists(path) else { throw Failure(.notFound) }
            try self.checkLocks(request, path: path, recursive: true, state: state)
            try self.remove(path, state: &state)
            return WebDAVResponse(status: .noContent)
        case .MKCOL:
            guard request.body.map({ $0.readableBytes == 0 }) ?? true else { throw Failure(.unsupportedMediaType) }
            guard !self.exists(path) else { throw Failure(.methodNotAllowed) }
            try self.requireParent(of: path)
            try self.checkLocks(request, path: path, recursive: false, state: state)
            try FileManager.default.createDirectory(at: self.url(path), withIntermediateDirectories: false)
            return WebDAVResponse(status: .created)
        case .COPY, .MOVE: return try self.copyOrMove(request, path: path, state: &state)
        case .PROPFIND: return try self.propfind(request, path: path, state: state)
        case .PROPPATCH: return try self.proppatch(request, path: path, state: &state)
        case .LOCK: return try self.lock(request, path: path, state: &state)
        case .UNLOCK:
            guard let token = request.lockToken else { throw Failure(.badRequest) }
            guard let index = state.locks.firstIndex(where: { $0.token == token && Self.covers($0, path) }) else {
                throw try Failure(.conflict, condition: "lock-token-matches-request-uri")
            }
            state.locks.remove(at: index)
            state.expiry[token] = nil
            return WebDAVResponse(status: .noContent)
        default: throw Failure(.methodNotAllowed)
        }
    }

    // MARK: - Paths

    /// The decoded path for a request target or `Destination`: absolute and without a trailing slash.
    private func resourcePath(_ reference: String) throws -> String {
        let segments = WebDAVPath.decode(WebDAVPath.path(ofReference: reference)).split(separator: "/")
        guard !segments.contains(where: { $0 == "." || $0 == ".." || $0.utf8.contains(0) }) else {
            throw Failure(.badRequest)
        }
        let path = "/" + segments.joined(separator: "/")
        // Symbolic links must not lead out of the root. The last component may not exist yet.
        let parent = self.url(path).deletingLastPathComponent().resolvingSymlinksInPath().path
        let resolved = self.url(path).resolvingSymlinksInPath().path
        let root = self.root.path
        guard path == "/" || [parent, resolved].allSatisfy({ $0 == root || $0.hasPrefix(root + "/") }) else {
            throw Failure(.forbidden)
        }
        return path
    }

    private func url(_ path: String) -> URL { self.root.appendingPathComponent(String(path.dropFirst())) }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: self.url(path).path) }

    private func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: self.url(path).path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private static func parent(of path: String) -> String {
        let parent = path[..<path.lastIndex(of: "/")!]
        return parent.isEmpty ? "/" : String(parent)
    }

    private static func isInside(_ path: String, _ directory: String) -> Bool {
        path.hasPrefix(directory == "/" ? "/" : directory + "/") && path != directory
    }

    private func requireParent(of path: String) throws {
        guard self.isDirectory(Self.parent(of: path)) else { throw Failure(.conflict) }
    }

    private func attributes(_ path: String) throws -> (size: UInt64, modified: Date, created: Date) {
        let attributes = try FileManager.default.attributesOfItem(atPath: self.url(path).path)
        let modified = attributes[.modificationDate] as? Date ?? Date(timeIntervalSince1970: 0)
        return (
            (attributes[.size] as? NSNumber)?.uint64Value ?? 0, modified,
            attributes[.creationDate] as? Date ?? modified
        )
    }

    private func etag(_ path: String) throws -> String {
        let attributes = try self.attributes(path)
        let stamp = UInt64(max(0, attributes.modified.timeIntervalSince1970) * 1_000_000)
        return "\"\(String(stamp, radix: 16))-\(String(attributes.size, radix: 16))\""
    }

    private static func timestamp(_ date: Date) -> WebDAVTimestamp {
        WebDAVTimestamp(secondsSinceEpoch: Int64(date.timeIntervalSince1970.rounded(.down)))
    }

    // MARK: - Preconditions and locks

    private func checkPreconditions(_ request: WebDAVRequest, path: String, state: State) throws {
        let etag = self.exists(path) ? try self.etag(path) : nil
        func matches(_ header: String) -> Bool? {
            let values = request.headers[canonicalForm: header]
            return values.isEmpty ? nil : values.contains { etag != nil && ($0 == "*" || $0 == etag!) }
        }
        if matches("If-Match") == false { throw Failure(.preconditionFailed) }
        if matches("If-None-Match") == true {
            throw Failure(request.method == .GET || request.method == .HEAD ? .notModified : .preconditionFailed)
        }

        guard let text = request.headers.first(name: "If") else { return }
        let isTrue = try WebDAVIfHeader(parsing: text).lists.contains { list in
            let resource = try list.resource.map { try self.resourcePath($0) } ?? path
            return try list.conditions.allSatisfy { condition in
                let holds: Bool
                switch condition.state {
                case .token(let token):
                    holds = state.locks.contains { $0.token == token && Self.covers($0, resource) }
                case .etag(let etag):
                    holds = try self.exists(resource) && self.etag(resource) == etag
                }
                return holds != condition.isNegated
            }
        }
        guard isTrue else { throw Failure(.preconditionFailed) }
    }

    /// `WebDAVLock.root` holds the decoded path while a lock is in `State`.
    private static func covers(_ lock: WebDAVLock, _ path: String) -> Bool {
        lock.root == path || lock.depth == .infinity && Self.isInside(path, lock.root!)
    }

    /// Check that the request submits the tokens of all locks that protect a resource from being changed.
    private func checkLocks(_ request: WebDAVRequest, path: String, recursive: Bool, state: State) throws {
        // Creating or deleting a member changes its parent.
        let changesParent = recursive || !self.exists(path)
        let relevant = state.locks.filter { lock in
            Self.covers(lock, path) || recursive && Self.isInside(lock.root!, path)
                || changesParent && lock.root == Self.parent(of: path)
        }
        let submitted = Set(request.ifHeader?.tokens ?? [])
        for (_, locks) in Dictionary(grouping: relevant, by: { $0.root! }) {
            // Several locks on one resource are shared: holding one of them is enough.
            guard locks.contains(where: { submitted.contains($0.token) }) else {
                throw try Failure(.locked, condition: "lock-token-submitted")
            }
        }
    }

    private func lock(_ request: WebDAVRequest, path: String, state: inout State) throws -> WebDAVResponse {
        let seconds: UInt32
        if case .seconds(let requested) = request.timeout { seconds = min(requested, 3600) } else { seconds = 600 }

        var lock: WebDAVLock
        var status = HTTPResponseStatus.ok
        var headers = HTTPHeaders()
        if let info = try request.lockInfo() {
            let depth = request.depth ?? .infinity
            guard depth != .one else { throw Failure(.badRequest) }
            let conflicts = state.locks.contains { existing in
                (Self.covers(existing, path) || depth == .infinity && Self.isInside(existing.root!, path))
                    && (existing.scope == .exclusive || info.scope == .exclusive)
            }
            guard !conflicts else { throw try Failure(.locked, condition: "no-conflicting-lock") }
            if !self.exists(path) {
                try self.requireParent(of: path)
                try self.checkLocks(request, path: path, recursive: false, state: state)
                try Data().write(to: self.url(path))
                status = .created
            }
            lock = WebDAVLock(
                token: "urn:uuid:\(UUID().uuidString.lowercased())",
                root: path,
                scope: info.scope,
                depth: depth,
                owner: info.owner
            )
            headers.add(name: "Lock-Token", value: "<\(lock.token)>")
        } else {
            let submitted = request.ifHeader?.tokens ?? []
            guard let existing = state.locks.first(where: { submitted.contains($0.token) && Self.covers($0, path) })
            else { throw Failure(.preconditionFailed) }
            lock = existing
            state.locks.removeAll { $0.token == existing.token }
        }
        lock.timeout = .seconds(seconds)
        state.locks.append(lock)
        state.expiry[lock.token] = Date().addingTimeInterval(Double(seconds))
        return try WebDAVResponse(
            status: status,
            headers: headers,
            xml: WebDAVXMLElement(.dav("prop"), elements: [self.lockDiscovery([lock])])
        )
    }

    private func lockDiscovery(_ locks: [WebDAVLock]) -> WebDAVXMLElement {
        WebDAVXMLElement(
            .dav("lockdiscovery"),
            elements: locks.map { lock in
                var lock = lock
                lock.root = self.href(lock.root!)
                return lock.element
            }
        )
    }

    // MARK: - Contents

    private func get(_ request: WebDAVRequest, path: String) throws -> WebDAVResponse {
        guard self.exists(path) else { throw Failure(.notFound) }
        guard !self.isDirectory(path) else { throw Failure(.methodNotAllowed) }
        let attributes = try self.attributes(path)
        var response = WebDAVResponse(
            status: .ok,
            headers: [
                "ETag": try self.etag(path),
                "Last-Modified": Self.timestamp(attributes.modified).httpDate,
                "Accept-Ranges": "bytes",
                "Content-Type": "application/octet-stream",
            ]
        )
        if request.method == .HEAD {
            response.headers.add(name: "Content-Length", value: "\(attributes.size)")
            return response
        }
        let data = try Data(contentsOf: self.url(path))
        // Only ranges with a start and an optional end are supported; others are ignored, which is allowed.
        if let range = request.headers.first(name: "Range"), range.hasPrefix("bytes="), !range.contains(",") {
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            if bounds.count == 2, let start = bounds[0] {
                let end = min(bounds[1] ?? data.count - 1, data.count - 1)
                guard start <= end else {
                    response.status = .rangeNotSatisfiable
                    response.headers.replaceOrAdd(name: "Content-Range", value: "bytes */\(data.count)")
                    return response
                }
                response.status = .partialContent
                response.headers.add(name: "Content-Range", value: "bytes \(start)-\(end)/\(data.count)")
                response.body = ByteBuffer(bytes: data[start...end])
                return response
            }
        }
        response.body = ByteBuffer(bytes: data)
        return response
    }

    private func put(_ request: WebDAVRequest, path: String, state: State) throws -> WebDAVResponse {
        guard !self.isDirectory(path) else { throw Failure(.methodNotAllowed) }
        // RFC 9110: a server must not treat a partial upload as the whole file.
        guard !request.headers.contains(name: "Content-Range") else { throw Failure(.badRequest) }
        try self.requireParent(of: path)
        try self.checkLocks(request, path: path, recursive: false, state: state)
        let isNew = !self.exists(path)
        try Data(request.body?.readableBytesView ?? ByteBufferView()).write(to: self.url(path), options: .atomic)
        return WebDAVResponse(status: isNew ? .created : .noContent, headers: ["ETag": try self.etag(path)])
    }

    private func remove(_ path: String, state: inout State) throws {
        try FileManager.default.removeItem(at: self.url(path))
        state.locks.removeAll { $0.root == path || Self.isInside($0.root!, path) }
        state.properties = state.properties.filter { $0.key != path && !Self.isInside($0.key, path) }
    }

    private func copyOrMove(_ request: WebDAVRequest, path: String, state: inout State) throws -> WebDAVResponse {
        guard let reference = request.destination else { throw Failure(.badRequest) }
        if reference.contains("://"), let host = request.headers.first(name: "Host"),
            URL(string: reference).map({ url in url.host.map { $0 + (url.port.map { ":\($0)" } ?? "") } }) != host
        {
            throw Failure(.badGateway)
        }
        let destination = try self.resourcePath(reference)
        let isMove = request.method == .MOVE
        guard self.exists(path) else { throw Failure(.notFound) }
        guard destination != path, !Self.isInside(destination, path), !Self.isInside(path, destination) else {
            throw Failure(.forbidden)
        }
        try self.requireParent(of: destination)
        let replaces = self.exists(destination)
        guard !replaces || request.overwrite else { throw Failure(.preconditionFailed) }
        try self.checkLocks(request, path: destination, recursive: true, state: state)
        if isMove { try self.checkLocks(request, path: path, recursive: true, state: state) }

        if replaces { try self.remove(destination, state: &state) }
        let copied = state.properties.filter { $0.key == path || Self.isInside($0.key, path) }
        if isMove {
            try FileManager.default.moveItem(at: self.url(path), to: self.url(destination))
            // Locks stay behind with the old URL, which no longer exists.
            state.locks.removeAll { $0.root == path || Self.isInside($0.root!, path) }
            for key in copied.keys { state.properties[key] = nil }
        } else if request.depth == .zero, self.isDirectory(path) {
            try FileManager.default.createDirectory(at: self.url(destination), withIntermediateDirectories: false)
        } else {
            try FileManager.default.copyItem(at: self.url(path), to: self.url(destination))
        }
        for (key, value) in copied { state.properties[destination + key.dropFirst(path.count)] = value }
        return WebDAVResponse(status: replaces ? .noContent : .created)
    }

    // MARK: - Properties

    private static let liveNames = [
        "resourcetype", "displayname", "getcontentlength", "getcontenttype", "getetag", "getlastmodified",
        "creationdate", "supportedlock", "lockdiscovery",
    ].map(WebDAVName.dav)

    private func href(_ path: String) -> String {
        WebDAVPath.encode(path) + (path != "/" && self.isDirectory(path) ? "/" : "")
    }

    private func liveProperties(_ path: String, state: State) throws -> [WebDAVXMLElement] {
        let isDirectory = self.isDirectory(path)
        let attributes = try self.attributes(path)
        var values = [
            WebDAVXMLElement(.dav("resourcetype"), elements: isDirectory ? [WebDAVXMLElement(.dav("collection"))] : []),
            WebDAVXMLElement(.dav("displayname"), text: String(path.split(separator: "/").last ?? "")),
            WebDAVXMLElement(.dav("getetag"), text: try self.etag(path)),
            WebDAVXMLElement(.dav("getlastmodified"), text: Self.timestamp(attributes.modified).httpDate),
            WebDAVXMLElement(.dav("creationdate"), text: Self.timestamp(attributes.created).internetDate),
            WebDAVXMLElement(
                .dav("supportedlock"),
                elements: [WebDAVLockScope.exclusive, .shared].map {
                    WebDAVXMLElement(.dav("lockentry"), elements: WebDAVLockInfo(scope: $0).element.childElements)
                }
            ),
            self.lockDiscovery(state.locks.filter { Self.covers($0, path) }),
        ]
        if !isDirectory {
            values.append(WebDAVXMLElement(.dav("getcontentlength"), text: "\(attributes.size)"))
            values.append(WebDAVXMLElement(.dav("getcontenttype"), text: "application/octet-stream"))
        }
        return values
    }

    private func propfind(_ request: WebDAVRequest, path: String, state: State) throws -> WebDAVResponse {
        guard self.exists(path) else { throw Failure(.notFound) }
        let query = try request.propfind()
        var paths = [path]
        if self.isDirectory(path) {
            switch request.depth {
            case .zero: ()
            case .one:
                paths += try FileManager.default.contentsOfDirectory(atPath: self.url(path).path).sorted()
                    .map { path == "/" ? "/\($0)" : "\(path)/\($0)" }
            case .infinity, nil: throw try Failure(.forbidden, condition: "propfind-finite-depth")
            }
        }
        // Dangling symbolic links are listed by the directory but do not exist.
        return try WebDAVResponse(
            WebDAVMultistatus(
                responses: paths.filter(self.exists).map { path in
                    let all = try self.liveProperties(path, state: state) + (state.properties[path] ?? [:]).values
                    var found: [WebDAVXMLElement]
                    var missing: [WebDAVXMLElement] = []
                    switch query {
                    case .all: found = all
                    case .propertyNames: found = all.map { WebDAVXMLElement($0.name) }
                    case .properties(let names):
                        found = all.filter { names.contains($0.name) }
                        missing = names.filter { name in !all.contains { $0.name == name } }.map {
                            WebDAVXMLElement($0)
                        }
                    }
                    var statuses: [WebDAVMultistatus.PropertyStatus] = []
                    if !found.isEmpty || missing.isEmpty { statuses.append(.init(status: .ok, properties: found)) }
                    if !missing.isEmpty { statuses.append(.init(status: .notFound, properties: missing)) }
                    return .init(href: self.href(path), propertyStatuses: statuses)
                }
            )
        )
    }

    private func proppatch(_ request: WebDAVRequest, path: String, state: inout State) throws -> WebDAVResponse {
        guard self.exists(path) else { throw Failure(.notFound) }
        try self.checkLocks(request, path: path, recursive: false, state: state)
        let instructions = try request.propertyUpdate().instructions
        let refused = instructions.filter { Self.liveNames.contains($0.name) }
        var statuses: [WebDAVMultistatus.PropertyStatus] = []
        if refused.isEmpty {
            for instruction in instructions {
                switch instruction {
                case .set(let element): state.properties[path, default: [:]][element.name] = element
                case .remove(let name): state.properties[path]?[name] = nil
                }
            }
            statuses = [.init(status: .ok, properties: instructions.map { WebDAVXMLElement($0.name) })]
        } else {
            let others = instructions.filter { !Self.liveNames.contains($0.name) }
            statuses = [.init(status: .forbidden, properties: refused.map { WebDAVXMLElement($0.name) })]
            if !others.isEmpty {
                statuses.append(.init(status: .failedDependency, properties: others.map { WebDAVXMLElement($0.name) }))
            }
        }
        return try WebDAVResponse(
            WebDAVMultistatus(responses: [.init(href: self.href(path), propertyStatuses: statuses)])
        )
    }
}

/// Connects a ``FileStore`` to a channel.
final class FileStoreHandler: ChannelInboundHandler {
    typealias InboundIn = WebDAVRequest
    typealias OutboundOut = WebDAVResponse

    private let store: FileStore

    init(store: FileStore) {
        self.store = store
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // This blocks the event loop on file I/O, which a real server must not do.
        context.writeAndFlush(self.wrapOutboundOut(self.store.respond(to: self.unwrapInboundIn(data))), promise: nil)
    }
}
