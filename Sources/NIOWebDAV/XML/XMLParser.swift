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

/// A small namespace-aware parser for the XML used by WebDAV.
///
/// It does not support DTDs, and so is not exposed to entity expansion or external entity attacks.
struct XMLParser {
    /// Parsing is recursive, so nesting has to be limited. Real documents are fewer than 10 deep.
    static let maximumDepth = 100

    private let bytes: [UInt8]
    private var index = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func parseDocument() throws -> WebDAVXMLElement {
        self.skip("\u{FEFF}")
        if self.lookingAt("<?xml") {
            let declaration = try self.read(until: "?>").lowercased()
            if let range = declaration.firstRange(ofASCII: "encoding") {
                let value = declaration[range...].split(whereSeparator: { $0 == "\"" || $0 == "'" }).dropFirst().first
                guard value == "utf-8" || value == "utf8" || value == "us-ascii" else {
                    throw NIOWebDAVError.invalidXML("unsupported encoding \(value ?? "")")
                }
            }
        }
        try self.skipMisc()
        guard self.lookingAt("<") else {
            throw NIOWebDAVError.invalidXML("expected an element at byte \(self.index)")
        }
        let root = try self.parseElement(scope: ["xml": XMLSyntax.xmlNamespace], depth: 1)
        try self.skipMisc()
        guard self.index == self.bytes.count else {
            throw NIOWebDAVError.invalidXML("unexpected content after the root element")
        }
        return root
    }

    /// - parameter scope: The namespaces declared by ancestors, by prefix. The default namespace has an empty prefix.
    private mutating func parseElement(scope: [String: String], depth: Int) throws -> WebDAVXMLElement {
        guard depth <= Self.maximumDepth else {
            throw NIOWebDAVError.invalidXML("elements are nested too deeply")
        }
        self.index += 1  // "<"
        let tag = self.readName()
        var scope = scope
        var attributes: [(name: String, value: String)] = []
        var isEmpty = false

        while true {
            let hadSpace = self.skipWhitespace()
            if self.skip("/>") {
                isEmpty = true
                break
            }
            if self.skip(">") { break }
            guard hadSpace else { throw self.syntaxError() }
            let name = self.readName()
            self.skipWhitespace()
            guard !name.isEmpty, self.skip("=") else { throw self.syntaxError() }
            self.skipWhitespace()
            let value = try self.readAttributeValue()

            if name == "xmlns" {
                scope[""] = value
            } else if name.hasPrefix("xmlns:") {
                guard !value.isEmpty else { throw NIOWebDAVError.invalidXML("empty namespace for \(name)") }
                scope[String(name.dropFirst(6))] = value
            } else {
                attributes.append((name, value))
            }
        }

        var element = WebDAVXMLElement(try Self.resolve(tag, scope: scope, isAttribute: false))
        for attribute in attributes {
            let name = try Self.resolve(attribute.name, scope: scope, isAttribute: true)
            guard element.attributes.updateValue(attribute.value, forKey: name) == nil else {
                throw NIOWebDAVError.invalidXML("duplicate attribute \(attribute.name)")
            }
        }
        if isEmpty { return element }

        var text = ""
        while true {
            guard self.index < self.bytes.count else {
                throw NIOWebDAVError.invalidXML("unexpected end of document in <\(tag)>")
            }
            if self.bytes[self.index] != UInt8(ascii: "<") {
                text += try self.readText(until: { $0 == UInt8(ascii: "<") })
            } else if self.lookingAt("<!--") {
                _ = try self.read(until: "-->")
            } else if self.lookingAt("<?") {
                _ = try self.read(until: "?>")
            } else if self.skip("<![CDATA[") {
                text += Self.normalizingLineEndings(try self.read(until: "]]>").dropLast(3))
            } else {
                if !text.isEmpty {
                    element.children.append(.text(text))
                    text = ""
                }
                if self.skip("</") {
                    let closing = self.readName()
                    self.skipWhitespace()
                    guard closing == tag, self.skip(">") else {
                        throw NIOWebDAVError.invalidXML("<\(tag)> is not closed correctly")
                    }
                    return element
                }
                element.children.append(.element(try self.parseElement(scope: scope, depth: depth + 1)))
            }
        }
    }

    private static func resolve(_ name: String, scope: [String: String], isAttribute: Bool) throws -> WebDAVName {
        let parts = name.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= 2, parts.allSatisfy(XMLSyntax.isNCName) else {
            throw NIOWebDAVError.invalidXML("invalid name \(name.debugDescription)")
        }
        if parts.count == 1 {
            // The default namespace does not apply to attributes.
            return WebDAVName(namespace: isAttribute ? "" : scope[""] ?? "", localName: name)
        }
        guard let namespace = scope[parts[0]] else {
            throw NIOWebDAVError.invalidXML("undeclared namespace prefix \(parts[0])")
        }
        return WebDAVName(namespace: namespace, localName: parts[1])
    }

    // MARK: - Tokens

    private func syntaxError() -> NIOWebDAVError {
        .invalidXML("syntax error at byte \(self.index)")
    }

    private func lookingAt(_ token: String) -> Bool {
        self.bytes[self.index...].starts(with: token.utf8)
    }

    @discardableResult
    private mutating func skip(_ token: String) -> Bool {
        guard self.lookingAt(token) else { return false }
        self.index += token.utf8.count
        return true
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x9 || byte == 0xA || byte == 0xD
    }

    @discardableResult
    private mutating func skipWhitespace() -> Bool {
        let start = self.index
        while self.index < self.bytes.count, Self.isWhitespace(self.bytes[self.index]) {
            self.index += 1
        }
        return self.index > start
    }

    /// Skip white space, comments and processing instructions outside the root element.
    private mutating func skipMisc() throws {
        while true {
            self.skipWhitespace()
            if self.lookingAt("<!--") {
                _ = try self.read(until: "-->")
            } else if self.lookingAt("<?") {
                _ = try self.read(until: "?>")
            } else if self.lookingAt("<!") {
                throw NIOWebDAVError.invalidXML("DTDs are not allowed")
            } else {
                return
            }
        }
    }

    /// Read up to and including `terminator`.
    private mutating func read(until terminator: String) throws -> String {
        let start = self.index
        while self.index < self.bytes.count {
            if self.lookingAt(terminator) {
                self.index += terminator.utf8.count
                return String(decoding: self.bytes[start..<self.index], as: UTF8.self)
            }
            self.index += 1
        }
        throw NIOWebDAVError.invalidXML("missing \(terminator)")
    }

    private mutating func readName() -> String {
        let start = self.index
        while self.index < self.bytes.count {
            let byte = self.bytes[self.index]
            if Self.isWhitespace(byte) || "/>=<\"'&".utf8.contains(byte) { break }
            self.index += 1
        }
        return String(decoding: self.bytes[start..<self.index], as: UTF8.self)
    }

    private mutating func readAttributeValue() throws -> String {
        guard self.index < self.bytes.count else { throw self.syntaxError() }
        let quote = self.bytes[self.index]
        guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { throw self.syntaxError() }
        self.index += 1
        let value = try self.readText(until: { $0 == quote || $0 == UInt8(ascii: "<") }, inAttribute: true)
        guard self.index < self.bytes.count, self.bytes[self.index] == quote else { throw self.syntaxError() }
        self.index += 1
        return value
    }

    /// Read character data, expanding references.
    private mutating func readText(until isEnd: (UInt8) -> Bool, inAttribute: Bool = false) throws -> String {
        var result = ""
        var start = self.index
        func literal(_ range: Range<Int>) -> String {
            let text = Self.normalizingLineEndings(String(decoding: self.bytes[range], as: UTF8.self))
            return inAttribute ? String(text.map { $0 == "\n" || $0 == "\t" ? " " : $0 }) : text
        }
        while self.index < self.bytes.count, !isEnd(self.bytes[self.index]) {
            guard self.bytes[self.index] == UInt8(ascii: "&") else {
                self.index += 1
                continue
            }
            result += literal(start..<self.index)
            guard let end = self.bytes[self.index...].prefix(12).firstIndex(of: UInt8(ascii: ";")) else {
                throw NIOWebDAVError.invalidXML("invalid reference at byte \(self.index)")
            }
            let name = String(decoding: self.bytes[self.index + 1..<end], as: UTF8.self)
            result.unicodeScalars.append(try Self.expandReference(name))
            self.index = end + 1
            start = self.index
        }
        return result + literal(start..<self.index)
    }

    private static func expandReference(_ name: String) throws -> Unicode.Scalar {
        switch name {
        case "lt": return "<"
        case "gt": return ">"
        case "amp": return "&"
        case "quot": return "\""
        case "apos": return "'"
        default:
            let value =
                name.hasPrefix("#x")
                ? UInt32(name.dropFirst(2), radix: 16)
                : name.hasPrefix("#") ? UInt32(name.dropFirst()) : nil
            guard let value, let scalar = Unicode.Scalar(value), XMLSyntax.isCharacter(scalar) else {
                throw NIOWebDAVError.invalidXML("unknown reference &\(name);")
            }
            return scalar
        }
    }

    private static func normalizingLineEndings(_ text: some StringProtocol) -> String {
        guard text.utf8.contains(0xD) else { return String(text) }
        return String(text.map { $0 == "\r\n" || $0 == "\r" ? "\n" : $0 })
    }
}

extension String {
    fileprivate func firstRange(ofASCII needle: String) -> String.Index? {
        self.indices.first { self[$0...].hasPrefix(needle) }
    }
}
