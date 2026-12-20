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

/// An XML expanded name: a namespace and a local name. WebDAV property names are expanded names.
public struct WebDAVName: Hashable, Sendable, CustomStringConvertible {
    /// The namespace, or an empty string if there is none.
    public var namespace: String
    public var localName: String

    public init(namespace: String, localName: String) {
        self.namespace = namespace
        self.localName = localName
    }

    /// A name in the `DAV:` namespace.
    public static func dav(_ localName: String) -> WebDAVName {
        WebDAVName(namespace: "DAV:", localName: localName)
    }

    /// The name in Clark notation, e.g. `{DAV:}getetag`.
    public var description: String {
        self.namespace.isEmpty ? self.localName : "{\(self.namespace)}\(self.localName)"
    }
}

/// An XML element, the representation of WebDAV bodies and property values.
public struct WebDAVXMLElement: Hashable, Sendable {
    public enum Node: Hashable, Sendable {
        case element(WebDAVXMLElement)
        case text(String)
    }

    public var name: WebDAVName
    public var attributes: [WebDAVName: String]
    public var children: [Node]

    public init(_ name: WebDAVName, attributes: [WebDAVName: String] = [:], children: [Node] = []) {
        self.name = name
        self.attributes = attributes
        self.children = children
    }

    /// An element that contains only text.
    public init(_ name: WebDAVName, text: String) {
        self.init(name, children: text.isEmpty ? [] : [.text(text)])
    }

    /// An element that contains only elements.
    public init(_ name: WebDAVName, elements: [WebDAVXMLElement]) {
        self.init(name, children: elements.map { .element($0) })
    }

    /// Parse a UTF-8 XML document.
    ///
    /// Documents with a DTD are rejected, so external and recursive entities cannot be used against the parser.
    public init(parsing buffer: ByteBuffer) throws {
        var parser = XMLParser(bytes: Array(buffer.readableBytesView))
        self = try parser.parseDocument()
    }

    public var childElements: [WebDAVXMLElement] {
        self.children.compactMap {
            if case .element(let element) = $0 { return element } else { return nil }
        }
    }

    /// The text of this element and its descendants.
    public var text: String {
        self.children.reduce(into: "") { result, node in
            switch node {
            case .text(let text): result += text
            case .element(let element): result += element.text
            }
        }
    }

    /// ``text`` without leading and trailing white space.
    public var trimmedText: String { self.text.trimmingXMLWhitespace() }

    /// The first child element with the given name.
    public func first(_ name: WebDAVName) -> WebDAVXMLElement? {
        self.childElements.first { $0.name == name }
    }

    /// All child elements with the given name.
    public func all(_ name: WebDAVName) -> [WebDAVXMLElement] {
        self.childElements.filter { $0.name == name }
    }

    /// Serialize this element as a complete UTF-8 document.
    ///
    /// Throws ``NIOWebDAVError/ErrorType/invalidXML`` if a name or character cannot be represented in XML.
    public func serialized() throws -> ByteBuffer {
        var writer = XMLWriter()
        try writer.writeDocument(self)
        return ByteBuffer(string: writer.output)
    }
}

extension StringProtocol {
    func trimmingXMLWhitespace() -> String {
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        guard let start = self.firstIndex(where: { !isSpace($0) }), let end = self.lastIndex(where: { !isSpace($0) })
        else { return "" }
        return String(self[start...end])
    }
}

enum XMLSyntax {
    static let xmlNamespace = "http://www.w3.org/XML/1998/namespace"
    static let xmlnsNamespace = "http://www.w3.org/2000/xmlns/"

    /// Whether `name` is usable as an XML NCName. Characters beyond ASCII are accepted without checking them.
    static func isNCName(_ name: String) -> Bool {
        guard let first = name.utf8.first else { return false }
        let isStart: (UInt8) -> Bool = {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0)
                || $0 == UInt8(ascii: "_") || $0 >= 0x80
        }
        return isStart(first)
            && name.utf8.dropFirst().allSatisfy {
                isStart($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                    || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: ".")
            }
    }

    /// Whether a character is allowed in an XML 1.0 document.
    static func isCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: return true
        default: return false
        }
    }
}
