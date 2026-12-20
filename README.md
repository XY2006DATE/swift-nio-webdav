# swift-nio-webdav

**简体中文** · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

这是基于 [SwiftNIO](https://github.com/apple/swift-nio) 的 WebDAV（RFC 4918）实现。项目结构参考了 [swift-nio-ssh](https://github.com/apple/swift-nio-ssh)。

> 本项目独立开发，与 Apple 和 SwiftNIO 项目没有隶属关系。

本包提供两个库。

- **`NIOWebDAV`** · 实现协议层，只依赖 `NIOCore` 和 `NIOHTTP1`。它提供消息模型、XML 编解码、状态机和 `ChannelHandler`，可用于客户端和服务端。连接由调用方建立。
- **`NIOWebDAVAsync`** · 提供基于 async/await 的高层客户端 `WebDAVClient`，负责连接复用、HTTPS、Basic 和 Digest 认证以及流式传输。

两个库都不依赖 Foundation。

## 通过 Swift Package Manager 安装

在 Xcode 的 **File → Add Package Dependencies** 中输入 `https://github.com/XY2006DATE/swift-nio-webdav.git`，版本从 `0.1.0` 开始，选择 `NIOWebDAVAsync`。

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

    try await client.upload(.init(string: "hi"), to: "hello.txt")
    let chunk = readme
    let size = UInt64(chunk.readableBytes)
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

- **路径** · 直接传入相对于 `url` 的未编码路径，可以包含中文、空格、`%` 和 `#`。路径段不能是 `.` 或 `..`。`WebDAVItem.path` 可原样传给其他方法。目录路径以 `/` 结尾，符合 nginx 的要求。
- **错误** · 服务器返回错误状态时，客户端会抛出类型为 `.unsuccessfulStatus` 的 `NIOWebDAVError`。通过 `error.status` 读取状态码，通过 `error.condition` 读取 `DAV:error` 中的条件。部分资源操作失败时，错误类型为 `.multistatusFailure`，详情见 `error.failures`。
- **并发** · 多个任务可同时调用客户端，最多使用 `maximumConnections` 条连接（默认 4 条），其余请求排队等待。取消任务会立即中断对应的请求。
- **覆盖** · 默认情况下，目标已存在时 `move` 和 `copy` 会失败（HTTP 412）。`upload` 默认覆盖目标。
- **超时** · `responseTimeout`（默认 60 秒）限制请求期间连续无数据收发的时间。传输总时长不受此限制。
- **断点续传** · 调用 `download(_:offset:ifMatch:)` 时传入之前的 `etag`，避免拼接不同版本的内容。下载未完成时断线会抛出错误。
- **其他方法** · 还可使用 `info`、`exists`、`capabilities`、`quota`、`properties` 和 `updateProperties`。使用 `send(_:)` 可发送自定义请求。

### 认证

- 使用密码认证时，首个请求不带密码。客户端根据服务器的质询优先选择 Digest（MD5 或 SHA-256），其次选择 Basic。后续请求会主动携带凭据。也可使用 `.bearer(token)`。
- **通过 `http://` 使用 Basic 认证会明文传输密码。** 建议使用 `https://`。
- 客户端只为 GET、PROPFIND 等只读请求跟随重定向。新地址必须使用相同的协议、主机和端口，且位于配置的 WebDAV 根目录内。

### 流式上传

上传内容的闭包最多执行一次。若密码认证尚未完成，客户端会先发送 PROPFIND 请求登录。上传时，客户端通过 `Expect: 100-continue` 等待服务器确认。若服务器不支持此机制，客户端会等待 `continueTimeout`（默认 1 秒）再发送内容。

`length` 为 `nil` 时使用分块传输编码。有些服务器会返回 HTTP 411，因此已知文件大小时请传入准确的字节数。

### HTTPS

默认使用系统信任的根证书进行校验。自签名证书可通过 `config.tlsConfiguration.trustRoots` 指定信任根。若 `url` 使用 IP 地址，证书使用域名，请将 `config.serverHostname` 设为证书中的域名。

### 锁

```swift
let lock = try await client.lock("report.docx", timeout: .seconds(600), owner: "alice")
try await client.upload(data, to: "report.docx", locks: [lock])   // 不带 locks 会得到 423 Locked
try await client.unlock(lock)
```

锁不会自动续期。请查看 `lock.timeout`，在到期前调用 `refresh(_:timeout:)`。

## 底层 API（NIOWebDAV）

| 组件 | 作用 |
|---|---|
| `WebDAVRequest` / `WebDAVResponse` | 请求和响应。静态方法构造各种请求，属性读写 `Depth`、`Destination`、`If`、`Lock-Token` 等头 |
| `WebDAVPropfind` / `WebDAVPropertyUpdate` / `WebDAVLockInfo` | 请求体，可解析、可序列化 |
| `WebDAVMultistatus` | 207 响应体，带常用属性的类型化访问 |
| `WebDAVLock` / `WebDAVIfHeader` | 锁和 `If` 头 |
| `WebDAVXMLElement` | 支持命名空间的 XML。解析器限制嵌套深度并拒绝 DTD，以防范 XXE 和实体膨胀攻击。 |
| `WebDAVPath` / `WebDAVTimestamp` | 路径百分号编码、HTTP 和 RFC 3339 日期 |
| `NIOWebDAVClientHandler` | 客户端：请求排队，逐个发送并匹配响应 |
| `NIOWebDAVServerCodec` | 服务端：HTTP → `WebDAVRequest`，`WebDAVResponse` → HTTP |
| `NIOWebDAVError` | 与 `NIOSSHError` 同样的可扩展错误类型 |

下面的示例使用已有的事件循环组 `group`，直接将 handler 加入管道。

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

底层 API 将 4xx 和 5xx 视为正常的协议响应，future 会成功返回。要将这类状态视为错误，请调用 `requireSuccess()`。
这一层把请求体和响应体都保存在内存中。认证与重连由调用方负责。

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

客户端示例还支持 `info`、`get`、`rm`、`mv`、`cp` 和 `mkdir`。用环境变量 `WEBDAV_USER` 和 `WEBDAV_PASSWORD` 设置账号，用 `WEBDAV_CA_FILE` 和 `WEBDAV_TLS_HOSTNAME` 配置 TLS。服务端使用 `--cert` 和 `--key` 启用 HTTPS，设置相同的账号变量即可要求登录。

示例服务端在 event loop 上做阻塞文件 I/O，锁和自定义属性只存在内存里，仅用于演示和测试。

## 测试

```bash
swift test --parallel
```

在安装了系统 Apache 和 `mod_dav` 的 macOS 上，同一组端到端测试还会分别使用 Basic 和 Digest 认证运行。

## 尚未实现

- HTTP/2、HTTP 代理
- 服务端的流式请求体（`NIOWebDAVServerCodec` 有大小上限）
- ACL（RFC 3744）、版本控制（RFC 3253）、CalDAV、CardDAV
