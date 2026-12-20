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
import XCTest

@testable import NIOWebDAV

private func parse(_ text: String) throws -> WebDAVXMLElement {
    try WebDAVXMLElement(parsing: ByteBuffer(string: text))
}

private func assertThrows<T>(
    _ type: NIOWebDAVError.ErrorType,
    _ body: @autoclosure () throws -> T,
    line: UInt = #line
) {
    XCTAssertThrowsError(try body(), line: line) {
        XCTAssertEqual(($0 as? NIOWebDAVError)?.type, type, "\($0)", line: line)
    }
}

final class XMLTests: XCTestCase {
    func testNamespacesAndText() throws {
        let root = try parse(
            """
            \u{FEFF}<?xml version='1.0' encoding="UTF-8"?>
            <!-- comment --><?pi?>
            <a xmlns="DAV:" xmlns:x="urn:x" x:k='1 &lt; "2"' k="3">
              <x:b>t&amp;&#x4F60;&#22909;<![CDATA[<raw>&amp;]]><!-- c -->!</x:b><c xmlns=""/><d xmlns:x="urn:y"><x:e/></d>
            </a >
            """
        )
        XCTAssertEqual(root.name, .dav("a"))
        XCTAssertEqual(
            root.attributes,
            [
                WebDAVName(namespace: "urn:x", localName: "k"): "1 < \"2\"",
                WebDAVName(namespace: "", localName: "k"): "3",
            ]
        )
        XCTAssertEqual(root.first(WebDAVName(namespace: "urn:x", localName: "b"))?.text, "t&你好<raw>&amp;!")
        XCTAssertNotNil(root.first(WebDAVName(namespace: "", localName: "c")))
        XCTAssertNotNil(root.first(.dav("d"))?.first(WebDAVName(namespace: "urn:y", localName: "e")))
    }

    func testRejectsMalformedDocuments() {
        for text in [
            "", "x", "<a>", "<a></b>", "<a/><b/>", "<a/>x", "<a b=1/>", "<a b='1'c='2'/>", "<a b='1' b='2'/>", "<x:a/>",
            "<a>&nbsp;</a>", "<a>&#0;</a>", "<a>&amp</a>", "<a b='<'/>", "<1a/>", "<a", "<a b", "<a b=", "<a b='", "<",
            "<a><!-- </a>", "<a><![CDATA[</a>", "<a:b:c/>", "<a xmlns:p=''/>",
            "<?xml version='1.0' encoding='utf-16'?><a/>",
        ] {
            assertThrows(.invalidXML, try parse(text))
        }
    }

    func testRejectsDTDsAndDeepNesting() {
        assertThrows(.invalidXML, try parse("<!DOCTYPE a [<!ENTITY x SYSTEM 'file:///etc/passwd'>]><a>&x;</a>"))
        assertThrows(.invalidXML, try parse(String(repeating: "<a>", count: 100_000)))
    }

    func testRoundTrip() throws {
        let element = WebDAVXMLElement(
            .dav("prop"),
            attributes: [WebDAVName(namespace: XMLSyntax.xmlNamespace, localName: "lang"): "a\n\t\"<&"],
            children: [
                .element(
                    WebDAVXMLElement(WebDAVName(namespace: "urn:a&b", localName: "名字"), text: " <>&\"'\r\n]]> 😀 ")
                ),
                .element(WebDAVXMLElement(WebDAVName(namespace: "", localName: "plain"))),
                .text("tail"),
            ]
        )
        XCTAssertEqual(try WebDAVXMLElement(parsing: element.serialized()), element)
    }

    func testWriterRejectsWhatXMLCannotRepresent() {
        assertThrows(.invalidXML, try WebDAVXMLElement(.dav("a"), text: "\u{0}").serialized())
        assertThrows(.invalidXML, try WebDAVXMLElement(.dav("a><evil")).serialized())
        assertThrows(.invalidXML, try WebDAVXMLElement(.dav("")).serialized())
    }
}

final class ValueTests: XCTestCase {
    func testPaths() {
        XCTAssertEqual(WebDAVPath.encode("/a b/100%/中+?#"), "/a%20b/100%25/%E4%B8%AD%2B%3F%23")
        XCTAssertEqual(WebDAVPath.decode("/a%20b/%e4%B8%AD+%zz%4"), "/a b/中+%zz%4")
        XCTAssertEqual(WebDAVPath.path(ofReference: "https://h:1/a%20b?q#f"), "/a%20b")
        XCTAssertEqual(WebDAVPath.path(ofReference: "http://h"), "/")
        XCTAssertEqual(WebDAVPath.path(ofReference: "/a://b"), "/a://b")
    }

    func testTimestamps() {
        let date = WebDAVTimestamp(secondsSinceEpoch: 784_111_777)
        XCTAssertEqual(WebDAVTimestamp(httpDate: "Sun, 06 Nov 1994 08:49:37 GMT"), date)
        XCTAssertEqual(date.httpDate, "Sun, 06 Nov 1994 08:49:37 GMT")
        XCTAssertEqual(date.internetDate, "1994-11-06T08:49:37Z")
        XCTAssertEqual(WebDAVTimestamp(internetDate: "1994-11-06T00:49:37.25-08:00"), date)
        for text in ["", "T", "1994-11-06", "1994-13-06T00:00:00Z", "1994-11-06T00:00:00", "1994-11-06T25:00:00Z"] {
            XCTAssertNil(WebDAVTimestamp(internetDate: text), text)
        }
        XCTAssertNil(WebDAVTimestamp(httpDate: "Sun, 06 Foo 1994 08:49:37 GMT"))
        // Every 9 days or so over 1900...2100, which covers all leap year rules.
        for seconds in stride(from: Int64(-2_208_988_800), to: 4_102_444_800, by: 777_777) {
            let date = WebDAVTimestamp(secondsSinceEpoch: seconds)
            XCTAssertEqual(WebDAVTimestamp(httpDate: date.httpDate), date)
            XCTAssertEqual(WebDAVTimestamp(internetDate: date.internetDate), date)
        }
    }

    func testTimeout() {
        XCTAssertEqual(WebDAVTimeout("Extended-1, Second-4100000000, Infinite"), .seconds(4_100_000_000))
        XCTAssertEqual(WebDAVTimeout("infinite"), .infinite)
        XCTAssertEqual(WebDAVTimeout("Second-99999999999"), .seconds(.max))
        XCTAssertNil(WebDAVTimeout("Second-x"))
    }

    func testIfHeader() throws {
        let text = "</a%20b> (<urn:1> [\"e)1\"]) (Not <urn:2>) <http://h/c> ([W/\"e\"])"
        let header = try WebDAVIfHeader(parsing: text)
        XCTAssertEqual(header.lists.map(\.resource), ["/a%20b", "/a%20b", "http://h/c"])
        XCTAssertEqual(header.lists[0].conditions, [.init(.token("urn:1")), .init(.etag("\"e)1\""))])
        XCTAssertEqual(header.lists[1].conditions, [.init(.token("urn:2"), isNegated: true)])
        XCTAssertEqual(header.tokens, ["urn:1", "urn:2"])
        XCTAssertEqual(try WebDAVIfHeader(parsing: header.value), header)
        for text in ["", "()", "(", "(<a>", "<a>", "(x)", "(<a>) <b> (<c>)", "(Not)"] {
            assertThrows(.invalidMessage, try WebDAVIfHeader(parsing: text))
        }
    }
}

final class MessageTests: XCTestCase {
    func testPropfindBodies() throws {
        let custom = WebDAVName(namespace: "urn:x", localName: "p")
        for body in [
            WebDAVPropfind.propertyNames, .all(), .all(include: [custom]), .properties([.dav("getetag"), custom]),
        ] {
            XCTAssertEqual(try WebDAVRequest.propfind("/", depth: .one, body).propfind(), body)
        }
        XCTAssertEqual(try WebDAVRequest(method: .PROPFIND, path: "/").propfind(), .all())
        assertThrows(
            .invalidMessage,
            try WebDAVRequest(
                method: .PROPFIND,
                path: "/",
                body: ByteBuffer(string: "<propfind xmlns='DAV:'><prop/><allprop/></propfind>")
            ).propfind()
        )
    }

    func testPropertyUpdateKeepsOrder() throws {
        let name = WebDAVName(namespace: "urn:x", localName: "p")
        let update = WebDAVPropertyUpdate([.remove(name), .set(WebDAVXMLElement(name, text: "v")), .remove(name)])
        XCTAssertEqual(try WebDAVRequest.proppatch("/", update).propertyUpdate(), update)
    }

    func testLockMessages() throws {
        let request = try WebDAVRequest.lock(
            "/f",
            .init(scope: .shared, owner: "me"),
            depth: .zero,
            timeout: .seconds(5)
        )
        XCTAssertEqual(try request.lockInfo(), WebDAVLockInfo(scope: .shared, owner: "me"))
        XCTAssertEqual(request.depth, .zero)
        XCTAssertEqual(request.timeout, .seconds(5))
        XCTAssertNil(try WebDAVRequest.refreshLock("/f", token: "t").lockInfo())

        let lock = WebDAVLock(
            token: "urn:t",
            root: "/f",
            scope: .shared,
            depth: .zero,
            timeout: .infinite,
            owner: WebDAVXMLElement(.dav("owner"), text: "me")
        )
        XCTAssertEqual(WebDAVLock(lock.element), lock)
        XCTAssertEqual(WebDAVRequest.unlock("/f", token: "urn:t").headers.first(name: "Lock-Token"), "<urn:t>")
    }

    func testMultistatus() throws {
        let response = WebDAVResponse(
            status: .multiStatus,
            body: ByteBuffer(
                string: """
                    <?xml version="1.0"?>
                    <d:multistatus xmlns:d="DAV:">
                     <d:response><d:href> /d/ </d:href>
                      <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>
                       <d:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</d:getlastmodified></d:prop>
                       <d:status>HTTP/1.1 200 OK</d:status></d:propstat>
                      <d:propstat><d:prop><d:getcontentlength/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
                     </d:response>
                     <d:response><d:href>/a</d:href><d:href>/b</d:href><d:status>HTTP/1.1 423 Locked</d:status></d:response>
                    </d:multistatus>
                    """
            )
        )
        let responses = try response.multistatus().responses
        XCTAssertEqual(responses.map(\.href), ["/d/", "/a", "/b"])
        XCTAssertTrue(responses[0].isCollection)
        XCTAssertNil(responses[0].contentLength)
        XCTAssertEqual(responses[0].lastModified?.secondsSinceEpoch, 784_111_777)
        XCTAssertEqual(responses[2].status, .locked)
        XCTAssertEqual(try WebDAVMultistatus(WebDAVMultistatus(responses: responses).element).responses, responses)
        XCTAssertThrowsError(try response.requireSuccess()) {
            XCTAssertEqual(($0 as? NIOWebDAVError)?.type, .multistatusFailure)
            XCTAssertEqual(($0 as? NIOWebDAVError)?.failures.count, 3)
        }
    }

    func testErrorCondition() throws {
        let body = WebDAVXMLElement(.dav("error"), elements: [WebDAVXMLElement(.dav("lock-token-submitted"))])
        let error = NIOWebDAVError.unsuccessfulStatus(try WebDAVResponse(status: .locked, xml: body))
        XCTAssertEqual(error.condition, .dav("lock-token-submitted"))
        XCTAssertEqual(error.status, .locked)
    }
}
