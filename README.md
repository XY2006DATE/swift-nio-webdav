# swift-nio-webdav

基于 [SwiftNIO](https://github.com/apple/swift-nio) 的 WebDAV（RFC 4918）实现，结构参照 [swift-nio-ssh](https://github.com/apple/swift-nio-ssh)。

> 这是一个独立实现，和 Apple 及 SwiftNIO 项目没有关系。

两个库：

- **`NIOWebDAV`**：协议本身。只依赖 `NIOCore` 和 `NIOHTTP1`，包含消息模型、XML 编解码、状态机和 `ChannelHandler`，不负责建立连接。客户端和服务端都能用。
- **`NIOWebDAVAsync`**：async/await 高层客户端 `WebDAVClient`，负责连接复用、HTTPS、Basic/Digest 认证和流式传输。

两个库都不依赖 Foundation。

## 通过 Swift Package Manager 安装

在 Xcode 的 File → Add Package Dependencies 中输入 `https://github.com/XY2006DATE/swift-nio-webdav.git`，版本从 `0.1.0` 开始，选择 `NIOWebDAVAsync`。

使用 `Package.swift` 时，在包的 `dependencies` 数组中添加以下依赖。

```swift
.package(url: "https://github.com/XY2006DATE/swift-nio-webdav.git", from: "0.1.0")
```

在应用 target 的 `dependencies` 数组中引用客户端库。

```swift
.product(name: "NIOWebDAVAsync", package: "swift-nio-webdav")
```

## 快速上手（WebDAVClient）

```swift
import NIOWebDAVAsync

var config = WebDAVClient.Configuration(url: try WebDAVServerURL("https://cloud.example.com/dav"))
config.credentials = .password(username: "alice", password: "secret")

try await WebDAVClient.withClient(config) { client in
    for item in try await client.list("Photos") {
        print(item.isDirectory ? "d" : "-", item.size ?? 0, item.name)
    }

    let readme = try await client.download("readme.txt")              // 读入内存（有大小上限）
    try await client.download("big.iso", offset: 0) { chunk in /* 流式处理，带背压 */ }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "big.bin", length: size) { writer in  // 流式上传
        try await writer.write(chunk)
    }

    try await client.makeDirectory("backup")
    try await client.move("hello.txt", to: "backup/hello.txt")
    try await client.copy("backup/", to: "backup2")
    try await client.delete("backup2/")
}
```

不想用 `withClient` 时，可以自己 `try WebDAVClient(config)`，用完调用 `await client.close()`。

- **路径**是相对于 `url` 的未编码字符串，中文、空格、`%`、`#` 都可以直接写。含有 `.` 或 `..` 的路径会被拒绝。`WebDAVItem.path` 可以原样传回其他方法；目录以 `/` 结尾（nginx 要求这样）。
- **错误**：服务器返回错误状态时抛 `NIOWebDAVError`，类型为 `.unsuccessfulStatus`，状态码在 `error.status`，`DAV:error` 里的条件在 `error.condition`。只有部分资源失败时类型为 `.multistatusFailure`，明细在 `error.failures`。
- **并发**：可以从多个 Task 同时调用，最多使用 `maximumConnections`（默认 4）条连接，超出的排队。取消 Task 会立即中断对应的请求。
- **覆盖**：`move` 和 `copy` 默认不覆盖目标（返回 412），`upload` 默认覆盖。
- **超时**：`responseTimeout`（默认 60 秒）是服务器持续没有任何收发的时间，不限制传输总时长。
- **断点续传**：`download(_:offset:ifMatch:)`。传入之前的 `etag` 可以避免把两个版本拼在一起。连接中途断开会抛错，不会当作下载完成。
- 其他方法：`info`、`exists`、`capabilities`、`quota`、`properties`、`updateProperties`，以及发送任意请求的 `send(_:)`。

### 认证

- 先不带密码请求，再按服务器的要求选择方式：优先 Digest（MD5、SHA-256），其次 Basic。之后的请求会主动带上认证信息。也支持 `.bearer(token)`。
- **Basic 加上 `http://` 等于明文传密码**，请尽量用 `https://`。
- 客户端只为 GET、PROPFIND 等只读请求跟随重定向。新地址必须使用相同的协议、主机和端口，且位于配置的 WebDAV 根目录内。

### 流式上传

上传内容的闭包最多执行一次，所以要先确认服务器愿意接收：第一次会先用 PROPFIND 完成登录，上传时带 `Expect: 100-continue`。不支持它的服务器会多等 `continueTimeout`（默认 1 秒）。

`length` 传 `nil` 时使用 chunked 编码，有些服务器会以 411 拒绝，知道大小时请传入。

### HTTPS

默认用系统根证书校验。自签名证书通过 `config.tlsConfiguration.trustRoots` 指定 CA；`url` 里是 IP 而证书里是域名时，设置 `config.serverHostname`。

### 锁

```swift
let lock = try await client.lock("report.docx", timeout: .seconds(600), owner: "alice")
try await client.upload(data, to: "report.docx", locks: [lock])   // 不带 locks 会得到 423 Locked
try await client.unlock(lock)
```

锁不会自动续期，请按 `lock.timeout` 调用 `refresh(_:timeout:)`。

## 底层 API（NIOWebDAV）

| 组件 | 作用 |
|---|---|
| `WebDAVRequest` / `WebDAVResponse` | 请求和响应。静态方法构造各种请求，属性读写 `Depth`、`Destination`、`If`、`Lock-Token` 等头 |
| `WebDAVPropfind` / `WebDAVPropertyUpdate` / `WebDAVLockInfo` | 请求体，可解析、可序列化 |
| `WebDAVMultistatus` | 207 响应体，带常用属性的类型化访问 |
| `WebDAVLock` / `WebDAVIfHeader` | 锁和 `If` 头 |
| `WebDAVXMLElement` | 支持命名空间的 XML。拒绝 DTD，因此不受 XXE 和实体膨胀攻击；限制嵌套深度 |
| `WebDAVPath` / `WebDAVTimestamp` | 路径百分号编码、HTTP 和 RFC 3339 日期 |
| `NIOWebDAVClientHandler` | 客户端：请求排队，逐个发送并匹配响应 |
| `NIOWebDAVServerCodec` | 服务端：HTTP → `WebDAVRequest`，`WebDAVResponse` → HTTP |
| `NIOWebDAVError` | 与 `NIOSSHError` 同样的可扩展错误类型 |

直接使用 handler：

```swift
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

4xx/5xx 是正常的协议应答，会让 future 成功返回；需要当作错误时调用 `requireSuccess()`。
这一层的请求体和响应体都在内存里，不处理认证和重连。

## 示例程序

```bash
swift run NIOWebDAVServer /path/to/dir 8080
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 ls
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 put local.txt remote.txt
```

客户端示例还支持 `info`、`get`、`rm`、`mv`、`cp`、`mkdir`。用环境变量 `WEBDAV_USER`、`WEBDAV_PASSWORD` 设置账号，`WEBDAV_CA_FILE`、`WEBDAV_TLS_HOSTNAME` 设置 TLS。服务端用 `--cert`/`--key` 开启 HTTPS，设了同样的账号变量就要求登录。

示例服务端在 event loop 上做阻塞文件 I/O，锁和自定义属性只存在内存里，仅用于演示和测试。

## 测试

```bash
swift test --parallel
```

在 macOS 上，同一组端到端测试还会对系统自带的 Apache `mod_dav` 运行，Basic 和 Digest 认证各一遍。

## 尚未实现

- HTTP/2、HTTP 代理
- 服务端的流式请求体（`NIOWebDAVServerCodec` 有大小上限）
- ACL（RFC 3744）、版本控制（RFC 3253）、CalDAV、CardDAV
