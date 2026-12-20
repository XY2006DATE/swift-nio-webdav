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

import Crypto
import NIOConcurrencyHelpers
import NIOHTTP1

/// A challenge from a `WWW-Authenticate` header.
struct AuthenticationChallenge: Equatable {
    /// In lower case.
    var scheme: String
    /// Keys are in lower case.
    var parameters: [String: String]

    /// Parse a `WWW-Authenticate` value, which can contain several challenges separated by commas.
    static func parse(_ text: String) -> [AuthenticationChallenge] {
        var challenges: [AuthenticationChallenge] = []
        var rest = Substring(text)
        func token() -> String {
            let token = rest.prefix { !" \t,=\"".contains($0) }
            rest = rest.dropFirst(token.count)
            return String(token)
        }
        func skipSpace() { rest = rest.drop { $0 == " " || $0 == "\t" } }

        while true {
            rest = rest.drop { " \t,".contains($0) }
            if rest.isEmpty { return challenges }
            let name = token()
            skipSpace()
            guard !name.isEmpty else { return challenges }  // Malformed; keep what was understood.
            guard rest.first == "=" else {
                challenges.append(AuthenticationChallenge(scheme: name.lowercased(), parameters: [:]))
                continue
            }
            rest = rest.drop { $0 == "=" }
            skipSpace()
            var value = ""
            if rest.first == "\"" {
                rest.removeFirst()
                while let character = rest.popFirst(), character != "\"" {
                    value.append(character == "\\" ? rest.popFirst() ?? "\\" : character)
                }
            } else {
                // Unquoted base64 values can end in "=".
                let token = rest.prefix { !" \t,".contains($0) }
                rest = rest.dropFirst(token.count)
                value = String(token)
            }
            if !challenges.isEmpty { challenges[challenges.count - 1].parameters[name.lowercased()] = value }
        }
    }
}

/// Answers authentication challenges and remembers the answer, so that later requests are not challenged.
final class Authenticator: Sendable {
    private enum State {
        case unauthenticated
        case fixed(String)
        case digest(DigestAuthentication)
    }

    private let credentials: WebDAVClient.Credentials?
    private let state: NIOLockedValueBox<State>

    init(credentials: WebDAVClient.Credentials?) {
        self.credentials = credentials
        if case .bearer(let token) = credentials?.kind {
            self.state = NIOLockedValueBox(.fixed("Bearer \(token)"))
        } else {
            self.state = NIOLockedValueBox(.unauthenticated)
        }
    }

    /// Whether there is a password, but it is not known yet how the server wants it.
    var awaitsChallenge: Bool {
        guard case .password = self.credentials?.kind else { return false }
        return self.state.withLockedValue { if case .unauthenticated = $0 { return true } else { return false } }
    }

    /// The `Authorization` header for a request, if it is known how to authenticate.
    func authorization(method: HTTPMethod, uri: String) -> String? {
        self.state.withLockedValue { state in
            switch state {
            case .unauthenticated:
                return nil
            case .fixed(let value):
                return value
            case .digest(var digest):
                defer { state = .digest(digest) }
                return digest.authorization(method: method.rawValue, uri: uri)
            }
        }
    }

    /// Handle a `401` response.
    ///
    /// - parameters:
    ///     - sent: The `Authorization` header of the request.
    ///     - wasChallenged: Whether `sent` already answers a challenge to this same request.
    /// - returns: Whether the request should be sent again.
    func handleChallenge(_ headers: HTTPHeaders, sent: String?, wasChallenged: Bool) -> Bool {
        guard case .password(let username, let password) = self.credentials?.kind else { return false }
        // What was sent did not work, so do not send it again unasked.
        if sent != nil { self.state.withLockedValue { $0 = .unauthenticated } }
        let challenges = headers["WWW-Authenticate"].flatMap(AuthenticationChallenge.parse)

        for challenge in challenges where challenge.scheme == "digest" {
            guard let digest = DigestAuthentication(challenge, username: username, password: password) else { continue }
            // A nonce that worked before can expire, and servers do not all say `stale=true`. But if a nonce
            // is refused right after it was issued, the password is wrong.
            guard !wasChallenged || challenge.parameters["stale"]?.lowercased() == "true" else { return false }
            self.state.withLockedValue { $0 = .digest(digest) }
            return true
        }
        guard challenges.contains(where: { $0.scheme == "basic" }) else { return false }
        let basic = "Basic " + base64(Array("\(username):\(password)".utf8))
        guard sent != basic else { return false }
        self.state.withLockedValue { $0 = .fixed(basic) }
        return true
    }
}

/// HTTP Digest authentication (RFC 7616), with MD5 or SHA-256.
struct DigestAuthentication {
    private let username: String
    private let password: String
    private let realm: String
    private let nonce: String
    private let opaque: String?
    private let algorithm: String?
    private let usesSHA256: Bool
    private let isSession: Bool
    private let usesQOP: Bool
    private var count: UInt32 = 0
    /// Replaced only by tests.
    var makeClientNonce: @Sendable () -> String = {
        hex((0..<16).map { _ in UInt8.random(in: .min ... .max) })
    }

    /// Returns `nil` if the challenge needs something that is not supported.
    init?(_ challenge: AuthenticationChallenge, username: String, password: String) {
        guard let realm = challenge.parameters["realm"], let nonce = challenge.parameters["nonce"] else { return nil }
        let algorithm = challenge.parameters["algorithm"]
        switch algorithm?.uppercased() ?? "MD5" {
        case "MD5": (self.usesSHA256, self.isSession) = (false, false)
        case "MD5-SESS": (self.usesSHA256, self.isSession) = (false, true)
        case "SHA-256": (self.usesSHA256, self.isSession) = (true, false)
        case "SHA-256-SESS": (self.usesSHA256, self.isSession) = (true, true)
        default: return nil
        }
        if let qop = challenge.parameters["qop"] {
            let options = qop.split(whereSeparator: { $0 == "," || $0 == " " }).map { $0.lowercased() }
            guard options.contains("auth") else { return nil }
            self.usesQOP = true
        } else {
            self.usesQOP = false
        }
        self.username = username
        self.password = password
        self.realm = realm
        self.nonce = nonce
        self.opaque = challenge.parameters["opaque"]
        self.algorithm = algorithm
    }

    mutating func authorization(method: String, uri: String) -> String {
        self.count += 1
        let clientNonce = self.makeClientNonce()
        let digits = String(self.count, radix: 16)
        let count = String(repeating: "0", count: 8 - digits.count) + digits

        var secret = self.hash("\(self.username):\(self.realm):\(self.password)")
        if self.isSession { secret = self.hash("\(secret):\(self.nonce):\(clientNonce)") }
        let action = self.hash("\(method):\(uri)")
        let response =
            self.usesQOP
            ? self.hash("\(secret):\(self.nonce):\(count):\(clientNonce):auth:\(action)")
            : self.hash("\(secret):\(self.nonce):\(action)")

        var fields = [
            "username=\(Self.quote(self.username))", "realm=\(Self.quote(self.realm))",
            "nonce=\(Self.quote(self.nonce))", "uri=\(Self.quote(uri))", "response=\"\(response)\"",
        ]
        if let algorithm = self.algorithm { fields.append("algorithm=\(algorithm)") }
        if self.usesQOP { fields.append("qop=auth, nc=\(count)") }
        if self.usesQOP || self.isSession { fields.append("cnonce=\"\(clientNonce)\"") }
        if let opaque = self.opaque { fields.append("opaque=\(Self.quote(opaque))") }
        return "Digest " + fields.joined(separator: ", ")
    }

    private func hash(_ text: String) -> String {
        let bytes = Array(text.utf8)
        return self.usesSHA256 ? hex(SHA256.hash(data: bytes)) : hex(Insecure.MD5.hash(data: bytes))
    }

    private static func quote(_ text: String) -> String {
        "\"" + text.reduce(into: "") { $0 += $1 == "\"" || $1 == "\\" ? "\\\($1)" : String($1) } + "\""
    }
}

private func hex(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0xF)]] }, as: UTF8.self)
}

func base64(_ bytes: [UInt8]) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    var result: [UInt8] = []
    for start in stride(from: 0, to: bytes.count, by: 3) {
        let group = bytes[start..<min(start + 3, bytes.count)]
        let value = group.reduce(0) { $0 << 8 | UInt32($1) } << (8 * (3 - UInt32(group.count)))
        for position in 0..<4 {
            result.append(
                position <= group.count ? alphabet[Int(value >> (18 - 6 * UInt32(position)) & 0x3F)] : UInt8(ascii: "=")
            )
        }
    }
    return String(decoding: result, as: UTF8.self)
}
