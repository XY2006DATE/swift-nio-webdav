# swift-nio-webdav

[简体中文](README.md) · [English](README.en.md) · **日本語** · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

[SwiftNIO](https://github.com/apple/swift-nio) を使った WebDAV（RFC 4918）の実装です。プロジェクトの構成は [swift-nio-ssh](https://github.com/apple/swift-nio-ssh) を参考にしています。

> 本プロジェクトは独自に開発されたもので、Apple および SwiftNIO プロジェクトとは無関係です。

このパッケージには 2 つのライブラリが含まれます。

- **`NIOWebDAV`** · `NIOCore` と `NIOHTTP1` のみに依存するプロトコル層です。メッセージモデル、XML のエンコードとデコード、状態機械、`ChannelHandler` を提供し、クライアントとサーバーの両方で利用できます。接続の確立は呼び出し側が行います。
- **`NIOWebDAVAsync`** · async/await に対応した高水準のクライアント `WebDAVClient` を提供します。接続の再利用、HTTPS、Basic 認証と Digest 認証、ストリーミング転送に対応しています。

どちらのライブラリも Foundation に依存しません。

## Swift Package Manager でのインストール

Xcode で **File → Add Package Dependencies** を開き、`https://github.com/XY2006DATE/swift-nio-webdav.git` を入力します。最小バージョンを `0.1.0` に設定し、`NIOWebDAVAsync` を選択してください。

`Package.swift` を使う場合は、パッケージの `dependencies` 配列に次の項目を追加します。

```swift
.package(url: "https://github.com/XY2006DATE/swift-nio-webdav.git", from: "0.1.0")
```

アプリのターゲットの `dependencies` 配列にクライアントライブラリを追加します。

```swift
.product(name: "NIOWebDAVAsync", package: "swift-nio-webdav")
```

## クイックスタート（WebDAVClient）

```swift
import NIOWebDAVAsync

var config = WebDAVClient.Configuration(url: try WebDAVServerURL("https://cloud.example.com/dav"))
config.credentials = .password(username: "alice", password: "secret")

try await WebDAVClient.withClient(config) { client in
    for item in try await client.list("Photos") {
        print(item.isDirectory ? "d" : "-", item.size ?? 0, item.name)
    }

    let readme = try await client.download("readme.txt")              // サイズの上限までメモリに読み込む
    try await client.download("big.iso", offset: 0) { chunk in /* バックプレッシャーをかけながらチャンクごとに処理する */ }

    try await client.upload(.init(string: "hi"), to: "hello.txt")
    let chunk = readme
    let size = UInt64(chunk.readableBytes)
    try await client.upload(to: "big.bin", length: size) { writer in  // ストリーミングでアップロード
        try await writer.write(chunk)
    }

    try await client.makeDirectory("backup")
    try await client.move("hello.txt", to: "backup/hello.txt")
    try await client.copy("backup/", to: "backup2")
    try await client.delete("backup2/")
}
```

`withClient` を使わずにクライアントのライフサイクルを管理する場合は、`try WebDAVClient(config)` で生成し、使い終わったら `await client.close()` を呼び出します。

- **パス** · `url` を基準としたエンコード前の文字列です。漢字、空白、`%`、`#` はそのまま指定できます。`.` または `..` だけで構成されるパス要素は使えません。`WebDAVItem.path` はそのまま他のメソッドに渡せます。nginx の要件に合わせ、ディレクトリのパスは `/` で終わります。
- **エラー** · サーバーがエラーステータスを返すと、クライアントは型が `.unsuccessfulStatus` の `NIOWebDAVError` をスローします。ステータスコードは `error.status`、`DAV:error` の条件は `error.condition` で確認できます。一部のリソースだけで処理が失敗した場合は `.multistatusFailure` となり、詳細は `error.failures` に格納されます。
- **並行処理** · 複数のタスクでクライアントを共有できます。接続数の上限は `maximumConnections`（既定値は 4）で、超過分のリクエストはキューに入ります。タスクをキャンセルすると、該当するリクエストはすぐに中断されます。
- **上書き** · 既定では、転送先に同名のリソースがあると `move` と `copy` は HTTP 412 で失敗します。`upload` は既定で上書きします。
- **タイムアウト** · `responseTimeout`（既定値は 60 秒）は、リクエスト中にデータの送受信が途絶えてから待機する時間です。転送全体の所要時間に制限はありません。
- **ダウンロードの再開** · `download(_:offset:ifMatch:)` に前回の `etag` を渡すと、異なるバージョンのデータが混在するのを防げます。ダウンロードの途中で接続が切れるとエラーがスローされます。
- **その他のメソッド** · `info`、`exists`、`capabilities`、`quota`、`properties`、`updateProperties` も利用できます。任意のリクエストを送るには `send(_:)` を使います。

### 認証

- パスワード認証では、最初のリクエストにパスワードを含めません。サーバーからの認証要求に応じて Digest（MD5 または SHA-256）を優先し、利用できない場合は Basic を選びます。次回からはあらかじめ認証情報を送信します。`.bearer(token)` にも対応しています。
- **`http://` で Basic 認証を使うと、パスワードが平文で送信されます。** できる限り `https://` を使ってください。
- クライアントがリダイレクトに従うのは、GET や PROPFIND などの読み取り専用リクエストに限られます。転送先のスキーム、ホスト、ポートは元の URL と同じで、パスは設定済みの WebDAV ルート内にある必要があります。

### ストリーミングアップロード

アップロード用のクロージャは最大 1 回しか実行されません。パスワード認証が済んでいないときは、先に PROPFIND でログインします。アップロード時は `Expect: 100-continue` を送信し、サーバーの応答を待ってから本文を送ります。サーバーがこの仕組みに対応していないときは、`continueTimeout`（既定値は 1 秒）が経過すると本文の送信を開始します。

`length` に `nil` を渡すとチャンク転送符号化を使います。HTTP 411 を返すサーバーもあるため、サイズが分かる場合は正確なバイト数を指定してください。

### HTTPS

既定では、システムが信頼するルート証明書を使って検証します。自己署名証明書を使う場合は、`config.tlsConfiguration.trustRoots` に信頼するルート証明書を指定します。`url` が IP アドレスで、証明書にドメイン名が記載されている場合は、`config.serverHostname` にそのドメイン名を設定します。

### ロック

```swift
let lock = try await client.lock("report.docx", timeout: .seconds(600), owner: "alice")
try await client.upload(data, to: "report.docx", locks: [lock])   // locks を省略すると 423 Locked が返る
try await client.unlock(lock)
```

ロックは自動更新されません。`lock.timeout` を確認し、期限が切れる前に `refresh(_:timeout:)` を呼び出してください。

## 低水準 API（NIOWebDAV）

| コンポーネント | 役割 |
|---|---|
| `WebDAVRequest` / `WebDAVResponse` | リクエストとレスポンスを表す型。静的メソッドでリクエストを構築し、プロパティで `Depth`、`Destination`、`If`、`Lock-Token` などのヘッダーを読み書きします。 |
| `WebDAVPropfind` / `WebDAVPropertyUpdate` / `WebDAVLockInfo` | リクエスト本文の解析とシリアライズ |
| `WebDAVMultistatus` | HTTP 207 のレスポンス本文。よく使うプロパティに型付きでアクセスできます。 |
| `WebDAVLock` / `WebDAVIfHeader` | ロックと `If` ヘッダー |
| `WebDAVXMLElement` | 名前空間に対応した XML。パーサーは入れ子の深さを制限し、DTD を拒否して XXE 攻撃やエンティティ展開攻撃を防ぎます。 |
| `WebDAVPath` / `WebDAVTimestamp` | パスのパーセントエンコード、HTTP 日付、RFC 3339 形式のタイムスタンプ |
| `NIOWebDAVClientHandler` | クライアントのリクエストをキューに入れ、順番に送信してレスポンスと対応付けます。 |
| `NIOWebDAVServerCodec` | サーバー側で HTTP → `WebDAVRequest`、`WebDAVResponse` → HTTP の変換を行います。 |
| `NIOWebDAVError` | `NIOSSHError` と同様に拡張できるエラー型 |

次の例では、既存のイベントループグループ `group` を使い、パイプラインにハンドラーを直接追加します。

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

この層では、4xx や 5xx も通常のプロトコル応答として扱われ、future は成功します。これらをエラーとして扱うには `requireSuccess()` を呼び出してください。
リクエストとレスポンスの本文はメモリ上に保持されます。認証と再接続は呼び出し側が行います。

## サンプルプログラム

```bash
swift run NIOWebDAVServer /path/to/dir 8080
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 ls
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 put local.txt remote.txt
```

サンプルクライアントでは `info`、`get`、`rm`、`mv`、`cp`、`mkdir` も使えます。認証情報は環境変数 `WEBDAV_USER` と `WEBDAV_PASSWORD` で、TLS は `WEBDAV_CA_FILE` と `WEBDAV_TLS_HOSTNAME` で設定します。サーバー側では `--cert` と `--key` で HTTPS を有効にできます。同じ認証用の環境変数を設定するとログインが必須になります。

サンプルサーバーはイベントループ上でブロッキングファイル I/O を行い、ロックとカスタムプロパティをメモリにのみ保持します。デモとテストに限ってお使いください。

## テスト

```bash
swift test --parallel
```

macOS でシステムの Apache に `mod_dav` がインストールされている場合は、この Apache に対しても同じエンドツーエンドテストを Basic 認証と Digest 認証で 1 回ずつ実行します。

## 未実装の機能

- HTTP/2 と HTTP プロキシ
- サーバー側でのリクエスト本文のストリーミング処理（`NIOWebDAVServerCodec` にはサイズ制限があります）
- ACL（RFC 3744）、バージョン管理（RFC 3253）、CalDAV、CardDAV
