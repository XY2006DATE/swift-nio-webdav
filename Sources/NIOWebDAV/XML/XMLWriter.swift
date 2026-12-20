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

/// Serializes ``WebDAVXMLElement``s, choosing namespace prefixes.
struct XMLWriter {
    private(set) var output = ""
    private var prefixCount = 0

    mutating func writeDocument(_ root: WebDAVXMLElement) throws {
        self.output = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        try self.write(root, scope: [XMLSyntax.xmlNamespace: "xml"])
    }

    /// - parameter scope: The prefixes declared by ancestors, by namespace.
    private mutating func write(_ element: WebDAVXMLElement, scope: [String: String]) throws {
        var scope = scope
        var declarations = ""

        let name = try self.qualify(element.name, scope: &scope, declarations: &declarations)
        var attributes = ""
        // Sorted so that the output is deterministic.
        for (key, value) in element.attributes.sorted(by: { $0.key.description < $1.key.description }) {
            attributes += " \(try self.qualify(key, scope: &scope, declarations: &declarations))=\""
            attributes += try Self.escape(value, inAttribute: true) + "\""
        }

        self.output += "<\(name)\(declarations)\(attributes)"
        if element.children.isEmpty {
            self.output += "/>"
            return
        }
        self.output += ">"
        for child in element.children {
            switch child {
            case .text(let text): self.output += try Self.escape(text, inAttribute: false)
            case .element(let element): try self.write(element, scope: scope)
            }
        }
        self.output += "</\(name)>"
    }

    private mutating func qualify(
        _ name: WebDAVName,
        scope: inout [String: String],
        declarations: inout String
    ) throws -> String {
        guard XMLSyntax.isNCName(name.localName) else {
            throw NIOWebDAVError.invalidXML("invalid name \(name.localName.debugDescription)")
        }
        // A default namespace is never declared, so unprefixed names have no namespace.
        if name.namespace.isEmpty { return name.localName }
        if let prefix = scope[name.namespace] { return "\(prefix):\(name.localName)" }
        guard name.namespace != XMLSyntax.xmlnsNamespace else {
            throw NIOWebDAVError.invalidXML("the xmlns namespace is reserved")
        }

        let prefix: String
        if name.namespace == "DAV:" {
            prefix = "D"
        } else {
            prefix = "ns\(self.prefixCount)"
            self.prefixCount += 1
        }
        scope[name.namespace] = prefix
        declarations += " xmlns:\(prefix)=\"\(try Self.escape(name.namespace, inAttribute: true))\""
        return "\(prefix):\(name.localName)"
    }

    private static func escape(_ text: String, inAttribute: Bool) throws -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"" where inAttribute: result += "&quot;"
            // Parsers normalize these, so they only survive as references.
            case "\r": result += "&#13;"
            case "\n" where inAttribute: result += "&#10;"
            case "\t" where inAttribute: result += "&#9;"
            default:
                guard XMLSyntax.isCharacter(scalar) else {
                    throw NIOWebDAVError.invalidXML("character U+\(String(scalar.value, radix: 16)) is not allowed")
                }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
