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

import NIOHTTP1

/// The body of a `207 Multi-Status` response.
public struct WebDAVMultistatus: Hashable, Sendable {
    /// Properties that share a status (`DAV:propstat`).
    public struct PropertyStatus: Hashable, Sendable {
        public var status: HTTPResponseStatus
        public var properties: [WebDAVXMLElement]

        public init(status: HTTPResponseStatus, properties: [WebDAVXMLElement]) {
            self.status = status
            self.properties = properties
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.status.code == rhs.status.code && lhs.properties == rhs.properties
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(self.status.code)
            hasher.combine(self.properties)
        }
    }

    /// The outcome for one resource (`DAV:response`).
    public struct Response: Hashable, Sendable {
        /// The resource's URL or absolute path, percent-encoded as the server sent it.
        public var href: String
        /// The status of the operation, if it applies to the resource as a whole.
        public var status: HTTPResponseStatus?
        /// The status of each property, for `PROPFIND` and `PROPPATCH`.
        public var propertyStatuses: [PropertyStatus]
        public var responseDescription: String?

        public init(
            href: String,
            status: HTTPResponseStatus? = nil,
            propertyStatuses: [PropertyStatus] = [],
            responseDescription: String? = nil
        ) {
            self.href = href
            self.status = status
            self.propertyStatuses = propertyStatuses
            self.responseDescription = responseDescription
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.href == rhs.href && lhs.status?.code == rhs.status?.code
                && lhs.propertyStatuses == rhs.propertyStatuses && lhs.responseDescription == rhs.responseDescription
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(self.href)
            hasher.combine(self.status?.code)
            hasher.combine(self.propertyStatuses)
        }

        /// Whether the status and all property statuses are 2xx.
        public var isSuccess: Bool {
            let statuses = self.propertyStatuses.map(\.status) + (self.status.map { [$0] } ?? [])
            return statuses.allSatisfy { (200..<300).contains($0.code) }
        }

        /// The properties that were returned successfully.
        public var properties: [WebDAVXMLElement] {
            self.propertyStatuses.filter { (200..<300).contains($0.status.code) }.flatMap(\.properties)
        }

        /// A property that was returned successfully.
        public subscript(_ name: WebDAVName) -> WebDAVXMLElement? {
            for propertyStatus in self.propertyStatuses where (200..<300).contains(propertyStatus.status.code) {
                if let property = propertyStatus.properties.first(where: { $0.name == name }) { return property }
            }
            return nil
        }
    }

    public var responses: [Response]

    public init(responses: [Response]) {
        self.responses = responses
    }

    public init(_ element: WebDAVXMLElement) throws {
        guard element.name == .dav("multistatus") else {
            throw NIOWebDAVError.invalidMessage("expected DAV:multistatus, got \(element.name)")
        }
        self.responses = try element.all(.dav("response")).flatMap { response -> [Response] in
            let hrefs = response.all(.dav("href")).map(\.trimmedText).filter { !$0.isEmpty }
            guard !hrefs.isEmpty else { throw NIOWebDAVError.invalidMessage("DAV:response without DAV:href") }
            let status = try response.first(.dav("status")).map(Self.parseStatus)
            let propertyStatuses = try response.all(.dav("propstat")).map { propstat -> PropertyStatus in
                guard let status = propstat.first(.dav("status")) else {
                    throw NIOWebDAVError.invalidMessage("DAV:propstat without DAV:status")
                }
                return PropertyStatus(
                    status: try Self.parseStatus(status),
                    properties: propstat.first(.dav("prop"))?.childElements ?? []
                )
            }
            let description = response.first(.dav("responsedescription"))?.trimmedText
            // One response can report the same status for several resources.
            return hrefs.map {
                Response(
                    href: $0,
                    status: status,
                    propertyStatuses: propertyStatuses,
                    responseDescription: description
                )
            }
        }
    }

    public var element: WebDAVXMLElement {
        WebDAVXMLElement(
            .dav("multistatus"),
            elements: self.responses.map { response in
                var elements = [WebDAVXMLElement(.dav("href"), text: response.href)]
                if let status = response.status { elements.append(Self.statusElement(status)) }
                elements += response.propertyStatuses.map {
                    WebDAVXMLElement(
                        .dav("propstat"),
                        elements: [
                            WebDAVXMLElement(.dav("prop"), elements: $0.properties), Self.statusElement($0.status),
                        ]
                    )
                }
                if let description = response.responseDescription {
                    elements.append(WebDAVXMLElement(.dav("responsedescription"), text: description))
                }
                return WebDAVXMLElement(.dav("response"), elements: elements)
            }
        )
    }

    private static func statusElement(_ status: HTTPResponseStatus) -> WebDAVXMLElement {
        WebDAVXMLElement(.dav("status"), text: "HTTP/1.1 \(status.code) \(status.reasonPhrase)")
    }

    /// Parse a status line such as `HTTP/1.1 200 OK`.
    private static func parseStatus(_ element: WebDAVXMLElement) throws -> HTTPResponseStatus {
        let text = element.trimmedText
        let parts = text.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]), (100..<1000).contains(code)
        else { throw NIOWebDAVError.invalidMessage("invalid DAV:status \(text.debugDescription)") }
        return HTTPResponseStatus(statusCode: code, reasonPhrase: parts.count > 2 ? String(parts[2]) : "")
    }
}

// MARK: - Live properties of RFC 4918 and RFC 4331

extension WebDAVMultistatus.Response {
    /// Whether the resource is a collection (a directory).
    public var isCollection: Bool { self[.dav("resourcetype")]?.first(.dav("collection")) != nil }

    /// The size in bytes (`getcontentlength`).
    public var contentLength: UInt64? { self.value("getcontentlength").flatMap { UInt64($0) } }

    /// The media type (`getcontenttype`).
    public var contentType: String? { self.value("getcontenttype") }

    /// The entity tag including its quotes (`getetag`).
    public var etag: String? { self.value("getetag") }

    /// The modification time (`getlastmodified`).
    public var lastModified: WebDAVTimestamp? {
        self.value("getlastmodified").flatMap { WebDAVTimestamp(httpDate: $0) ?? WebDAVTimestamp(internetDate: $0) }
    }

    /// The creation time (`creationdate`).
    public var creationDate: WebDAVTimestamp? {
        self.value("creationdate").flatMap { WebDAVTimestamp(internetDate: $0) ?? WebDAVTimestamp(httpDate: $0) }
    }

    /// The name to show to users (`displayname`). It need not match the last path component.
    public var displayName: String? { self.value("displayname") }

    /// The locks on the resource (`lockdiscovery`).
    public var locks: [WebDAVLock] {
        self[.dav("lockdiscovery")]?.all(.dav("activelock")).compactMap { WebDAVLock($0) } ?? []
    }

    /// The text of a `DAV:` property, or `nil` if it is missing or empty.
    private func value(_ name: String) -> String? {
        self[.dav(name)].map(\.trimmedText).flatMap { $0.isEmpty ? nil : $0 }
    }
}
