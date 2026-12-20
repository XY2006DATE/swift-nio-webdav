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

/// The value of a `Depth` header.
public enum WebDAVDepth: String, Hashable, Sendable {
    /// Only the resource itself.
    case zero = "0"
    /// The resource and its direct members.
    case one = "1"
    /// The resource and all its descendants. Servers may refuse this for `PROPFIND`.
    case infinity = "infinity"
}

/// How long a lock lasts, as in the `Timeout` header and the `DAV:timeout` element.
public enum WebDAVTimeout: Hashable, Sendable, CustomStringConvertible {
    case infinite
    case seconds(UInt32)

    /// Parse a `Timeout` header. If it is a list, the first value that is understood is used.
    public init?(_ text: String) {
        for item in text.split(separator: ",") {
            let value = item.trimmingXMLWhitespace().lowercased()
            if value == "infinite" {
                self = .infinite
                return
            }
            if value.hasPrefix("second-"), let seconds = UInt64(value.dropFirst(7)) {
                self = .seconds(UInt32(clamping: seconds))
                return
            }
        }
        return nil
    }

    public var description: String {
        switch self {
        case .infinite: return "Infinite"
        case .seconds(let seconds): return "Second-\(seconds)"
        }
    }
}

/// Whether a lock can be shared.
public enum WebDAVLockScope: String, Hashable, Sendable {
    case exclusive
    case shared
}

/// The body of a `LOCK` request (`DAV:lockinfo`). Only write locks exist.
public struct WebDAVLockInfo: Hashable, Sendable {
    public var scope: WebDAVLockScope
    /// The `DAV:owner` element, which describes who holds the lock.
    public var owner: WebDAVXMLElement?

    public init(scope: WebDAVLockScope = .exclusive, owner: String? = nil) {
        self.scope = scope
        self.owner = owner.map { WebDAVXMLElement(.dav("owner"), text: $0) }
    }

    public init(_ element: WebDAVXMLElement) throws {
        guard element.name == .dav("lockinfo"),
            let scopeName = element.first(.dav("lockscope"))?.childElements.first?.name, scopeName.namespace == "DAV:",
            let scope = WebDAVLockScope(rawValue: scopeName.localName),
            element.first(.dav("locktype"))?.first(.dav("write")) != nil
        else { throw NIOWebDAVError.invalidMessage("invalid DAV:lockinfo") }
        self.scope = scope
        self.owner = element.first(.dav("owner"))
    }

    public var element: WebDAVXMLElement {
        var elements = [
            WebDAVXMLElement(.dav("lockscope"), elements: [WebDAVXMLElement(.dav(self.scope.rawValue))]),
            WebDAVXMLElement(.dav("locktype"), elements: [WebDAVXMLElement(.dav("write"))]),
        ]
        if let owner = self.owner { elements.append(owner) }
        return WebDAVXMLElement(.dav("lockinfo"), elements: elements)
    }
}

/// An active lock (`DAV:activelock`).
public struct WebDAVLock: Hashable, Sendable {
    /// The lock token, a URI such as `opaquelocktoken:...` or `urn:uuid:...`.
    public var token: String
    /// The path or URL of the locked resource, percent-encoded. Servers older than RFC 4918 do not send it.
    public var root: String?
    public var scope: WebDAVLockScope
    public var depth: WebDAVDepth
    public var timeout: WebDAVTimeout?
    public var owner: WebDAVXMLElement?

    public init(
        token: String,
        root: String?,
        scope: WebDAVLockScope = .exclusive,
        depth: WebDAVDepth = .infinity,
        timeout: WebDAVTimeout? = nil,
        owner: WebDAVXMLElement? = nil
    ) {
        self.token = token
        self.root = root
        self.scope = scope
        self.depth = depth
        self.timeout = timeout
        self.owner = owner
    }

    /// Parse a `DAV:activelock` element. Returns `nil` if it has no lock token, which servers may
    /// omit for locks held by others.
    public init?(_ element: WebDAVXMLElement) {
        guard element.name == .dav("activelock"),
            let token = element.first(.dav("locktoken"))?.first(.dav("href"))?.trimmedText, !token.isEmpty
        else { return nil }
        self.token = token
        self.root = element.first(.dav("lockroot"))?.first(.dav("href"))?.trimmedText
        self.scope = element.first(.dav("lockscope"))?.first(.dav("shared")) == nil ? .exclusive : .shared
        self.depth = (element.first(.dav("depth"))?.trimmedText.lowercased()).flatMap(WebDAVDepth.init) ?? .infinity
        self.timeout = (element.first(.dav("timeout"))?.trimmedText).flatMap { WebDAVTimeout($0) }
        self.owner = element.first(.dav("owner"))
    }

    public var element: WebDAVXMLElement {
        var elements = WebDAVLockInfo(scope: self.scope).element.childElements
        elements.append(WebDAVXMLElement(.dav("depth"), text: self.depth.rawValue))
        if let owner = self.owner { elements.append(owner) }
        if let timeout = self.timeout {
            elements.append(WebDAVXMLElement(.dav("timeout"), text: timeout.description))
        }
        elements.append(
            WebDAVXMLElement(.dav("locktoken"), elements: [WebDAVXMLElement(.dav("href"), text: self.token)])
        )
        if let root = self.root {
            elements.append(WebDAVXMLElement(.dav("lockroot"), elements: [WebDAVXMLElement(.dav("href"), text: root)]))
        }
        return WebDAVXMLElement(.dav("activelock"), elements: elements)
    }

    /// The locks in a `DAV:prop` element with a `DAV:lockdiscovery` property, the body of a `LOCK` response.
    public static func locks(inPropertiesOf element: WebDAVXMLElement) -> [WebDAVLock] {
        element.first(.dav("lockdiscovery"))?.all(.dav("activelock")).compactMap { WebDAVLock($0) } ?? []
    }
}

/// The body of a `PROPFIND` request.
public enum WebDAVPropfind: Hashable, Sendable {
    /// The names of all properties, without values.
    case propertyNames
    /// All dead properties and the live properties of RFC 4918, plus those in `include`.
    case all(include: [WebDAVName] = [])
    /// The named properties.
    case properties([WebDAVName])

    public init(_ element: WebDAVXMLElement) throws {
        guard element.name == .dav("propfind") else {
            throw NIOWebDAVError.invalidMessage("expected DAV:propfind, got \(element.name)")
        }
        let names = element.first(.dav("prop"))?.childElements.map(\.name)
        let all = element.first(.dav("allprop")) != nil
        let propertyNames = element.first(.dav("propname")) != nil
        switch (names, all, propertyNames) {
        case (let names?, false, false): self = .properties(names)
        case (nil, true, false):
            self = .all(include: element.first(.dav("include"))?.childElements.map(\.name) ?? [])
        case (nil, false, true): self = .propertyNames
        default: throw NIOWebDAVError.invalidMessage("invalid DAV:propfind")
        }
    }

    public var element: WebDAVXMLElement {
        var elements: [WebDAVXMLElement]
        switch self {
        case .propertyNames:
            elements = [WebDAVXMLElement(.dav("propname"))]
        case .all(let include):
            elements = [WebDAVXMLElement(.dav("allprop"))]
            if !include.isEmpty {
                elements.append(WebDAVXMLElement(.dav("include"), elements: include.map { WebDAVXMLElement($0) }))
            }
        case .properties(let names):
            elements = [WebDAVXMLElement(.dav("prop"), elements: names.map { WebDAVXMLElement($0) })]
        }
        return WebDAVXMLElement(.dav("propfind"), elements: elements)
    }
}

/// The body of a `PROPPATCH` request: changes that are applied in order, all or none.
public struct WebDAVPropertyUpdate: Hashable, Sendable {
    public enum Instruction: Hashable, Sendable {
        /// Set a property. The element's name is the property's name and its content is the value.
        case set(WebDAVXMLElement)
        case remove(WebDAVName)

        /// The property that is changed.
        public var name: WebDAVName {
            switch self {
            case .set(let element): return element.name
            case .remove(let name): return name
            }
        }
    }

    public var instructions: [Instruction]

    public init(_ instructions: [Instruction]) {
        self.instructions = instructions
    }

    public init(_ element: WebDAVXMLElement) throws {
        guard element.name == .dav("propertyupdate") else {
            throw NIOWebDAVError.invalidMessage("expected DAV:propertyupdate, got \(element.name)")
        }
        self.instructions = element.childElements.flatMap { child -> [Instruction] in
            let properties = child.first(.dav("prop"))?.childElements ?? []
            switch child.name {
            case .dav("set"): return properties.map { .set($0) }
            case .dav("remove"): return properties.map { .remove($0.name) }
            default: return []
            }
        }
        guard !self.instructions.isEmpty else {
            throw NIOWebDAVError.invalidMessage("empty DAV:propertyupdate")
        }
    }

    public var element: WebDAVXMLElement {
        WebDAVXMLElement(
            .dav("propertyupdate"),
            elements: self.instructions.map { instruction in
                let (name, property): (String, WebDAVXMLElement)
                switch instruction {
                case .set(let element): (name, property) = ("set", element)
                case .remove(let removed): (name, property) = ("remove", WebDAVXMLElement(removed))
                }
                return WebDAVXMLElement(
                    .dav(name),
                    elements: [WebDAVXMLElement(.dav("prop"), elements: [property])]
                )
            }
        )
    }
}

/// An `If` header (RFC 4918 section 10.4).
///
/// The header is true if any of its lists is true; a list is true if all its conditions are.
/// Lock tokens that appear in it count as submitted, which is how a client proves it knows about a lock.
public struct WebDAVIfHeader: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case token(String)
        /// An entity tag, including its quotes.
        case etag(String)
    }

    public struct Condition: Hashable, Sendable {
        public var state: State
        public var isNegated: Bool

        public init(_ state: State, isNegated: Bool = false) {
            self.state = state
            self.isNegated = isNegated
        }
    }

    public struct List: Hashable, Sendable {
        /// The path or URL that the list applies to, percent-encoded. `nil` means the request's resource.
        public var resource: String?
        public var conditions: [Condition]

        public init(resource: String? = nil, conditions: [Condition]) {
            self.resource = resource
            self.conditions = conditions
        }
    }

    public var lists: [List]

    public init(lists: [List]) {
        self.lists = lists
    }

    /// A header that submits the tokens of the given locks.
    public init(locks: [WebDAVLock]) {
        // Tagged and untagged lists cannot be mixed.
        let tagged = locks.allSatisfy { $0.root != nil }
        self.lists = locks.map { lock in
            List(
                resource: tagged ? lock.root.map { WebDAVPath.path(ofReference: $0) } : nil,
                conditions: [Condition(.token(lock.token))]
            )
        }
    }

    public init(parsing text: String) throws {
        let failure = NIOWebDAVError.invalidMessage("invalid If header")
        var rest = Substring(text)
        func skipSpace() { rest = rest.drop { $0 == " " || $0 == "\t" } }
        func delimited(_ open: Character, _ close: Character) throws -> String? {
            guard rest.first == open else { return nil }
            guard let end = rest.dropFirst().firstIndex(of: close) else { throw failure }
            defer { rest = rest[rest.index(after: end)...] }
            return String(rest[rest.index(after: rest.startIndex)..<end])
        }

        self.lists = []
        var resource: String?
        skipSpace()
        while !rest.isEmpty {
            if let tag = try delimited("<", ">") {
                guard self.lists.isEmpty || resource != nil else { throw failure }
                resource = tag
                skipSpace()
            }
            guard rest.first == "(" else { throw failure }
            rest.removeFirst()
            var conditions: [Condition] = []
            while true {
                skipSpace()
                if rest.first == ")" {
                    rest.removeFirst()
                    break
                }
                var isNegated = false
                if rest.prefix(3).lowercased() == "not" {
                    isNegated = true
                    rest = rest.dropFirst(3)
                    skipSpace()
                }
                if let token = try delimited("<", ">") {
                    conditions.append(Condition(.token(token), isNegated: isNegated))
                } else if let etag = try delimited("[", "]") {
                    conditions.append(Condition(.etag(etag), isNegated: isNegated))
                } else {
                    throw failure
                }
            }
            guard !conditions.isEmpty else { throw failure }
            self.lists.append(List(resource: resource, conditions: conditions))
            skipSpace()
        }
        guard !self.lists.isEmpty else { throw failure }
    }

    /// All lock tokens submitted by this header.
    public var tokens: [String] {
        self.lists.flatMap(\.conditions).compactMap {
            if case .token(let token) = $0.state { return token } else { return nil }
        }
    }

    /// The header's value.
    public var value: String {
        self.lists.map { list in
            let conditions = list.conditions.map { condition -> String in
                let prefix = condition.isNegated ? "Not " : ""
                switch condition.state {
                case .token(let token): return "\(prefix)<\(token)>"
                case .etag(let etag): return "\(prefix)[\(etag)]"
                }
            }
            return (list.resource.map { "<\($0)> " } ?? "") + "(\(conditions.joined(separator: " ")))"
        }.joined(separator: " ")
    }
}
