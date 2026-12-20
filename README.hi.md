# swift-nio-webdav

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · **हिन्दी**

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

यह पैकेज [SwiftNIO](https://github.com/apple/swift-nio) पर आधारित WebDAV (RFC 4918) का कार्यान्वयन है। प्रोजेक्ट की संरचना [swift-nio-ssh](https://github.com/apple/swift-nio-ssh) के आधार पर बनाई गई है।

> यह एक स्वतंत्र प्रोजेक्ट है। इसका Apple या SwiftNIO प्रोजेक्ट से कोई संबंध नहीं है।

इस पैकेज में दो लाइब्रेरी हैं।

- **`NIOWebDAV`** प्रोटोकॉल की परत को लागू करती है और केवल `NIOCore` व `NIOHTTP1` पर निर्भर है। इसमें क्लाइंट और सर्वर दोनों के लिए संदेश मॉडल, XML एन्कोडिंग और डिकोडिंग, स्टेट मशीन और `ChannelHandler` मिलते हैं। कनेक्शन आपको स्वयं स्थापित करना होता है।
- **`NIOWebDAVAsync`** में async/await पर आधारित उच्च-स्तरीय क्लाइंट `WebDAVClient` मिलता है। यह मौजूदा कनेक्शन का दोबारा इस्तेमाल करता है और HTTPS, Basic व Digest प्रमाणीकरण तथा स्ट्रीमिंग के ज़रिए डेटा ट्रांसफ़र का समर्थन करता है।

दोनों लाइब्रेरी Foundation के बिना काम करती हैं।

## Swift Package Manager से इंस्टॉल करना

Xcode में **File → Add Package Dependencies** चुनें और `https://github.com/XY2006DATE/swift-nio-webdav.git` डालें। न्यूनतम संस्करण `0.1.0` तय करें और `NIOWebDAVAsync` चुनें।

अगर आप `Package.swift` का इस्तेमाल करते हैं, तो पैकेज के `dependencies` ऐरे में यह प्रविष्टि जोड़ें।

```swift
.package(url: "https://github.com/XY2006DATE/swift-nio-webdav.git", from: "0.1.0")
```

ऐप के टारगेट के `dependencies` ऐरे में क्लाइंट लाइब्रेरी जोड़ें।

```swift
.product(name: "NIOWebDAVAsync", package: "swift-nio-webdav")
```

## शुरुआत करें (WebDAVClient)

```swift
import NIOWebDAVAsync

var config = WebDAVClient.Configuration(url: try WebDAVServerURL("https://cloud.example.com/dav"))
config.credentials = .password(username: "alice", password: "secret")

try await WebDAVClient.withClient(config) { client in
    for item in try await client.list("Photos") {
        print(item.isDirectory ? "d" : "-", item.size ?? 0, item.name)
    }

    let readme = try await client.download("readme.txt")              // तय आकार सीमा तक मेमोरी में पढ़ें
    try await client.download("big.iso", offset: 0) { chunk in /* बैकप्रेशर के साथ एक बार में एक खंड प्रोसेस करें */ }

    try await client.upload(.init(string: "hi"), to: "hello.txt")
    let chunk = readme
    let size = UInt64(chunk.readableBytes)
    try await client.upload(to: "big.bin", length: size) { writer in  // स्ट्रीम के ज़रिए अपलोड करें
        try await writer.write(chunk)
    }

    try await client.makeDirectory("backup")
    try await client.move("hello.txt", to: "backup/hello.txt")
    try await client.copy("backup/", to: "backup2")
    try await client.delete("backup2/")
}
```

अगर आप क्लाइंट का जीवनकाल ख़ुद नियंत्रित करना चाहते हैं, तो उसे `try WebDAVClient(config)` से बनाएँ और काम पूरा होने पर `await client.close()` कॉल करें। `withClient` ये दोनों काम अपने आप करता है।

- **पथ** `url` के सापेक्ष होते हैं। स्ट्रिंग को पहले से एन्कोड करने की ज़रूरत नहीं है। चीनी अक्षर, स्पेस, `%` और `#` सीधे लिख सकते हैं। पथ में `.` या `..` अलग खंड के रूप में स्वीकार नहीं किए जाते। `WebDAVItem.path` को बिना बदले दूसरे मेथड में दे सकते हैं। nginx की आवश्यकता के अनुसार डायरेक्टरी का पथ `/` पर ख़त्म होता है।
- **त्रुटियाँ** जब सर्वर त्रुटि का स्टेटस कोड भेजता है, तो क्लाइंट `.unsuccessfulStatus` प्रकार की `NIOWebDAVError` देता है। स्टेटस कोड `error.status` में और `DAV:error` की शर्त `error.condition` में मिलती है। अगर केवल कुछ संसाधनों पर कार्रवाई विफल हो, तो त्रुटि का प्रकार `.multistatusFailure` होता है और विवरण `error.failures` में मिलता है।
- **एक साथ कई अनुरोध** कई टास्क एक ही क्लाइंट का इस्तेमाल कर सकते हैं। एक समय में अधिकतम `maximumConnections` कनेक्शन खुलते हैं (डिफ़ॉल्ट 4)। बाक़ी अनुरोध कतार में रहते हैं। टास्क रद्द करने पर उससे जुड़ा अनुरोध तुरंत रुक जाता है।
- **ओवरराइट** डिफ़ॉल्ट रूप से अगर गंतव्य पर संसाधन पहले से मौजूद है, तो `move` और `copy` HTTP 412 के साथ विफल होते हैं। `upload` डिफ़ॉल्ट रूप से मौजूदा संसाधन को ओवरराइट करता है।
- **टाइमआउट** `responseTimeout` (डिफ़ॉल्ट 60 सेकंड) तय करता है कि किसी अनुरोध के दौरान डेटा का आदान-प्रदान रुकने पर क्लाइंट कितनी देर इंतज़ार करेगा। ट्रांसफ़र की कुल अवधि पर यह सीमा लागू नहीं होती।
- **डाउनलोड फिर से शुरू करना** दो अलग-अलग संस्करणों के डेटा को मिलने से रोकने के लिए `download(_:offset:ifMatch:)` में पिछला `etag` दें। डाउनलोड पूरा होने से पहले कनेक्शन टूटने पर त्रुटि मिलती है।
- **अन्य मेथड** में `info`, `exists`, `capabilities`, `quota`, `properties` और `updateProperties` शामिल हैं। अपना अनुरोध भेजने के लिए `send(_:)` इस्तेमाल करें।

### प्रमाणीकरण

- पासवर्ड से प्रमाणीकरण करते समय क्लाइंट पहला अनुरोध बिना पासवर्ड के भेजता है। सर्वर जिन तरीकों का विकल्प देता है, उनमें क्लाइंट पहले Digest (MD5 या SHA-256) और फिर Basic को प्राथमिकता देता है। बाद के अनुरोधों में वह प्रमाणीकरण की जानकारी पहले ही भेज देता है। `.bearer(token)` का भी समर्थन है।
- **`http://` पर Basic प्रमाणीकरण में पासवर्ड बिना एन्क्रिप्शन के भेजा जाता है।** जहाँ संभव हो, `https://` इस्तेमाल करें।
- क्लाइंट केवल GET और PROPFIND जैसे पढ़ने वाले अनुरोधों के लिए रीडायरेक्ट का अनुसरण करता है। नए URL की स्कीम, होस्ट और पोर्ट मूल URL जैसे ही होने चाहिए। पथ कॉन्फ़िगरेशन में तय WebDAV रूट के भीतर होना चाहिए।

### स्ट्रीमिंग अपलोड

अपलोड के लिए दिया गया क्लोज़र अधिकतम एक बार चलता है। अगर पासवर्ड से प्रमाणीकरण बाक़ी है, तो क्लाइंट पहले PROPFIND से लॉग इन करता है। अपलोड के समय वह `Expect: 100-continue` भेजकर सर्वर की पुष्टि का इंतज़ार करता है। अगर सर्वर इस सुविधा का समर्थन नहीं करता, तो क्लाइंट अनुरोध की बॉडी भेजने से पहले `continueTimeout` (डिफ़ॉल्ट 1 सेकंड) तक प्रतीक्षा करता है।

`length` का मान `nil` होने पर डेटा खंडों में भेजा जाता है (chunked transfer encoding)। कुछ सर्वर ऐसे अनुरोधों को HTTP 411 के साथ अस्वीकार करते हैं। अगर आकार पता है, तो बाइट की सही संख्या दें।

### HTTPS

डिफ़ॉल्ट रूप से क्लाइंट सिस्टम के विश्वसनीय रूट प्रमाणपत्रों की मदद से प्रमाणपत्र की जाँच करता है। स्व-हस्ताक्षरित प्रमाणपत्र के लिए विश्वसनीय रूट प्रमाणपत्र `config.tlsConfiguration.trustRoots` में सेट करें। अगर `url` में IP पता और प्रमाणपत्र में डोमेन नाम है, तो `config.serverHostname` में वही डोमेन नाम दें।

### लॉक

```swift
let lock = try await client.lock("report.docx", timeout: .seconds(600), owner: "alice")
try await client.upload(data, to: "report.docx", locks: [lock])   // locks न देने पर 423 Locked मिलता है
try await client.unlock(lock)
```

लॉक की अवधि अपने आप नहीं बढ़ती। `lock.timeout` जाँचें और अवधि ख़त्म होने से पहले `refresh(_:timeout:)` कॉल करें।

## निम्न-स्तरीय API (NIOWebDAV)

| घटक | काम |
|---|---|
| `WebDAVRequest` / `WebDAVResponse` | अनुरोध और प्रतिक्रिया के मॉडल। स्टैटिक मेथड अनुरोध बनाते हैं। प्रॉपर्टी के ज़रिए `Depth`, `Destination`, `If` और `Lock-Token` जैसे हेडर पढ़ और लिख सकते हैं। |
| `WebDAVPropfind` / `WebDAVPropertyUpdate` / `WebDAVLockInfo` | अनुरोध की बॉडी को पार्स और सीरियलाइज़ करना |
| `WebDAVMultistatus` | HTTP 207 की प्रतिक्रिया की बॉडी। आम तौर पर इस्तेमाल होने वाली प्रॉपर्टी को उनके निर्धारित डेटा टाइप में पढ़ सकते हैं। |
| `WebDAVLock` / `WebDAVIfHeader` | लॉक और `If` हेडर |
| `WebDAVXMLElement` | नेमस्पेस का समर्थन करने वाला XML। पार्सर नेस्टिंग की गहराई सीमित रखता है और XXE व एंटिटी विस्तार के ज़रिए होने वाले हमलों से बचने के लिए DTD अस्वीकार करता है। |
| `WebDAVPath` / `WebDAVTimestamp` | पथ की प्रतिशत एन्कोडिंग, HTTP की तारीख़ें और RFC 3339 टाइमस्टैम्प |
| `NIOWebDAVClientHandler` | क्लाइंट के अनुरोधों को कतार में रखता है, एक-एक करके भेजता है और हर प्रतिक्रिया को उसके अनुरोध से मिलाता है। |
| `NIOWebDAVServerCodec` | सर्वर पर HTTP → `WebDAVRequest` और `WebDAVResponse` → HTTP रूपांतरण |
| `NIOWebDAVError` | `NIOSSHError` की तरह विस्तार योग्य त्रुटि प्रकार |

इस उदाहरण में मौजूदा इवेंट लूप समूह `group` का इस्तेमाल करके हैंडलर को सीधे पाइपलाइन में जोड़ा गया है।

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

इस स्तर पर 4xx और 5xx भी प्रोटोकॉल की सामान्य प्रतिक्रियाएँ हैं, इसलिए future सफलतापूर्वक पूरा होता है। इन्हें त्रुटि मानने के लिए `requireSuccess()` कॉल करें।
अनुरोध और प्रतिक्रिया की बॉडी मेमोरी में रखी जाती है। प्रमाणीकरण और दोबारा कनेक्शन स्थापित करने का काम कॉल करने वाले कोड का है।

## उदाहरण प्रोग्राम

```bash
swift run NIOWebDAVServer /path/to/dir 8080
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 ls
```

```bash
swift run NIOWebDAVClient http://127.0.0.1:8080 put local.txt remote.txt
```

उदाहरण के क्लाइंट में `info`, `get`, `rm`, `mv`, `cp` और `mkdir` कमांड भी उपलब्ध हैं। खाते की जानकारी के लिए `WEBDAV_USER` और `WEBDAV_PASSWORD` एनवायरनमेंट वेरिएबल सेट करें। TLS के लिए `WEBDAV_CA_FILE` और `WEBDAV_TLS_HOSTNAME` का इस्तेमाल करें। सर्वर पर `--cert` और `--key` से HTTPS चालू करें। लॉग इन अनिवार्य करने के लिए सर्वर पर भी खाते के वही वेरिएबल सेट करें।

उदाहरण का सर्वर इवेंट लूप पर ब्लॉकिंग फ़ाइल I/O करता है और लॉक व कस्टम प्रॉपर्टी केवल मेमोरी में रखता है। इसका उपयोग सिर्फ़ डेमो और परीक्षण के लिए करें।

## परीक्षण

```bash
swift test --parallel
```

अगर macOS में सिस्टम के Apache के साथ `mod_dav` इंस्टॉल है, तो उसी Apache सर्वर पर भी यही एंड-टू-एंड परीक्षण दो बार चलते हैं, एक बार Basic और एक बार Digest प्रमाणीकरण के साथ।

## अभी उपलब्ध नहीं हैं

- HTTP/2 और HTTP प्रॉक्सी
- सर्वर पर अनुरोध की बॉडी की स्ट्रीमिंग (`NIOWebDAVServerCodec` में आकार की सीमा है)
- ACL (RFC 3744), संस्करण नियंत्रण (RFC 3253), CalDAV और CardDAV
