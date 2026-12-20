# swift-nio-webdav

[简体中文](README.md) · **English** · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

A WebDAV (RFC 4918) implementation built on [SwiftNIO](https://github.com/apple/swift-nio). The project follows the structure of [swift-nio-ssh](https://github.com/apple/swift-nio-ssh).

> This independent project is unaffiliated with Apple or the SwiftNIO project.

The package provides two libraries.

- **`NIOWebDAV`** implements the protocol layer using only `NIOCore` and `NIOHTTP1`. It provides message models, XML encoding and decoding, state machines and a `ChannelHandler` for use on clients and servers. You establish the connection.
- **`NIOWebDAVAsync`** provides `WebDAVClient`, a high-level async/await client that handles connection reuse, HTTPS, Basic and Digest authentication, and streaming transfers.

Neither library depends on Foundation.

## Install with Swift Package Manager

In Xcode, choose **File → Add Package Dependencies**, enter `https://github.com/XY2006DATE/swift-nio-webdav.git`, set the minimum version to `0.1.0` and select `NIOWebDAVAsync`.

In `Package.swift`, add this entry to the package’s `dependencies` array.

```swift
.package(url: "https://github.com/XY2006DATE/swift-nio-webdav.git", from: "0.1.0")
```

Add the client library to the app target’s `dependencies` array.

```swift
.product(name: "NIOWebDAVAsync", package: "swift-nio-webdav")
```

## Quick start (WebDAVClient)

```swift
import NIOWebDAVAsync

var config = WebDAVClient.Configuration(url: try WebDAVServerURL("https://cloud.example.com/dav"))
config.credentials = .password(username: "alice", password: "secret")

try await WebDAVClient.withClient(config) { client in
    for item in try await client.list("Photos") {
        print(item.isDirectory ? "d" : "-", item.size ?? 0, item.name)
    }

    let readme = try await client.download("readme.txt")              // Buffer in memory up to the configured limit
    try await client.download("big.iso", offset: 0) { chunk in /* Process each chunk with backpressure */ }

    try await client.upload(.init(string: "hi"), to: "hello.txt")
    let chunk = readme
    let size = UInt64(chunk.readableBytes)
    try await client.upload(to: "big.bin", length: size) { writer in  // Stream the upload
        try await writer.write(chunk)
    }

    try await client.makeDirectory("backup")
    try await client.move("hello.txt", to: "backup/hello.txt")
    try await client.copy("backup/", to: "backup2")
    try await client.delete("backup2/")
}
```

To manage the client lifetime yourself, use `try WebDAVClient(config)` and call `await client.close()` when finished. `withClient` handles this automatically.

- **Paths** are unencoded strings relative to `url`. You can pass Chinese characters, spaces, `%` and `#` directly. The client rejects path segments equal to `.` or `..`. Pass `WebDAVItem.path` unchanged to other methods. Directory paths end in `/` as required by nginx.
- **Errors.** When the server returns an error status, the client throws a `NIOWebDAVError` of type `.unsuccessfulStatus`. Read the status code from `error.status` and the `DAV:error` condition from `error.condition`. If only some resources fail, the type is `.multistatusFailure` and `error.failures` contains the details.
- **Concurrency.** Multiple tasks can share a client. The pool allows up to `maximumConnections` concurrent connections (default 4) and queues excess requests. Cancelling a task immediately interrupts its request.
- **Overwrites.** By default, `move` and `copy` fail with HTTP 412 if the destination exists. `upload` overwrites it by default.
- **Timeouts.** The `responseTimeout` setting (60 seconds by default) limits how long an active request can go without sending or receiving data. It imposes no overall transfer deadline.
- **Resuming downloads.** Pass the previous `etag` to `download(_:offset:ifMatch:)` to avoid combining two versions. The client throws an error if the connection drops before the download finishes.
- **Other methods** include `info`, `exists`, `capabilities`, `quota`, `properties` and `updateProperties`. Use `send(_:)` for custom requests.

### Authentication

- With password authentication, the first request omits the password. The client responds to server challenges by preferring Digest (MD5 or SHA-256) over Basic. Subsequent requests include credentials proactively. The client also supports `.bearer(token)`.
- **Basic over `http://` sends passwords in cleartext.** Use `https://` whenever possible.
- The client follows redirects only for read-only methods such as GET and PROPFIND. The new URL must keep the same scheme, host and port and stay within the configured WebDAV root.

### Streaming uploads

The upload closure runs at most once. If password authentication is pending, the client signs in with PROPFIND first. During upload it sends `Expect: 100-continue` and waits for confirmation. If the server does not support the header, the client waits for `continueTimeout` (default 1 second) before sending the body.

A `nil` value for `length` enables chunked transfer encoding. Some servers reject it with HTTP 411, so provide the exact byte count when known.

### HTTPS

By default the client verifies certificates against the system trust roots. For self-signed certificates, set the trust anchor via `config.tlsConfiguration.trustRoots`. If `url` uses an IP address but the certificate lists a domain name, set `config.serverHostname` to that name.

### Locks

```swift
let lock = try await client.lock("report.docx", timeout: .seconds(600), owner: "alice")
try await client.upload(data, to: "report.docx", locks: [lock])   // Omitting locks results in 423 Locked
try await client.unlock(lock)
```

Locks do not renew automatically. Check `lock.timeout` and call `refresh(_:timeout:)` before expiry.

## Low-level API (NIOWebDAV)

| Component | Purpose |
|---|---|
| `WebDAVRequest` / `WebDAVResponse` | Request and response models. Static methods build requests. Properties read and write headers such as `Depth`, `Destination`, `If` and `Lock-Token`. |
| `WebDAVPropfind` / `WebDAVPropertyUpdate` / `WebDAVLockInfo` | Parse and serialize request bodies |
| `WebDAVMultistatus` | HTTP 207 response body with typed access to common properties |
| `WebDAVLock` / `WebDAVIfHeader` | Locks and the `If` header |
| `WebDAVXMLElement` | Namespace-aware XML. The parser limits nesting depth and rejects DTDs to prevent XXE and entity expansion attacks. |
| `WebDAVPath` / `WebDAVTimestamp` | Percent-encoded paths, HTTP dates and RFC 3339 timestamps |
| `NIOWebDAVClientHandler` | Queues client requests, sends them one at a time and matches responses |
| `NIOWebDAVServerCodec` | Server codec mapping HTTP → `WebDAVRequest` and `WebDAVResponse` → HTTP |
| `NIOWebDAVError` | Extensible error type modeled on `NIOSSHError` |

This example adds the handler directly to a pipeline using an existing event loop group `group`.

```swift
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebDAV

let channel = try await ClientBootstrap(group: group)
    .channelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.addHTTPClientHandlers()
            try channel.pipeline.syncOperations.addHandler(NIOWebDAVClientHandler(host: "dav.example.com"))
        }
    }
    .connect(host: "dav.example.com", port: 80).get()

let response = try await channel.sendWebDAVRequest(
    .propfind("/", depth: .one, .properties([.dav("getcontentlength")]))
).get()
for entry in try response.multistatus().responses {
    print(entry.href, entry.contentLength ?? 0)
}
```

At this level, a future succeeds with a protocol response even for 4xx and 5xx status codes. Call `requireSuccess()` to treat them as errors.
Request and response bodies are buffered in memory. The caller handles authentication and reconnection.

## Example programs

```bash
swift run NIOWebDAVServer /path/to/dir 8080
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 ls
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 put local.txt remote.txt
```

The example client also supports `info`, `get`, `rm`, `mv`, `cp` and `mkdir`. Set credentials via the `WEBDAV_USER` and `WEBDAV_PASSWORD` environment variables and configure TLS with `WEBDAV_CA_FILE` and `WEBDAV_TLS_HOSTNAME`. On the server, `--cert` and `--key` enable HTTPS. Set the same credential variables to require login.

The example server performs blocking file I/O on the event loop and keeps locks and custom properties only in memory. Use it only for demos and tests.

## Tests

```bash
swift test --parallel
```

On macOS with Apache `mod_dav` installed, the same end-to-end tests also run against the system Apache server, once with Basic authentication and once with Digest.

## Not yet implemented

- HTTP/2 and HTTP proxies
- Streaming request bodies on the server (`NIOWebDAVServerCodec` enforces a size limit)
- ACL (RFC 3744), versioning (RFC 3253), CalDAV and CardDAV
