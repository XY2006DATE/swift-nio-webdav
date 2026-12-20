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

/// An error thrown by NIOWebDAV.
///
/// Like `NIOSSHError`, ``NIOWebDAVError`` is composed of an extensible ``NIOWebDAVError/type``, which
/// identifies the kind of error programmatically, and opaque diagnostic data used when logging.
///
/// ``NIOWebDAVError`` is deliberately not `Equatable`: compare the ``NIOWebDAVError/type`` instead.
public struct NIOWebDAVError: Error {
    /// The type of this error, used to identify the kind of error that has been thrown.
    public var type: ErrorType

    /// The response that caused this error, if the error was caused by a response from the server.
    public var response: WebDAVResponse?

    /// For ``ErrorType/multistatusFailure``, the resources that the operation failed on.
    public var failures: [WebDAVMultistatus.Response]

    private var diagnostics: String?

    internal init(
        type: ErrorType,
        response: WebDAVResponse? = nil,
        failures: [WebDAVMultistatus.Response] = [],
        diagnostics: String? = nil
    ) {
        self.type = type
        self.response = response
        self.failures = failures
        self.diagnostics = diagnostics
    }

    /// The HTTP status of ``response``.
    public var status: HTTPResponseStatus? { self.response?.status }

    /// The precondition or postcondition the server says was violated (RFC 4918 section 16), such as
    /// `DAV:lock-token-submitted`, if the response has a `DAV:error` body.
    public var condition: WebDAVName? {
        guard let body = self.response?.body, body.readableBytes > 0,
            let root = try? WebDAVXMLElement(parsing: body), root.name == .dav("error")
        else { return nil }
        return root.childElements.first?.name
    }
}

// MARK: - Error construction.

extension NIOWebDAVError {
    @inline(never)
    internal static func invalidXML(_ reason: String) -> NIOWebDAVError {
        NIOWebDAVError(type: .invalidXML, diagnostics: reason)
    }

    @inline(never)
    internal static func invalidMessage(_ reason: String) -> NIOWebDAVError {
        NIOWebDAVError(type: .invalidMessage, diagnostics: reason)
    }

    /// Construct an error for a path or URL that cannot be used.
    @inline(never)
    public static func invalidPath(_ path: String) -> NIOWebDAVError {
        NIOWebDAVError(type: .invalidPath, diagnostics: path)
    }

    /// Construct an error for a response whose status is not a success.
    @inline(never)
    public static func unsuccessfulStatus(_ response: WebDAVResponse) -> NIOWebDAVError {
        NIOWebDAVError(type: .unsuccessfulStatus, response: response)
    }

    /// Construct an error for an operation that failed on some resources.
    @inline(never)
    public static func multistatusFailure(
        _ response: WebDAVResponse,
        failures: [WebDAVMultistatus.Response]
    ) -> NIOWebDAVError {
        NIOWebDAVError(type: .multistatusFailure, response: response, failures: failures)
    }

    /// Construct an error for a response that breaks the protocol.
    @inline(never)
    public static func unexpectedResponse(_ response: WebDAVResponse?, reason: String) -> NIOWebDAVError {
        NIOWebDAVError(type: .unexpectedResponse, response: response, diagnostics: reason)
    }

    /// Construct an error for a body that exceeds a limit.
    @inline(never)
    public static func bodyTooLarge(limit: Int) -> NIOWebDAVError {
        NIOWebDAVError(type: .bodyTooLarge, diagnostics: "body exceeds \(limit) bytes")
    }

    /// Construct an error for an upload that did not match its declared length.
    @inline(never)
    public static func bodyLengthMismatch(expected: UInt64, actual: UInt64) -> NIOWebDAVError {
        NIOWebDAVError(type: .bodyLengthMismatch, diagnostics: "declared \(expected) bytes, got \(actual)")
    }

    /// Construct an error for a peer that stopped responding.
    @inline(never)
    public static func timeout(_ reason: String) -> NIOWebDAVError {
        NIOWebDAVError(type: .timeout, diagnostics: reason)
    }

    /// The connection closed before the response was complete.
    public static let connectionClosed = NIOWebDAVError(type: .connectionClosed)

    /// The client was used after it was closed.
    public static let clientClosed = NIOWebDAVError(type: .clientClosed)

    internal static let handlerRemoved = NIOWebDAVError(type: .handlerRemoved)
}

extension NIOWebDAVError: CustomStringConvertible {
    public var description: String {
        var parts = ["NIOWebDAVError.\(self.type)"]
        if let status = self.status {
            parts.append("\(status.code) \(status.reasonPhrase)")
        }
        if let condition = self.condition {
            parts.append("condition \(condition)")
        }
        for failure in self.failures {
            parts.append("\(failure.href) -> \(failure.status.map { "\($0.code)" } ?? "?")")
        }
        if let diagnostics = self.diagnostics {
            parts.append(diagnostics)
        }
        return parts.joined(separator: ": ")
    }
}

// MARK: - Definition of NIOWebDAVError.ErrorType

extension NIOWebDAVError {
    /// The types of ``NIOWebDAVError`` that can be encountered.
    public struct ErrorType: Sendable, Hashable, CustomStringConvertible {
        private enum Base: Hashable, Sendable {
            case invalidXML
            case invalidMessage
            case invalidPath
            case unsuccessfulStatus
            case multistatusFailure
            case unexpectedResponse
            case bodyTooLarge
            case bodyLengthMismatch
            case timeout
            case connectionClosed
            case clientClosed
            case handlerRemoved
        }

        private var base: Base

        private init(_ base: Base) {
            self.base = base
        }

        /// An XML document could not be parsed, or a value cannot be represented in XML.
        public static let invalidXML: ErrorType = .init(.invalidXML)
        /// A header or XML body was well formed, but is not valid WebDAV.
        public static let invalidMessage: ErrorType = .init(.invalidMessage)
        /// A path or URL cannot be used.
        public static let invalidPath: ErrorType = .init(.invalidPath)
        /// The server answered with a status other than success.
        public static let unsuccessfulStatus: ErrorType = .init(.unsuccessfulStatus)
        /// The server answered `207 Multi-Status`, and the operation failed on some resources.
        public static let multistatusFailure: ErrorType = .init(.multistatusFailure)
        /// The server's response does not fit the request.
        public static let unexpectedResponse: ErrorType = .init(.unexpectedResponse)
        /// A body was larger than the configured maximum.
        public static let bodyTooLarge: ErrorType = .init(.bodyTooLarge)
        /// An upload produced more or fewer bytes than it declared.
        public static let bodyLengthMismatch: ErrorType = .init(.bodyLengthMismatch)
        /// The server stopped responding.
        public static let timeout: ErrorType = .init(.timeout)
        /// The connection was closed while a request was outstanding.
        public static let connectionClosed: ErrorType = .init(.connectionClosed)
        /// The client was used after it was closed.
        public static let clientClosed: ErrorType = .init(.clientClosed)
        /// The handler was removed from the pipeline while a request was outstanding.
        public static let handlerRemoved: ErrorType = .init(.handlerRemoved)

        public var description: String { String(describing: self.base) }
    }
}
