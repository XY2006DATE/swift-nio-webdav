# swift-nio-webdav

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · **한국어** · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

[SwiftNIO](https://github.com/apple/swift-nio)를 기반으로 WebDAV(RFC 4918)를 구현한 패키지입니다. 프로젝트 구조는 [swift-nio-ssh](https://github.com/apple/swift-nio-ssh)를 참고했습니다.

> Apple 및 SwiftNIO 프로젝트와 관계없이 독립적으로 개발한 프로젝트입니다.

패키지에는 두 가지 라이브러리가 있습니다.

- **`NIOWebDAV`** · `NIOCore`와 `NIOHTTP1`에만 의존하는 프로토콜 계층입니다. 클라이언트와 서버 양쪽에서 사용할 수 있는 메시지 모델, XML 인코딩과 디코딩, 상태 기계, `ChannelHandler`를 제공합니다. 연결은 호출하는 쪽에서 직접 설정합니다.
- **`NIOWebDAVAsync`** · async/await 기반의 고수준 클라이언트 `WebDAVClient`를 제공합니다. 연결 재사용, HTTPS, Basic 및 Digest 인증, 스트리밍 전송을 처리합니다.

두 라이브러리 모두 Foundation에 의존하지 않습니다.

## Swift Package Manager로 설치하기

Xcode에서 **File → Add Package Dependencies**를 열고 `https://github.com/XY2006DATE/swift-nio-webdav.git`을 입력합니다. 최소 버전을 `0.1.0`으로 설정하고 `NIOWebDAVAsync`를 선택합니다.

`Package.swift`를 사용하는 경우 패키지의 `dependencies` 배열에 다음 항목을 추가합니다.

```swift
.package(url: "https://github.com/XY2006DATE/swift-nio-webdav.git", from: "0.1.0")
```

앱 타깃의 `dependencies` 배열에 클라이언트 라이브러리를 추가합니다.

```swift
.product(name: "NIOWebDAVAsync", package: "swift-nio-webdav")
```

## 빠른 시작(WebDAVClient)

```swift
import NIOWebDAVAsync

var config = WebDAVClient.Configuration(url: try WebDAVServerURL("https://cloud.example.com/dav"))
config.credentials = .password(username: "alice", password: "secret")

try await WebDAVClient.withClient(config) { client in
    for item in try await client.list("Photos") {
        print(item.isDirectory ? "d" : "-", item.size ?? 0, item.name)
    }

    let readme = try await client.download("readme.txt")              // 크기 제한 내에서 메모리로 읽기
    try await client.download("big.iso", offset: 0) { chunk in /* 배압을 적용하면서 청크 단위로 처리 */ }

    try await client.upload(.init(string: "hi"), to: "hello.txt")
    let chunk = readme
    let size = UInt64(chunk.readableBytes)
    try await client.upload(to: "big.bin", length: size) { writer in  // 스트리밍 업로드
        try await writer.write(chunk)
    }

    try await client.makeDirectory("backup")
    try await client.move("hello.txt", to: "backup/hello.txt")
    try await client.copy("backup/", to: "backup2")
    try await client.delete("backup2/")
}
```

`withClient` 대신 클라이언트의 수명을 직접 관리하려면 `try WebDAVClient(config)`로 생성하고, 사용을 마친 뒤 `await client.close()`를 호출합니다.

- **경로** · `url`을 기준으로 하며 인코딩하지 않은 문자열로 전달합니다. 한자, 공백, `%`, `#`을 그대로 쓸 수 있습니다. 경로 구성 요소가 `.` 또는 `..`이면 요청을 거부합니다. `WebDAVItem.path`는 다른 메서드에 그대로 전달할 수 있습니다. 디렉터리 경로는 nginx의 요구 사항에 맞춰 `/`로 끝납니다.
- **오류** · 서버가 오류 상태를 반환하면 클라이언트는 유형이 `.unsuccessfulStatus`인 `NIOWebDAVError`를 던집니다. 상태 코드는 `error.status`에서, `DAV:error`의 조건은 `error.condition`에서 확인합니다. 일부 리소스에서만 작업이 실패하면 오류 유형은 `.multistatusFailure`이며 자세한 내용은 `error.failures`에 있습니다.
- **동시성** · 여러 태스크가 클라이언트를 공유할 수 있습니다. 연결 수는 최대 `maximumConnections`개(기본값 4)이며, 한도를 초과한 요청은 큐에서 대기합니다. 태스크를 취소하면 해당 요청이 즉시 중단됩니다.
- **덮어쓰기** · 기본적으로 대상이 이미 존재하면 `move`와 `copy`는 HTTP 412로 실패합니다. `upload`는 기본적으로 대상을 덮어씁니다.
- **시간 제한** · `responseTimeout`(기본값 60초)은 요청을 처리하는 동안 데이터 송수신이 끊긴 상태로 기다리는 시간을 제한합니다. 전체 전송 시간에는 제한이 없습니다.
- **다운로드 이어받기** · `download(_:offset:ifMatch:)`에 이전 `etag`를 전달하면 서로 다른 버전의 데이터가 섞이는 것을 방지할 수 있습니다. 다운로드 도중에 연결이 끊기면 오류가 발생합니다.
- **기타 메서드** · `info`, `exists`, `capabilities`, `quota`, `properties`, `updateProperties`도 사용할 수 있습니다. 직접 구성한 요청은 `send(_:)`로 보냅니다.

### 인증

- 비밀번호 인증을 사용할 때는 첫 요청에 비밀번호를 넣지 않습니다. 서버의 인증 요구에 따라 Digest(MD5 또는 SHA-256)를 우선 사용하고, 지원하지 않으면 Basic을 선택합니다. 이후 요청에는 인증 정보를 미리 포함합니다. `.bearer(token)`도 지원합니다.
- **`http://`에서 Basic 인증을 사용하면 비밀번호가 평문으로 전송됩니다.** 가능하면 `https://`를 사용하세요.
- 클라이언트는 GET, PROPFIND 등 읽기 전용 요청에만 리디렉션을 따릅니다. 새 URL은 기존 URL과 스킴, 호스트, 포트가 동일하고 설정된 WebDAV 루트 안에 있어야 합니다.

### 스트리밍 업로드

업로드 클로저는 최대 한 번만 실행합니다. 비밀번호 인증이 끝나지 않았다면 먼저 PROPFIND로 로그인합니다. 업로드할 때는 `Expect: 100-continue`를 보내고 서버의 확인을 기다립니다. 서버가 이 방식을 지원하지 않으면 `continueTimeout`(기본값 1초)만큼 기다린 뒤 본문을 보냅니다.

`length`에 `nil`을 전달하면 청크 전송 인코딩을 사용합니다. 일부 서버는 HTTP 411로 거부하므로 크기를 아는 경우 정확한 바이트 수를 지정하세요.

### HTTPS

기본적으로 시스템이 신뢰하는 루트 인증서로 인증서를 검증합니다. 자체 서명 인증서를 사용하는 경우 `config.tlsConfiguration.trustRoots`에 신뢰할 루트 인증서를 지정합니다. `url`에는 IP 주소를 쓰고 인증서에는 도메인 이름이 있으면 `config.serverHostname`을 해당 도메인 이름으로 설정합니다.

### 잠금

```swift
let lock = try await client.lock("report.docx", timeout: .seconds(600), owner: "alice")
try await client.upload(data, to: "report.docx", locks: [lock])   // locks를 생략하면 423 Locked 응답을 받음
try await client.unlock(lock)
```

잠금은 자동으로 갱신되지 않습니다. `lock.timeout`을 확인하고 만료 전에 `refresh(_:timeout:)`을 호출하세요.

## 저수준 API(NIOWebDAV)

| 구성 요소 | 역할 |
|---|---|
| `WebDAVRequest` / `WebDAVResponse` | 요청 및 응답 모델입니다. 정적 메서드로 요청을 만들고 프로퍼티를 통해 `Depth`, `Destination`, `If`, `Lock-Token` 등의 헤더를 읽고 씁니다. |
| `WebDAVPropfind` / `WebDAVPropertyUpdate` / `WebDAVLockInfo` | 요청 본문 파싱 및 직렬화 |
| `WebDAVMultistatus` | HTTP 207 응답 본문입니다. 자주 쓰는 속성은 지정된 타입으로 읽을 수 있습니다. |
| `WebDAVLock` / `WebDAVIfHeader` | 잠금 및 `If` 헤더 |
| `WebDAVXMLElement` | 네임스페이스를 지원하는 XML입니다. 파서는 중첩 깊이를 제한하고 DTD를 거부하여 XXE 및 엔터티 확장 공격을 방지합니다. |
| `WebDAVPath` / `WebDAVTimestamp` | 경로의 퍼센트 인코딩, HTTP 날짜 및 RFC 3339 타임스탬프 |
| `NIOWebDAVClientHandler` | 클라이언트 요청을 큐에 넣고 하나씩 전송한 뒤 해당 응답과 연결합니다. |
| `NIOWebDAVServerCodec` | 서버에서 HTTP → `WebDAVRequest`, `WebDAVResponse` → HTTP 변환을 처리합니다. |
| `NIOWebDAVError` | `NIOSSHError`와 같은 방식으로 확장 가능한 오류 타입 |

다음 예제에서는 기존 이벤트 루프 그룹 `group`을 사용해 파이프라인에 핸들러를 직접 추가합니다.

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

이 계층에서는 4xx 및 5xx도 정상적인 프로토콜 응답으로 처리하므로 future가 성공으로 완료됩니다. 이를 오류로 처리하려면 `requireSuccess()`를 호출합니다.
요청 및 응답 본문은 메모리에 저장됩니다. 인증과 재연결은 호출하는 쪽에서 처리합니다.

## 예제 프로그램

```bash
swift run NIOWebDAVServer /path/to/dir 8080
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 ls
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 put local.txt remote.txt
```

예제 클라이언트는 `info`, `get`, `rm`, `mv`, `cp`, `mkdir`도 지원합니다. 환경 변수 `WEBDAV_USER`와 `WEBDAV_PASSWORD`로 계정 정보를 설정하고 `WEBDAV_CA_FILE`과 `WEBDAV_TLS_HOSTNAME`으로 TLS를 구성합니다. 서버에서 `--cert`와 `--key`로 HTTPS를 켤 수 있습니다. 서버에도 같은 계정 환경 변수를 설정하면 로그인이 필요합니다.

예제 서버는 이벤트 루프에서 블로킹 파일 I/O를 수행하며 잠금과 사용자 정의 속성을 메모리에만 보관합니다. 데모와 테스트 용도로만 사용하세요.

## 테스트

```bash
swift test --parallel
```

macOS에 시스템 Apache와 `mod_dav`가 설치되어 있으면 해당 Apache 서버를 대상으로 같은 엔드 투 엔드 테스트를 Basic 인증과 Digest 인증으로 각각 한 번씩 더 실행합니다.

## 아직 구현하지 않은 기능

- HTTP/2 및 HTTP 프록시
- 서버 측 요청 본문 스트리밍(`NIOWebDAVServerCodec`에 크기 제한이 있음)
- ACL(RFC 3744), 버전 관리(RFC 3253), CalDAV, CardDAV
