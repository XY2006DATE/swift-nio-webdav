# swift-nio-webdav

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · **Русский** · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

Реализация WebDAV (RFC 4918) на базе [SwiftNIO](https://github.com/apple/swift-nio). За основу структуры проекта взят [swift-nio-ssh](https://github.com/apple/swift-nio-ssh).

> Это независимый проект, не связанный с Apple или проектом SwiftNIO.

Пакет содержит две библиотеки.

- **`NIOWebDAV`** реализует протокольный уровень и зависит только от `NIOCore` и `NIOHTTP1`. Библиотека предоставляет модели сообщений, средства кодирования и декодирования XML, конечные автоматы и `ChannelHandler` для клиента и сервера. Соединение устанавливает вызывающий код.
- **`NIOWebDAVAsync`** предоставляет высокоуровневый клиент `WebDAVClient` с поддержкой async/await. Он повторно использует соединения и поддерживает HTTPS, аутентификацию Basic и Digest, а также потоковую передачу данных.

Обе библиотеки работают без Foundation.

## Установка через Swift Package Manager

В Xcode выберите **File → Add Package Dependencies** и введите `https://github.com/XY2006DATE/swift-nio-webdav.git`. Укажите минимальную версию `0.1.0` и выберите `NIOWebDAVAsync`.

В файле `Package.swift` добавьте следующую строку в массив `dependencies` пакета.

```swift
.package(url: "https://github.com/XY2006DATE/swift-nio-webdav.git", from: "0.1.0")
```

Добавьте клиентскую библиотеку в массив `dependencies` целевого модуля приложения.

```swift
.product(name: "NIOWebDAVAsync", package: "swift-nio-webdav")
```

## Быстрый старт (WebDAVClient)

```swift
import NIOWebDAVAsync

var config = WebDAVClient.Configuration(url: try WebDAVServerURL("https://cloud.example.com/dav"))
config.credentials = .password(username: "alice", password: "secret")

try await WebDAVClient.withClient(config) { client in
    for item in try await client.list("Photos") {
        print(item.isDirectory ? "d" : "-", item.size ?? 0, item.name)
    }

    let readme = try await client.download("readme.txt")              // Прочитать в память с ограничением размера
    try await client.download("big.iso", offset: 0) { chunk in /* Обрабатывать блоки с обратным давлением */ }

    try await client.upload(.init(string: "hi"), to: "hello.txt")
    let chunk = readme
    let size = UInt64(chunk.readableBytes)
    try await client.upload(to: "big.bin", length: size) { writer in  // Потоковая отправка
        try await writer.write(chunk)
    }

    try await client.makeDirectory("backup")
    try await client.move("hello.txt", to: "backup/hello.txt")
    try await client.copy("backup/", to: "backup2")
    try await client.delete("backup2/")
}
```

Если вы хотите самостоятельно управлять временем жизни клиента, создайте его с помощью `try WebDAVClient(config)` и в конце вызовите `await client.close()`. Метод `withClient` делает это автоматически.

- **Пути** задаются относительно `url` в виде строк без предварительного кодирования. Китайские иероглифы, пробелы, `%` и `#` можно указывать напрямую. Компоненты пути `.` и `..` недопустимы. Передавайте `WebDAVItem.path` другим методам без изменений. Пути к каталогам заканчиваются на `/` в соответствии с требованиями nginx.
- **Ошибки.** Если сервер возвращает код ошибки, клиент выдаёт `NIOWebDAVError` типа `.unsuccessfulStatus`. Код статуса доступен в `error.status`, условие из `DAV:error` — в `error.condition`. При сбое лишь для части ресурсов тип ошибки — `.multistatusFailure`, подробности доступны в `error.failures`.
- **Параллельные запросы.** Несколько задач могут работать с одним клиентом. Одновременно открывается до `maximumConnections` соединений (по умолчанию 4). Остальные запросы ждут в очереди. При отмене задачи соответствующий запрос прерывается немедленно.
- **Перезапись.** Если целевой ресурс уже существует, по умолчанию `move` и `copy` завершаются с ошибкой HTTP 412, а `upload` перезаписывает ресурс.
- **Тайм-аут.** Параметр `responseTimeout` (по умолчанию 60 секунд) задаёт предельное время без отправки и получения данных в ходе запроса. Общая длительность передачи не ограничена.
- **Возобновление скачивания.** Передайте прежний `etag` в `download(_:offset:ifMatch:)`, чтобы не смешать данные разных версий файла. Обрыв соединения до завершения скачивания приводит к ошибке.
- **Другие методы.** Доступны также `info`, `exists`, `capabilities`, `quota`, `properties` и `updateProperties`. Для произвольных запросов используйте `send(_:)`.

### Аутентификация

- При входе по паролю клиент отправляет первый запрос без пароля. Из предложенных сервером схем он предпочитает Digest (MD5 или SHA-256), затем Basic. В последующие запросы клиент сразу включает данные для аутентификации. Также поддерживается `.bearer(token)`.
- **При использовании Basic по `http://` пароль передаётся открытым текстом.** По возможности используйте `https://`.
- Клиент следует перенаправлениям только для запросов на чтение, например GET и PROPFIND. Новый URL должен сохранять исходные схему, хост и порт, а путь должен оставаться в пределах настроенного корневого каталога WebDAV.

### Потоковая отправка данных

Замыкание для отправки данных выполняется не более одного раза. Если аутентификация по паролю ещё не пройдена, клиент сначала выполняет вход с помощью PROPFIND. При отправке он передаёт заголовок `Expect: 100-continue` и ждёт подтверждения сервера. Если сервер не поддерживает этот механизм, клиент ждёт `continueTimeout` (по умолчанию 1 секунду), а затем передаёт тело запроса.

При значении `nil` для `length` используется передача по частям (chunked). Некоторые серверы отклоняют такие запросы с кодом HTTP 411, поэтому указывайте точный размер в байтах, если он известен.

### HTTPS

По умолчанию клиент проверяет сертификат по системному хранилищу доверенных корневых сертификатов. Для самоподписанного сертификата укажите доверенный корневой сертификат в `config.tlsConfiguration.trustRoots`. Если в `url` указан IP-адрес, а в сертификате — доменное имя, задайте это имя в `config.serverHostname`.

### Блокировки

```swift
let lock = try await client.lock("report.docx", timeout: .seconds(600), owner: "alice")
try await client.upload(data, to: "report.docx", locks: [lock])   // Без locks сервер вернёт 423 Locked
try await client.unlock(lock)
```

Блокировки не продлеваются автоматически. Проверьте `lock.timeout` и вызовите `refresh(_:timeout:)` до истечения срока блокировки.

## Низкоуровневый API (NIOWebDAV)

| Компонент | Назначение |
|---|---|
| `WebDAVRequest` / `WebDAVResponse` | Модели запроса и ответа. Статические методы создают запросы, а свойства позволяют читать и задавать заголовки `Depth`, `Destination`, `If`, `Lock-Token` и другие. |
| `WebDAVPropfind` / `WebDAVPropertyUpdate` / `WebDAVLockInfo` | Разбор и сериализация тел запросов |
| `WebDAVMultistatus` | Тело ответа HTTP 207 с типизированным доступом к распространённым свойствам |
| `WebDAVLock` / `WebDAVIfHeader` | Блокировки и заголовок `If` |
| `WebDAVXMLElement` | XML с поддержкой пространств имён. Парсер ограничивает глубину вложенности и отклоняет DTD для защиты от XXE и атак с использованием раскрытия сущностей. |
| `WebDAVPath` / `WebDAVTimestamp` | Процентное кодирование путей, даты HTTP и метки времени в формате RFC 3339 |
| `NIOWebDAVClientHandler` | Ставит запросы клиента в очередь, отправляет их по одному и сопоставляет с ответами |
| `NIOWebDAVServerCodec` | Преобразования на сервере HTTP → `WebDAVRequest` и `WebDAVResponse` → HTTP |
| `NIOWebDAVError` | Расширяемый тип ошибок по образцу `NIOSSHError` |

В этом примере обработчик добавляется непосредственно в конвейер канала с использованием существующей группы циклов событий `group`.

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

На этом уровне ответы 4xx и 5xx считаются обычными ответами протокола, поэтому future завершается успешно. Чтобы обрабатывать их как ошибки, вызовите `requireSuccess()`.
Тела запросов и ответов буферизуются в памяти. За аутентификацию и повторное подключение отвечает вызывающий код.

## Примеры программ

```bash
swift run NIOWebDAVServer /path/to/dir 8080
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 ls
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 put local.txt remote.txt
```

Клиент из примера также поддерживает команды `info`, `get`, `rm`, `mv`, `cp` и `mkdir`. Для учётных данных используйте переменные окружения `WEBDAV_USER` и `WEBDAV_PASSWORD`, для настройки TLS — `WEBDAV_CA_FILE` и `WEBDAV_TLS_HOSTNAME`. На сервере флаги `--cert` и `--key` включают HTTPS. Чтобы сделать вход обязательным, задайте на сервере те же переменные с учётными данными.

Сервер из примера выполняет блокирующие файловые операции в цикле событий и хранит блокировки и пользовательские свойства только в памяти. Используйте его только для демонстраций и тестов.

## Тесты

```bash
swift test --parallel
```

Если в macOS установлен системный Apache с модулем `mod_dav`, тот же набор сквозных тестов дополнительно запускается на этом сервере дважды, с аутентификацией Basic и Digest по очереди.

## Пока не реализовано

- HTTP/2 и HTTP-прокси
- Потоковое чтение тела запроса на сервере (`NIOWebDAVServerCodec` ограничивает размер тела)
- ACL (RFC 3744), управление версиями (RFC 3253), CalDAV и CardDAV
