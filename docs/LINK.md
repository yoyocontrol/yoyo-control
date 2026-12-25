# uu Link：手机 ↔ 电脑的 UDP 通道

手机和电脑之间一条加密的 UDP 连接，专为远程控制做：画面、声音、指针走不可靠的数据报（丢了就不等），输入、控制消息、
接口请求走可靠的流。底层是 iroh（QUIC + 多路径 + 打洞 + 中继也是一条 QUIC 路径，Ed25519 原始公钥的 TLS 1.3），上面的
会话协议、数据报通道、拥塞控制、统计是 uu 自己的。一份 Rust 代码，Swift 和 Kotlin（UniFFI）、Node（napi-rs）各包一层。浏览器拨不了 QUIC：
同一个会话协议和媒体层还跑在第二种传输 WebRTC（`rtc`，下面「WebRTC」）上，服务端的会话从同一个监听出来。

Link 是远程访问唯一的门（`REMOTE.md`）：手机 App 走 QUIC，浏览器走 WebRTC，配对也在它上做；直连不上时经 uu 的中继 relay1（`RELAY.md`）。本机 socket 照旧是 HTTP（`LOCAL-API.md`）。

```
link/                     Rust workspace（Cargo.lock 提交；rust-toolchain.toml 固定 1.96）
  core/   uu-link           端点、身份绑定、会话（控制、RPC、数据报通道）、MediaCc、守卫、路径、统计
  media/  uu-link-media     画面 / 声音 / 输入的无 I/O 状态机（FEC、NACK、组帧、码率），会话里的通道 1–5
  tunnel/ uu-link-tunnel    出口的客户端那一半：系统的 VPN 接口给的 IP 包 ⇄ 出口的流（「出口」里的「隧道」）
  ffi/    uu-link-ffi       UniFFI → Swift（静态库）、Kotlin（Android 的 .so）
  node/   uu-link-node      napi-rs → Node（.node）
  wasm/   uu-link-wasm      wasm-bindgen → 浏览器（客户端媒体层 ClientMedia）
  tools/  uu-link-netem     UDP 损伤代理；uu-link-probe：serve / dial（QUIC）、serve-rtc / dial-rtc（WebRTC）实测
  vendor/sctp-proto        str0m 的 SCTP（crates.io 0.10.8）加 uu 的补丁（「WebRTC」）
  vendor/noq-proto         iroh 底下的 QUIC（crates.io 1.4.0）加 uu 的补丁（「拥塞控制」里的「noq 的补丁」）
scripts/link-apple.sh     YoyoLinkFFI.xcframework + Swift 绑定
scripts/link-android.sh   Android 的 libuu_link_ffi.so + Kotlin 绑定
android/link              Android 库（AAR，Kotlin 包 com.yoyocontrol.link）
ios/YoyoKit/Sources/YoyoLink   Swift 包装（根 Package.swift 的 YoyoLink）
packages/link             @yoyocontrol/link（TypeScript 包装 + 预编译的 .node）
packages/link-web         @yoyocontrol/link-web（浏览器：WebRTC 上的会话 + .wasm 的媒体层）
```

## 身份与信任

- 服务端的身份：P-256 钥匙，`fp = "sha256:" + hex(SHA-256(04‖X‖Y))`（`REMOTE.md`「身份」），配对链接里给出、手机和浏览器钉住它。
- **Link 钥匙**：Ed25519 私钥 32 字节，存 `<home>/link-key`（0600），第一次启动时生成，只随身份一起换。它的公钥就是
  endpoint id（64 位十六进制）。`load_or_create_link_key(path)` 做这件事：文件长度不对就报错，不会悄悄换掉。
- **绑定**：身份钥匙对 Link 钥匙的签名。

  ```json
  {"id": "<hex(ed25519 公钥)>", "key": "<b64(P-256 公钥 65 字节)>", "sig": "<b64(r‖s 64 字节)>"}
  ```

  `sig` = ECDSA-P256-SHA256，签的是字节串 `"yoyocontrol-link-v1:"` ‖ Ed25519 公钥（32 个原始字节）。签名用身份文件里
  97 字节的 X9.63 私钥（04‖X‖Y‖D）。服务端在配对链接（`REMOTE.md`「配对」）、`GET /status` 的 `link`（另带 `port`、`relays`、`direct`）和
  信令服务的控制连接 `{"type":"link", …}`（`RELAY.md`）里发布它。
- 客户端：核对 `SHA-256(key) == fp`（钉住的指纹，大小写、首尾空白不计较）和签名，然后只认 `id`。对不上就是硬失败。
- **客户端钥匙**：每次安装随机一把（iOS 放钥匙串）。服务端在 `hello` 的认证里拿到它（`AuthRequest.client_key`）：
  设备令牌第一次成功 `welcome` 时绑定到这把钥匙，之后同一令牌换了钥匙就 `unauthorized`（直到重新配对）。绑定存在
  服务端自己的设备库里，Link 只负责把钥匙交给认证回调。
- ALPN `yoyo-link/1`。QUIC 握手之后的一切都是端到端加密，中继只看到密文。

## 端点、地址、路径

- 服务端绑 UDP `0.0.0.0:<端口>` 和 `[::]:<端口>`（IPv6 绑不上不算错）。uu 的 Mac 和 Linux 用 47820/udp，嵌入方自己选。
  iroh 自带的端口映射只在它的网络探测（net report）之后才映射，而那要有中继；中继列表为空时它从不映射。所以端口映射由 App
  做（Mac：远程访问那套 `PortMapper`，UDP），把路由器给的公网 `ip:port` 交给端点（`add_external_addr`），它就和本机地址一样进
  `direct`、进打洞；映射没了或换了就 `remove_external_addr`。`EndpointConfig.portmapper` 仍可打开 iroh 自己的（Mac 服务端关着它：
  两个映射器抢同一个端口的条目）。
- 没有 DNS / pkarr 查找；中继只用配置的列表（可以为空：只走直连，也打不了洞——打洞的信令经中继）。uu 自己的中继是
  `https://relay1.yoyocontrol.com/`（`relay/iroh/`，iroh 官方的 `iroh-relay`，版本同 `link/Cargo.lock` 的 iroh；OVH 美西的一台 VPS，
  不限流量）：Mac / Linux 服务端的默认 `relays`、手机端点的默认中继都是它；中继只见密文，QUIC 握手仍是端到端。
  实测（2026-11-04，Mac 在温尼伯）：经它的会话 RTT ≈ 80 ms，8 Mbps 数据报 0 丢，8 MiB 下载 49 Mbps。
  中继的 URL 可以带两个查询参数，都不算它地址的一部分（地址是去掉查询的 URL，绑定里、两端都一样）：`token=<令牌>`（中继的
  访问令牌）和 `quic=<端口>`（它的地址探测在哪个 UDP 端口；不写是 iroh 的 7842，`quic=0` = 这个中继没有探测）。**一台机器上的
  第二个中继只能把探测放在别的端口，那就必须写 `quic=`**：不写时端点去问 7842，那是另一个中继，证书名对不上，探测失败——
  端点不知道自己的公网地址，没有端口映射的两端之间就打不了洞，会话一直走中继。2026-12-15 实测就是这样（探测在 7843 的
  中继，URL 没写端口）：`udp_v4: false`，会话停在 `relay`；写上 `quic=7843` 后 2 s 内 `relay → punched`，同一条路上 32 MiB
  下载 109 → 127 Mbps，4 条并行 206 → 417 Mbps（中继那段是 TCP）。
- `addr_info()` = `{id, relays, direct}`：本机网卡地址、路由器映射、对端观察到的地址；`watch_addr` 在变化时通知。
- 客户端拨 `{id, relays, direct}`：`direct` 是服务端发布的地址 + 配对链接里的。iroh 同时试、打洞、保留多条路径，
  数据走哪条由 Link 自己的选路（`path::LinkPathSelector`，两端都装）定：中继只在没有别的路时用；IP 路径比 RTT，**局域网的
  路径算快 30 ms**（`LAN_RTT_ADVANTAGE`），IPv6 快 3 ms，同一档里新的要快 5 ms 才换（这两条同 iroh 自带的）。为什么：手机和电脑
  在同一个 Wi-Fi 时，经路由器映射的公网地址绕一圈回来（hairpin）的那条和局域网那条 RTT 差不多，iroh 自带的选路谁先量出来就
  一直用谁。2026-12-16 手机上连开四次，后两次停在 hairpin 上：起步按外网的 3.5 Mbps（局域网是 12 Mbps），50 KB 的关键帧按
  5.5 Mbps 节奏发了 80 ms，路由器的 NAT 丢了 11 % 的包、要了一次恢复。局域网那条真的坏了（慢 30 ms 以上）才让给公网的。
- 网络变了（iOS 的 `NWPathMonitor` 每次更新）就调 `network_changed(iface)`：立刻重新探测地址和路径；`iface` 记进统计。
- 保活：连接 5 s、每条路径 5 s；空闲 20 s 断开。连接死了会话就结束，由上层的连接器重新竞速。正在用的那条路不通、别的路还通时，
  约 1.3 s 换过去，不等这些（下面「直连不通时换路」）。
- 路径分类（日志、界面）：

  | 值 | 含义 |
  | --- | --- |
  | `relay` | 经中继 |
  | `lan` | 对端地址是私有 / 链路本地 / 回环 / ULA（fc00::/7）|
  | `direct` | 公网地址，且是客户端拨过的（服务端：连接最初来的那个地址）；同一公网 IP 换了端口也算 |
  | `punched` | 公网地址，打洞得来的 |

  另有客户端的网卡 `wifi` / `cellular` / `wired` / `other`（App 告诉 Link）。100.64/10（CGNAT、Tailscale）按公网算。

### 直连不通时换路

iroh 只在一条路打开或关掉时重新选路，而一条不出声的路要等 15 s 的空闲超时才关：局域网直连突然不通时，画面停十几秒，
中继那条明明一直开着。所以 noq 里加了一层看守（`link/vendor/noq-proto/src/connection/path_watch.rs`，「拥塞控制」里 noq 的补丁
之一），由 `MediaCc::path_watch` 打开：

- **起疑**：正在带数据的路，发出去的包 0.5 s 没有回应、这期间也什么都没收到。从这时起每 0.2 s 在每条路上各问一次。问用
  PATH_CHALLENGE，不用 PING：noq 把所有路的 ACK 都放在它自己首选的那条路上回，首选的正是坏的那条，中继就显得也不通；
  PATH_CHALLENGE 必须在原路回答，旧版本的对端也一样。问和答不受拥塞窗口限制（断过之后窗口里塞满了丢掉的画面，答不出来就会
  被当成还没通）。
- **放弃**：静了 1.2 s（至少 3 个 PTO，最多 3 s），**而且**另一条路在回答、在它回答之后这条又被问了 0.4 s 还是没声音。关掉这条路，
  PATH_ABANDON 从另一条路告诉对端，两端的 iroh 各自改选。只要一端有看守就行：对端是旧版本也跟着换。
- **不动**：哪条路都不回答（没有中继、整个 Wi-Fi 停了、App 被挂起）就和以前一样等；检查本身晚了 0.4 s 以上（进程被挂起过）就重新数。
- **回去**：一条最近 5 分钟内坏过的地址再通时先考察，只问不带数据，也不告诉 iroh（`Established` 事件压着）：连续 3 s 每次都答
  才放行，中间有 1 s 没答就重新数；接连再坏，考察期翻倍（3、6、12……最多 60 s）。所以不会在两条路之间来回跳。什么时候再去试直连
  还是 iroh 定的：网络变了马上试，否则每 60 s 一次。考察中的路丢包不算会话的持续拥塞（不然码率会被它拉到底）。
- **耗电和流量**：没开视频流时不主动问，只在发出去的东西没有回应时才查；开着视频流而路上安静时，每 0.5 s 一个 PING。谁都不答时
  3 s 后降到每秒一次。
- `EndpointConfig.path_watch`（Rust，默认开）关掉它，测试拿来和以前比；FFI 没有这一项。

实测（`link/core/tests/failover.rs`：直连经一个能掐断的 UDP 代理，中继在本机；60 fps 的画面数据，直连全丢到画面重新动起来）：
以前 15.0 s，现在 1.3 s；一端是旧版本（哪一端都行）1.3 s；只断去客户端的方向、画面静止时断，都是 1.3 s 换过去。断 200–800 ms、30 % 丢包、
150 ms 抖动、静止画面、两条路一起停 1.5 / 3 / 6 s 都不换路。没有中继、断 8 s：和以前一样，通了之后 0.3–3.5 s 画面回来
（取决于重传定时器正好走到哪）。

已知的限度：断的那一刻会话上没有开着的中继路径时（服务端还没连上它的中继），要等它开了才有地方换；拨的是服务端自己不发布的地址
（手填的），坏了之后这个会话里不再试它（iroh 只试对端发布的）。

**日志**（两端都记；客户端的行还随下一份 `link.stats` 的 `pathLog` 送到服务端，记成 `link[phone] …`，这样一份日志里有断开的两头。
`pathLog` 是字符串数组，最多 8 条、每条 300 字；旧服务端不认识就忽略）。只有地址和网卡名，没有钥匙和令牌：

```
link[server] path: lan (<地址>) is silent; last received: lan (<地址>) 1.0 s ago, relay (<URL>) 0.1 s ago
link[server] path: lan (<地址>) → relay (<URL>): no answer for 1.3 s, another path answers; last received: …
link[server] path: one that failed answers again, watched for 3.0 s before it is used
link[server] path: it answers steadily, may be used again
link[server] network: utun5 went away
link[phone]: network: wifi en0+pdp_ip0 ipv4 ipv6
```

`last received` 是每条路最后一次收到包到现在多久：两头一对就知道是哪个方向断的。换路的原因还有 `the peer gave it up`（对端先放弃的）、
`nothing received for …`（空闲超时）、`a better path opened`、`first path`。`network:` 是这台机器的网卡来去、地址和默认路由变化（iroh 用的同一个
`netwatch`），`the app reports a change` 是 App 调了 `network_changed`；最后一行是 iOS 的 `NWPathMonitor` 说的（只进手机自己的日志）。

**还不知道的**：2026-12-24 现场的几次断开（22:33–23:40，Mac 和手机在同一个 Wi-Fi），每次都在 Mac 上一个虚拟网卡（多半是 `utun5`）
出现或消失后 1–2 s 内开始，常常在它下一次变化后恢复；没有网卡变化的会话没有断。断着的时候中继一直通，Wi-Fi 信号正常。iroh 把任何
网卡的来去当成网络大变化（重新绑定 UDP 套接字、换连接 ID），但在本机强制它反复这样做（任一端、两端同时）没有重现：都在 1.5 s 内
恢复。所以时间上对得上，断的机理没查出来，没有改这一处；下次断开看上面这些行。

## 会话协议

### 控制流

客户端开的第一条双向流。帧 = `u32 BE 长度` + UTF-8 JSON 对象（带字符串 `t`），每帧最多 256 KiB。

1. 客户端 → `{"t":"hello","v":1,"credential":"<不透明>","device":{"id","name"},"app":{"name","version"},"features":[…]}`，
   握手完成后 5 s 内，否则服务端用代码 4 关掉。
2. 服务端 → `{"t":"welcome","v":1,"server":{"id","name","platform"},"principal":{…},"features":[…],"maxDatagram":n}` 或
   `{"t":"denied","code":"unauthorized"|"rate-limited"|"busy","message"}` 然后关闭（客户端读到后用对应代码关掉；服务端最多等 2 s
   再自己关）。客户端没读到 `denied` 就看到代码 1 / 2 / 3 的关闭，按同样的拒绝处理。认证回调 10 s 不答 = `busy`。
3. 之后两边随时可以发控制消息。Link 本身只处理 `bye`（关闭前发）和 `link.stats`（每 2 s 一次，见「统计」，不交给 App），
   其余原样交给 App：

| `t` | 方向 | 字段 | 含义 |
|---|---|---|---|
| `video.open` | c→s | `id`, `query` | 开一路视频；`query` 就是现在 `/stream` 的查询串 |
| `video.opened` | s→c | `id`, `codec`, `width`, `height`, `headers` | 现在的响应头（X-Display、X-Stream-Codec…）|
| `video.error` | s→c | `id`, `status`, `message` | 同现在的 HTTP 错误 |
| `video.close` / `video.closed` | 双向 | `id`, `reason?` | |
| `video.status` | s→c | `id`, `json` | 现在的状态分段 |
| `cursor.shape` | s→c | `id`, `shapeId`, `shape` | 指针形状（位置走数据报）|
| `audio.open` / `audio.opened` / `audio.close` / `audio.closed` | | `id`, `query` / `codec`,`rate`,`channels`,`frames`,`cookie`,`videoOffsetMs` | 现在的 `/audio` |
| `keyframe` | c→s | `id` | 解码器接不上了 |
| `report` | c→s | 现在 ack 里的 `report` 对象，每 2 s | |
| `control.take` / `control.release` | c→s | `rid` | 要 / 放控制权 |
| `visit` | c→s | | 提前拨的会话（`hello.features` 有 `standby`）现在用上了（「提前拨号」） |
| `ping` / `pong` | c→s / s→c | `n` | 这条路还通不通（「另一条路」）、画面下面的链路停没停住（「客户端：iOS」）；`pong` 原样带回 `n`。待命的会话也答，不算 `visit`。答的服务端在 `welcome.features` 里列 `ping` |
| `road` | c→s | `road`, `why` | 手机把这个会话放在哪条路上（`main` / `cellular`）、为什么（它自己的话）；服务端只记一行日志和跟踪 |
| `control` | s→c | `rid?`, `granted`, `holder` | 回答 + 每次变化 |
| `input.rejected` | s→c | `seq`, `status`, `code`, `message` | 某个输入被拒 |
| `link.stats` | 双向 | 见「统计」 | 每 2 s |
| `bye` | 双向 | `reason` | 有序关闭 |
| `link.probe` / `link.probe.stop` | c→s | `id`, `stream`, `ms` / `id` | 测速（「测速」；Link 自己处理，不交给 App） |
| `link.probe.started` / `.done` / `.error` | s→c | 见「测速」 | 测速的回答（Link 自己处理） |

字段的细节（Mac 服务端这样做，客户端照此）：

- 流的 `id` 是 1–255 的整数，就是数据报里的 `stream` 字节（视频、声音各自的编号空间）；不对 → `video.error` 400，已开着 → 409。
- `video.opened.headers`：`X-Stream-Codec`、`X-Display`（真实显示器时）、`X-Stream-Id`（查询串有 `stream=` 时）；`width` / `height`
  是显示器按 `maxWidth` 算出的画面大小（不知道时 0，以帧的 meta 为准）。之后每个 `video.close`、出错或采集停止都以
  `video.closed {id, reason}` 结束（出错时先有 `video.error`）。
- `video.status.json`：现在状态分段的对象（`ScreenDisplayState` + `console`），不是字符串；画面不可用时发完它就 `video.closed`。
- `cursor.shape`：`{id, shapeId, shape: {id, png, hotX, hotY, width, height}}`（现在指针分段里的 `shape`）；位置的数据报 JSON 是
  `{x, y, visible, shapeId}`，坐标同 `/input`。
- `audio.opened`：`codec: "opus"`、`rate`、`channels`、`frames`、`cookie`（base64，有时才有）、`videoOffsetMs`（现在的
  `X-Audio-Video-Offset`）。开不了时 `audio.error {id, status, message}`（`/audio` 会回的状态码，如 503）；结束时
  `audio.closed {id, reason}`。
- `report`：`{"t":"report","id":<视频流 id>,"report":{…}}`，`report` 是现在 ack 的 `report` 对象（铺在消息里也收）。
- `control`：`granted` = 持有者是不是这个会话的设备，`holder` = `{id, name}` 或 `null`；`rid` 原样带回（数字或字符串）。
- `input.rejected.code`：`no-control`（没拿控制权）、`controlled-elsewhere`（别人拿着）、`input-elsewhere`（别处有人正在用这台电脑，
  控制权还在，见 `REMOTE.md`「别处有人在用」；带 `elsewhere: {at, source, app?}`）、`bad-event`（400）、`no-permission`
  （403，没有辅助功能权限）、`unauthorized`（设备已被移除）、`rate-limited`（429）；`status` 是 `POST /input` 会回的状态码，
  `message` 是它的 `error`；`controlled-elsewhere` 时带 `controllerDevice: {id, name}`（同 `/input` 409 的正文）。

QUIC 应用关闭代码：0 正常、1 unauthorized、2 rate-limited、3 busy、4 协议错误、5 关机、6 被顶替。

客户端这一边（iOS 的 `YoyoLinkClient` 就这样发、这样读）：

- 流的 `id` 由客户端选（1–255），客户端在发 `video.open` 之前先 `open_video(id)`（画面可能比 `video.opened` 先到）；`query`
  是 `/stream` 的查询串，但不带 `ack`（这条路上没有确认窗口）。`video.status.json` 也收它的文本；`cursor.shape` 当成一个
  `{shapeId, shape}` 指针分段；`audio.error` 之后这一路就没了（404 / 403 / 501：这次访问不再要声音）。
- `report` 在画面流着时最多每 2 s 一次，放在 `report` 字段里。
- `control.take` 没拿到、`holder` 是别的设备 → 当成 `controlled-elsewhere`；没拿到又没有别的持有者 → 409。
- `input.rejected` → 同 `POST /input` 失败时的错误：带 `controllerDevice` 的 `controlled-elsewhere` 显示「谁在控制」，其余按
  `status`（409 结束控制，但 `input-elsewhere` 不结束：只说一句「别处有人在用」，一段时间说一次；401 = 设备被移除）；离散输入 2 s 没确认（`InputFailed`）按网络失败处理。
- 已配对手机的 `hello.credential` 是 `Bearer <设备令牌>`（还没配对的浏览器用 `Pair <配对码>`，见「配对」）；`hello.features` 现在是 `["screen","audio","cursor","input"]`（只是说明）。

### 配对

服务端也可以在 Link 上直接配对（浏览器只有这条路，`REMOTE.md`「配对」）：`hello.credential = "Pair <配对码>"`，`hello.device` = 要配对的
设备 `{id, name}`。Mac 的默认模式照 `REMOTE.md`「配对」办（码检查、设备库、`id` / `name` 规则），新令牌马上绑到这个会话的客户端钥匙
（QUIC：Link 钥匙；rtc：`dtls-sha256:<hex>`），然后：

```
welcome.principal = {"device":{"id","name"},"token":"<设备令牌>","server":{"id","name"}}
```

会话接着就是这台设备的（不用重连）；客户端把 `token` 存起来，以后用 `Bearer <token>`。只有配对的这次 `principal` 里有 `token`。
拒绝：码不对 / 过期 / 没在显示、`device.id` 不对 → `unauthorized`（`message` 说明原因，失败照样记进守卫）；设备满了 → `busy`。
主人模式里 `Pair …` 和别的凭据一样交给主人；Linux 服务端还没有（只认 `Bearer`）。

### RPC 流

控制流之后客户端开的每条双向流是一个请求：`u32 长度 + {"m","p","h"}`，然后是请求体直到 FIN；回答 `u32 长度 + {"s","h"}`，
然后是回答体直到 FIN（可以流式：`/events` 的 NDJSON、`/clipboard/file`）。头的名字一律小写，头部最多 64 KiB。服务端把请求交给
App 的处理器（它走现有的 HTTP 路由，同远程访问的白名单，认证结果是会话的 `principal`）。

- `/stream`、`/stream/ack`、`/audio`、`/input`、`/control` 在 RPC 上回 404（它们是通道 / 控制消息），由 Link 直接回，不到处理器。
- 请求体最多 8 MiB（可配），超了回 413。同时最多 32 条 RPC 流（QUIC 的流数上限：控制流 + 32）。服务端不开流。
- 客户端取消（停止读）后，服务端的写入失败，`stopped()` 返回。处理器没 `finish` 就丢掉回答者：流被重置，客户端看到错误，
  不是截短的正文。

**双工请求**（WebSocket 的升级走 Link：语音、电话这类两头随时说话的连接）：
- 请求头多一个 `"duplex": true`，不带请求体，客户端的方向不 FIN。处理器看到 `RpcRequest.duplex`，用 `RpcResponder::accept_duplex(头)`
  接受（回答的状态 101），或者像普通请求那样回答（拒绝：任何别的状态加正文）。上面那几个 Link 自己的路径照样 404。
- 接受之后流的两个方向都是**消息**：`u8 类型 + u32 大端长度 + 内容`，类型 1 = 文本（UTF-8）、2 = 二进制、8 = 关闭
  （内容 = `u16 大端关闭码 + 原因`，同 WebSocket 的关闭帧）；一条最多 1 MiB（`MAX_DUPLEX_MESSAGE`），超了发的一方报错、收到的一方
  当协议错误停读。关闭消息只是一条消息：方向的结束是 FIN（`DuplexSender::finish`）；`recv` 返回 `None` = 对方 FIN 了。发送方没
  `finish` 就丢掉：流被重置。
- 服务端要自己说收（`ServerOptions.duplex`，Node 的 `listen({ duplex: true })`，默认关）：收的服务端在会话的 `welcome`
  的 `features` 里加 `duplex`（App 自己的列表里写了也会被拿掉，只有这里说了算）；不收的，双工请求在到处理器之前
  就回 400，那条流的进向停读（QUIC 上对方再发就失败；WebRTC 上再发来的直接丢掉——都不会堆在服务端）。Swift 的服务端（FFI）用 `ServerSettings.duplex` 打开，处理器看 `RpcRequest.duplex`、用 `RpcResponder.acceptDuplex(headers:)` 接受（Mac 的终端，`PROTOCOL.md`「终端」）。
- **经 WebRTC**（浏览器，`link-web` 的 `requestDuplex`）同样收：消息照样按字节流放在那条 `rpc` 通道上（≤ 16 KiB 一条通道消息，零长度 = FIN，
  不带 FIN 关通道 = 重置；双方都 FIN 了由客户端关通道）。数据通道没有接收窗口，所以每条双工流**没读的**最多
  `RTC_DUPLEX_RECV_MAX`（2 MiB + 64 KiB，两条最大的消息多一点；每条等着的通道消息另算 64 字节，一大堆很小的消息也会撞上它）：对方写得比这边读得快、超过它，流就被重置（QUIC 上是流控把对方挡住）；
  两端都这样（服务端收、客户端 `request_duplex` 的回答、`link-web` 的 `Duplex`）。服务端经 WebRTC 收的**每条** RPC 流从通道打开起就有上限
  （`RTC_RPC_RECV_MAX` = 8 MiB 请求体上限 + 2 MiB，读到头以后改成服务端自己的请求体上限 + 2 MiB：请求体本来就会读进内存这么多，
  没读的不比读了的多占）；一个会话里的双工流没读的加起来最多 `RTC_SESSION_RECV_MAX`（8 MiB），哪条流的消息会让它超，就重置哪条。
  这些上限和重置是兜底：两边都说了 `credit` 的会话走下面的**信用窗口**，守规矩的一方永远碰不到它们；没说的一方（旧的客户端、旧的服务端）
  照旧由它们管。重置时对方还有数据在路上也只丢那条流（vendor/sctp-proto 的补丁：这边已经停读的流，再来的数据确认后丢掉，不占接收缓冲——
  以前会把整个关联断掉）。WebRTC 没有半关：`cancel` 关掉通道，两个方向都结束。

#### 信用窗口（WebRTC）

数据通道没有接收窗口；没有它，读得慢的一方只能靠重置保护自己（语音通话里就是丢声音），一个没人读的下载会全堆进页面。所以经 WebRTC 的每条
`rpc` 通道（请求、回答、双工流，两个方向）由**接收方给发送方额度**，像 QUIC 的流控：

- **协商**：客户端在 `hello.features` 里说 `credit`（`DialOptions.credit` / link-web 的 `credit`，默认开），服务端在 `welcome` 里也说，
  才用（`CREDIT_FEATURE`）；一边没说就照旧（上面的上限和重置）。服务端在发 `welcome` 前打开，客户端收到 `welcome` 时打开：之后开的通道都用它。QUIC 不用（有自己的流控）。
- **单位**：两边一样算——每条非空的二进制通道消息算它的长度加 `RTC_MESSAGE_COST`（64 字节，同接收上限的算法），FIN 不算。所以一大堆很小的消息
  也不会让守规矩的发送方被判越界。
- **额度**：每条通道每个方向一开始有 `RTC_CREDIT_INITIAL`（64 KiB，一条通道消息 ≤ 16 KiB + 64 总放得下；所以 link-web 的请求头也按 16 KiB 分条发）。
  接收方在应用**读走**之后（Rust：`RtcRecv` 从收件箱取走；link-web：`RpcResponse.chunk()` / `readAll`、`Duplex.recv()`）把窗口补回
  `RTC_CREDIT_WINDOW`（1 MiB），用了一半以上才补，每次至少 64 KiB；补的是**累计总额**，一条文本消息 `{"credit": <总额>}`（流本身的消息都是二进制，
  所以不会混）。发送方已发的加下一条超过对方给的总额就等（Rust：`RtcSend`；link-web：`SendGate`，同 `bufferedAmount` 的等待一起）。
- **会话的池**（`RTC_SESSION_RECV_MAX`，8 MiB）：算的是各条流**到了没读的**字节（内存，像 QUIC 的连接窗口那样），不是给了没用的额度——
  一阵发完、读完就闲着的流不占池。一条流的窗口超出 64 KiB 的部分，只给到池还有的那么多；每条流总留着它的 64 KiB。发送方剩下的额度不够一条
  消息（16 KiB + 64）时，只要能多给，马上补（不等用掉一半），所以池满了新流也照样走。关掉了、处理器还没放手的流，它没读的字节照样算在池里。
  池被占满时没给出去的额度，在别的流读走或结束时再补。**池只管公平**（下一个窗口能给多大），**内存的上限是每条流的窗口**：一个会话最多
  32 条流 × 1 MiB = 32 MiB 没读的数据（给出去的额度收不回来：池空的时候拿到满窗口的流，之后都可以填满它）。
- **额度消息发不出去**（str0m 整个连接的缓冲满了，`write` 回 `Ok(false)`；浏览器的发送队列满了会抛错）：这边不算已给，等下一次收到包 /
  `bufferedamountlow` 再发——不然对方等着一笔这边以为给过了的额度。
- **越界**：收到的超过给出的总额，就是对方违反协议：重置那条流（Rust）/ 报 `protocol`（link-web）。用信用窗口的流不再受上面那些上限管（守规矩的一方
  在窗口内，它们碰不到；会话预算的算法和池不同，混用会误伤）。
- link-web 的双工流：一条消息的字节全给了应用才还它的额度；但没有完整消息在等应用时，正在拼的那条消息的字节立刻还——最大的消息（1 MiB 加开销）
  比窗口大，不然永远拼不完。所以页面里等着的最多是一个窗口加一条消息。
- 结果（`test/e2e`，无头 Chrome ↔ `uu-link-probe`）：没人读的 50 MiB 回答，页面里多占约 1 MiB（不用信用窗口：50 MiB）；读得慢的双工流
  （每 20 ms 读一条）让写的一方慢下来，4 MiB 一个字节不丢、没有重置；30 MiB 的上传照常（probe 的请求体上限放到了 64 MiB）。
- 客户端对没说 `duplex` 的服务端**不发**双工请求（`request_duplex` 直接报 `InvalidArgument`）：旧的服务端会把它当普通请求等请求体，
  两边互等。普通的 `request` 发出去的头里永远没有 `duplex`。
- 绑定：Node / Swift 的 `cancel()` 让正在等的 `recv()` 立刻返回空（以后的也一样），流的进向停读；Node 的 `stopped()` 可以等多次
  （Swift 没有）。Swift 的
  `recv` 不是取消安全的：Swift 的任务在等的时候被取消，那条消息可能丢——要结束一条流用 `cancel`。
- 浏览器：`link-web` 的 `LinkSession.requestDuplex(req)`（TypeScript，走上面那条 WebRTC 的路；`link/wasm` 只是媒体层，不管它）。

### 数据报

字节 0 = `通道 << 4 | 1`（版本 1），整数大端。通道：1 视频、2 声音、3 输入、4 反馈、5 指针，归会话里的媒体层
（下面「媒体」）；6–15 给 App 自己用（探测工具用 14、15），每个通道一个接收队列（2048 个，满了丢新的并计数）；版本或通道
不对的丢掉并计数。发送时 QUIC 的发送缓冲满了会挤掉最老的
还没发的数据报（新的赢）。下面的格式由媒体层（`uu-link-media`）编解码：

`tseq` = 每个方向一个 u32 传输序号，跨所有媒体类数据报（视频、声音、指针），是码率控制的包号。

- **视频 (1)** `u8 hdr, u8 stream, u8 flags, u8 block, u32 tseq, u32 frame, u16 shard, u16 k, u16 m, u16 shardSize`（20 字节）+ 分片。
  flags：0x01 校验片、0x02 重传、0x04 关键帧、0x08 恢复帧、0x10 最后一块。帧的字节 = meta（`u8 ver=1, u8 codec 1=h264 2=hevc,
  u8 kind 0 delta 1 key 2 refine 3 keepalive 4 recovery, u8 0, u16 width, u16 height, u64 采集时间 µs, u32 恢复基准帧（0 无）,
  u32 AU 长度`）+ Annex-B AU；按 ≤ 32 个数据片分块，Reed-Solomon 校验片紧跟其后。
- **声音 (2)** `u8 hdr, u8 stream, u8 r, u8 flags, u32 tseq, u32 aseq, u64 时间 µs, u16 len, opus`，再跟 `r` 个旧包
  （`u16 aseqDelta, u16 len, opus`）。
- **输入 (3)** c→s `u8 hdr, u8 flags, u16 n`，再 n 个 `u32 seq, u8 kind（0 离散 1 移动）, u16 len, JSON`（JSON 就是现在 `/input`
  的事件）。不占 `tseq`。
- **反馈 (4)** `u8 hdr, u8 nSections`，每段 `u8 type, u16 len, 内容`：1 transport-cc、2 nack、3 帧报告、4 输入确认、5 声音报告。
- **指针 (5)** s→c `u8 hdr, u8 stream, u32 tseq, u32 cseq, JSON {x,y,visible,shapeId}`，cseq 大的赢。

### 测速

这条会话的路径能带多少画面，按画面走的路量（不是另一种测法）：服务端的**会话本身**（不是 App）在客户端开的一路视频流上发填充帧，
走同一套 FEC、NACK、发送节奏、帧率上限和码率控制，客户端的媒体层收下就当解码成功并计数。所以结果就是这时开屏幕会得到的：
码率控制爬到哪、停在哪、多少帧、丢了多少、冻结几次、负载下 RTT 涨多少。Mac、Linux、Windows 服务端都有（在 Link 核心里），
App 不用做什么。

1. 客户端在媒体层开一路测速流（`ClientMedia::open_probe`：它的帧不变成 `Frame` 事件，到了就确认、计数；没被占的最大流号，
   一般 255），发 `{"t":"link.probe","id":<数>,"stream":<1–255>,"ms":<时长>}`。
2. 服务端：`ms` 夹到 1000–20000（缺省 8000）；同一会话同时只有一个测速，流号已开着 → `{"t":"link.probe.error","id","message"}`。
   否则开这路流、回 `{"t":"link.probe.started","id","stream","ms"}`，然后按 60 Hz 的帧钟：发送闸门（`send_gate`）开着就发一帧，
   大小 = 编码器码率 / 8 / 帧率上限（1000 B–1 MiB，像一直在滚动的屏幕），第一帧和每次丢帧之后（`RecoveryNeeded` /
   `KeyframeNeeded`，这路流的事件留在会话里，不给 App）是关键帧。
3. 到时（或 `{"t":"link.probe.stop","id"}`）关掉这路流，回 `{"t":"link.probe.done","id","stream","ms","reason":"done"|"stopped",
   "frames","bytes","targetMbps","maxTargetMbps","encoderMbps","fpsCap","sentMbps","rateCuts","rateLossCuts","retransmits",
   "jitterMs"}`（服务端这一边：码率控制最后的和最高的目标、编码器码率与帧率上限、实发、下调次数、单程延迟抖动）。会话断了就不回。
4. 客户端的报告（`ProbeReport`，驼峰 JSON）：`transport`、`path`、`iface`、`durationMs`、`rttIdleMs`（开始前 10 s 的最小 RTT）、
   `rttP50Ms` / `rttP90Ms`（测速期间每 100 ms 采一次）、`frames`、`receivedMbps`（全程的载荷码率）、`peakMbps`（最好的 1 s）、
   `finalMbps` / `finalFps`（最后 2 s：码率控制停在哪）、`lossPct`（FEC 前的丢包）、`fecRecovered`、`nackRecovered`、`lostFrames`、
   `skippedFrames`、`freezes`、`freezeMs`，以及 `server`（上面 `done` 的字段；没收到是 `null`）。

- 3 s 没有 `started` = 服务端没有测速（旧版本把这条消息交给 App，App 不理）：客户端报超时。
- 会话里别的视频流开着时，编码器码率按流平分，测速只拿到它那份：测速用一条不显示画面的会话。
- 时长：码率控制的起步每秒涨 50 %，3.5 Mbps 到 20 Mbps 的天花板约 4.5 s；8 s 让它爬完，再看最后 2 s。
- 实测（2026-11-09，`uu-link-probe dial-rtc --speed-test 8000` 经 netem）：`5g` 最后 15.3 Mbps / 55 fps、FEC 前丢 5 %（FEC 补 408、
  NACK 补 105）、不丢帧，RTT 89 → 103 ms；`bad` 最后 0.6 Mbps / 11 fps、冻结 11 次 3.7 s；本机（`lan` 档天花板 40 Mbps）最后 35.7 Mbps / 60 fps。

## 媒体

每个会话带一个媒体层（`uu-link-media`，无 I/O）：服务端一个 `ServerMedia`，客户端一个 `ClientMedia`。会话里一个驱动任务跑它的
循环：对端来的通道 1–5 的数据报交给它，它要发的（`poll_transmit`）放进 QUIC 的数据报队列，它的事件交给 App，它要的定时器
由驱动任务来等。会话每 100 ms 把所选路径的 RTT 和当前最大数据报喂给它；服务端从客户端的 `link.stats` 得到网络类型（`lan` →
Lan、`cellular` → Cellular，其余 Default）；QUIC 判定持续拥塞时告诉它的码率控制。数据报的发送时间取 `poll_transmit` 的时刻
（noq 不报告真正离开的时刻）。

- 服务端：`open_video(stream)`（每个 `video.open`，帧号从 1 开始）、`can_send_frame(stream)`（false = 这一张别编了；
  也按帧率上限挡住来得太早的一张）、`frame_rate_cap(stream)`（帧率上限，见下）、
  `send_frame(stream, meta, au)`、`open_audio` / `send_audio(stream, time_us, opus)`、`send_cursor(stream, json)`、
  `request_keyframe(stream)`；事件 `recv_server_event()`：`TargetBitrate { target_bps, encoder_bps }`（编码器用 `encoder_bps`）、
  `FrameDelivered`（LTR 确认）、`RecoveryNeeded { last_delivered }`、`KeyframeNeeded`、`Input(InputEvent)`（交给现有的输入处理）。
- 客户端：`open_video` / `open_audio`（每个 `video.opened` / `audio.opened`）、`send_input(kind, json)`（离散 / 移动；溢出 = 本地 429）、
  `frame_decoded(stream, frame, ok)`、`request_keyframe`；事件 `recv_client_event()`：`Frame`（按序、参考链完整）、`Audio`、
  `Cursor`、`InputAcked { through }`、`InputFailed { seq }`。
- 服务端会话的 `TargetBitrate` 跟着码率控制的 `TargetRate`；`set` 是它旁边的下限（`max`，默认 0）。它只定媒体窗口：大文件传输
  不用调它，没开视频时由 `MediaCc` 里的 BBR 自己探链路的速度（「拥塞控制（MediaCc）」）。`open_video` / `close_video` 同时告诉
  `TargetBitrate` 有没有开着的视频流（`video_open()`）。
- `link:` 行的媒体字段（loss、fec、nack、lost、skip、freeze、rate、cuts、jitter、fps、input、audio）来自媒体层（媒体动过之后才有）；
  `set_media_stats` 给的字段优先。
- 抖动的路径（5G：延迟起伏几十毫秒、后面没有队列）：码率控制量出路径的抖动（10 s 内每 100 ms 里单程延迟的极差取中位数），
  「有排队」「持续排队」的门槛都至少是它的 1.5 倍；趋势判成「下降」（underuse）而没有排队时码率照样往上走。客户端的安静计时
  （一块的分片停了多久算发完、缺的去要）按结果学：要过之后先到的是原包 = 只是晚到，晚到的比例把等待拉长到 2 s 内帧内最长的
  分片间隔（≤ 60 ms）；真丢包多的路径保持短等待。（以前在 5G 上：码率卡在 1–3 Mbps，NACK 几百个、补回 0。）
- 两端的时钟走得不一样快时：单程延迟 = 接收端的时钟 − 发送端的时钟，发送端慢 5 % 就是每秒 50 ms 凭空多出来的「排队」。实测
  （2026-11-12，一台 WSL2 主机，`systemd-timesyncd` 和 WSL 自己的 `chronyd` 管同一个时钟：一个每 32 s 往前拨 1.4 s，一个改内核的
  `tick` 往回拉，CLOCK_MONOTONIC 在 −7.4 % 到 +2.2 % 之间每几秒变一次）：RTT 4 ms、0 丢包的局域网上，码率 3 s 内被砍到 300 kbps 的
  下限，手机每 10 s 冻结 3–7 s。真的排队在往返里也有，而往返只用一个时钟量：QUIC 每确认一个包，`MediaCc` 记下 `now − sent`，
  会话在读对端的媒体数据报之前把这一段（≥ 20 ms）里最低的那个交给码率控制（`ServerMedia::set_rtt_floor`；取最低 = 不算延迟确认）。
  最近 100 ms 的最低值比 10 s 内的最低值高出多少，就是往返里放得下的排队（再加 5 ms，或者这些值平常比最低值高出的中位数：延迟
  起伏的路径上两个方向同时最好的时候少）；单程延迟说的比它还多 10 ms 以上，是时钟不是排队，排队按往返的算。差在 10 ms 以内
  照旧按单程延迟：时钟正常的路径上和以前逐帧一样（模拟器的各条路径都没变；只有干净的局域网不再把 QUIC 自己排队的那几毫秒当成
  路径上的）。同样偏的时钟下，6 Mbps 的瓶颈照样被找到。`rtc` 传输没有逐包确认的往返（ICE 的往返几秒才有一个），不做这一步。
  Linux 上自己的时钟被拉偏超过 0.2 % 时每 10 s 记一行 `link: this computer's clock ran 4.2 % slow …`（CLOCK_MONOTONIC 对
  CLOCK_MONOTONIC_RAW；别的系统的 `Instant` 不受对时影响）。
- 码率下调后的天花板（蜂窝网 120 s）：上次下调后 10 s 没有排队、目标顶着天花板时，天花板按增长速度（每秒 8 %）往上抬——小区
  空出来时码率能回去（以前一次下调就把 5G 上的码率钉在 5.3 Mbps 两分钟）；真有瓶颈时排队出现，下一次下调定新的天花板。
- 帧的期限 = 首片到达 + clamp(1.5 × RTT 中位数, 60, 200 ms) + 最近 10 s 帧内分片之间最长的停顿（≤ 150 ms）：5G 的调度停顿
  把一帧的分片扣住 50–150 ms 再一起送到，期限没算上它时帧被放弃，什么都没丢也要冻结、等恢复帧。
  长路径（RTT 过 ~130 ms）上 200 ms 放不下一轮 NACK（要在期限前 1.2 个 RTT 发出），FEC 补不上的帧全丢、都等恢复帧（x264 是
  关键帧，低码率下很糊）：路径**持续**有随机丢包时（客户端最近 10 s 里 2 s 丢包率的最低值 ≥ 2 %，`nack_deadline_loss`），期限至少
  1.5 × RTT 中位数（≤ 600 ms），一轮 NACK 放得下。只排队不丢包的路径不放宽：那里的分片只是晚到，NACK 会把重发灌进满着的队列。
- **路径静默时不判丢**（`VideoReceiveConfig::silence` / `silence_hold`）：到了期限（或 NACK 已经救不了）的帧，只要期限之后什么都还没到
  （任何通道：声音、别的帧），或者已经 20 ms 什么都没到，就先不放弃，最多再等 400 ms；之后一有东西到，照旧判丢。NACK 照样发。
  家里的 Wi-Fi 会把数据报扣住 80–250 ms 再一起送到（省电、扫描、AWDL；一部手机的逐帧跟踪：往返中位 10 ms、最大 117–240 ms），
  以前那段时间里帧被判丢、去要恢复帧，恢复帧（一张 77 KB 的 P 帧）又被同一个队列扣住，扣住的分片到了也没用：单个丢帧变成
  0.4–0.8 s 的停顿。模拟器的 `wifi`（见「测试工具」）：每 30 s 丢 1 帧、丢后停 148–176 ms → 0 丢；别的路径不变（5g 2 Mbps 的
  四个种子：队列 p95 30–45 → 40–47 ms，丢帧 2–4 → 2–3）。
- 起步：会话里还没下调过（没有天花板）时，码率每秒涨 50 %（平时 8 %），发出去的有目标的四分之一就算用满（平时一半）；丢包超过
  丢包门槛、又不是随机丢包时按平时的涨。屏幕是一阵一阵地发（静止、打字、然后整屏滚动）：以前 5G 上从 3.5 涨到 20 Mbps 要 ~100 s，头一分钟
  滚动只有 11 Mbps。第一次下调（排队、丢包）就结束起步。
- **局域网起步更高、关键帧一口气发**：服务端自己的路径是局域网时一开会话就按 `Lan` 算（不等客户端约 1 s 后的第一份 `link.stats`），
  起步中（还没下调过）的目标直接到 `lan_start_bps` 12 Mbps（以前和互联网一样 3.5）；局域网上关键帧和恢复帧按至少
  `lan_key_pacing_bps` 60 Mbps 放出去（平时是目标的 1.8 倍，受上次拥塞时量到的瓶颈约束同样有效），QUIC 的媒体窗口
  `2 × 目标 × srtt` 仍是上限（8 ms 的往返、12 Mbps 时约 24 Mbps）。画面在等的正是这种帧：第一帧、丢帧之后那帧。
  实测（Mac 屏幕服务 + `uu-link-probe watch`，本机回环，2026-12-15）：VideoToolbox 新会话的第一个关键帧不管 3.2 还是 10.8 Mbps
  都是约 76 KB；以前按 5.5 Mbps 放 128 ms，现在 7.7 ms。（模拟器的编码器按码率给关键帧大小：12 Mbps 时约 200 KB，`wifi`
  的种子 2、3 里这么大的第一帧撞上一次扣住、丢了，第一帧 620 ms；把它定成实测的 76 KB 时 `lan` 40 ms、`wifi` 60 ms、不丢。
  真的屏幕很密（4K 满屏小字）、第一帧大得多时仍有这个风险。）比 12 Mbps 慢的局域网在第一阵里就排起队、照常被降。
  会话开在别的路径上、几十毫秒后才换到局域网（手机先经公网地址连上，50 ms 后换成它的局域网地址）也一样：服务端换路径时自己的
  档位跟着变（换到局域网、或离开局域网；`FOLLOW_PATH_PROFILE`），起步还没下调过就照样到 12 Mbps，在第一个关键帧之前生效。
- **第一帧的起步**（局域网以外；`RateConfig::key_hint_growth` / `key_hint_max_bps`，`core/src/hints.rs`）：会话的第一个关键帧
  按平时的速度放（3.5 Mbps 起步时约 5.5 Mbps），32–64 KB 要 50–90 ms，而路多半宽得多。一律突发不行（4 Mbps、60 ms 队列的窄路
  上撑爆队列，166 → 613 ms），所以像 TCP 的 metrics cache 那样**记住这部设备在这个网络上上次到得多快**：
  - 量：每个会话的第一个关键帧当一串包看（发出的时间、接收端报回来的到达时间）：到达的速率（瓶颈比发的慢时，这就是瓶颈的
    速率）和发出的速率取小的；这串里丢了 ≥ 2 个且超过 5 % 时再乘 0.7（撑爆了什么）。少于 8 个包 / 12 KB 不量。
  - 记：按「设备 + 它的包从哪个网段来」（公网 IPv4 的 /16、IPv6 的 /32：运营商 NAT 后面每次会话的地址会变）记 30 分钟，进程内、
    只在内存里；局域网、经中继的不记（局域网本来就突发）。连同当时的往返时间一起记：现在的往返比那时的 1.5 倍 + 30 ms 还长
    （同一个运营商的弱信号小区、拥堵的时候）就当是另一个网络，不用。日志 `link <设备>: the first key frame arrived at N Mbps`。
  - 用：开视频流时取出来，第一个关键帧按「记住的 × 1.5」放（上限 24 Mbps，不慢于平时的速度）：每次比上次看到的多试一点，
    下一个会话就知道路吃不吃得下；瓶颈比这慢时，多出来的三分之一帧在瓶颈的队列里等，到的时间和以前一样。这一下期间 QUIC 的
    媒体窗口按这个速度算（`TargetRate::window_bps`，放完再留 300 ms），否则 noq 的 pacing（2.5 × 目标）会把它压回去；编码器
    看到的目标不变。
  - 模拟器（`sim.rs`，一个接一个的 4 s 会话，6 个种子）：`5g`（30 Mbps）上第一帧 119–125 → 87–108 → 67–95 → 59–68 ms，第 4–6 个
    会话平均早 61 ms（记住的 5.5 → 9 → 15 → 24 Mbps）；`5g` 4 Mbps 窄路上 162–172 ms 不变（记住的 3.0–4.0 Mbps）；记错了
    （记着 24 Mbps、实际 4 Mbps、60 ms 的队列）那一个会话的第一帧 246–627 ms（撑爆队列、靠重发补上），它记下 1.7–2.9 Mbps，
    下一个会话照旧。真的蜂窝网络的队列比 60 ms 深得多，这个代价多半见不到，但 30 分钟的期限就是为它定的。
- **新路径上的关键帧**（`ServerConfig::safe_key_datagram` / `safe_key_window`，`core/src/media.rs` 的立刻刷新）：QUIC 刚开的
  路径在探完 MTU 之前只保证 1200 字节的包，而能发的最大数据报跟着最小的那条路径走；按旧的上限切好的帧整帧被拒，它的重发
  也一样（分片大小不变），这帧就救不回来。2026-12-16 一部手机的跟踪：会话头一秒 Mac 有 122 个数据报被拒（每个 1226 字节，
  声音的小包都过了），26 次 NACK 一个都没补上，第一帧到 1082 ms。所以：局域网上（那里关键帧一口气发，多约 4 % 的数据报不算
  什么），会话开头和每次换路径后的 3 s 里，关键帧和恢复帧按任何路径都过得去的大小切（`SAFE_DATAGRAM` 1150：1200 − 41 字节包头
  和 AEAD 标签的最大值 − 9 字节 DATAGRAM 帧头）；被拒一次就立刻按新的上限切下一帧（不等下一次 100 ms 的采样）。别的路径不按
  这个切：慢瓶颈上开头多出来的包要排队（模拟 5g 2 Mbps、16 个种子：排队 p95 超过 50 ms 的从 1 个变成 5 个）。
  模拟（`a_new_path_does_not_sink_the_first_key`：开头 700 ms 有一条新路径）：第一帧 lan 721 → 105 ms、wifi 847–977 → 148–149 ms，
  和没有新路径时一样；只按安全大小切就够，只立刻刷新没用（恢复帧也是关键帧，同样太大）。
  那个窗口里普通帧也按这个大小切（`safe_all_frames`）：手机上新路径常在第一个关键帧之后（约 400 ms）才出现，按旧大小切的普通帧
  同样被拒，丢 3 帧、停约 65 ms 等恢复帧（2026-12-16，3 个会话里 2 个）。局域网上那 3 s 多约 20 % 的数据报不算什么。模拟
  （`a_new_path_after_the_first_key_costs_no_frames`，400 ms 处来一条新路径、一直在滚动）：wifi 种子 2 丢 1 帧、停 119 ms → 不丢。
- **放弃了的帧不挡路**（`ServerConfig::drop_given_up`）：接收端报告帧丢了，队列里这帧和更早的帧还没发出的分片、重发都扔掉：
  它用不上了，而它在等的恢复帧会被队列闸（`can_send_frame`）挡在它们后面（上面那次：619 ms）。NACK 提前要的恢复帧
  （`recovery_on_nack`）不扔：那时重发还可能救回这帧。模拟同一场景里单独打开它：721 → 609 ms。
- NACK 发两遍：每个 NACK 10 ms 后单独再发一次（`ClientConfig::nack_repeat`）。5G 上来不及第二轮 NACK，一个上行数据报丢了就是
  一帧丢了加 ~250 ms 冻结；发送端对半个 RTT 内重发过的分片不理重复的请求。
- 随机丢包不降码率（`LossKind`）：按丢包降码率（1 s 里 > 10 %、持续 1 s → `目标 × (1 − 0.5 × 丢包率)`）只对**像拥塞的**丢包。
  随机丢包（丢包多的跨洋线路、无线）在什么码率下都一样多，降码率降不下来，只让画面变糊（实测：RTT 280 ms、空闲时也丢 8 %、
  1 kbit/s 的声音也丢 11–13 % 的线路，码率被压到 0.3 Mbps 的下限）；它交给 FEC 和 NACK。判别（GCC v2 的「固有丢包」、BBR
  不把少量丢包当拥塞是同一个意思：拥塞的丢包随发送速率涨）：
  - 拥塞：丢包 > 40 %（FEC 扛不住）；或丢包放过了每阵数据报的头一个（停 ≥ 5 ms 后的那个：队列空了、限速器的桶满了，满队列、
    限速器只丢一阵里后面的，随机丢包同样丢头一个）——后面的比头一个多丢 5 个百分点以上（且超过 3 个标准误差）；或最近 1 s 发得
    明显快（≥ 1.2 倍）时比之前慢的时候多丢同样多（`loss_grows_with_rate`，数据报按发送时间每 500 ms 一格，看 20 s）。
  - 随机：比明显慢的时候不多丢，或比明显快的时候不少丢；判成随机的丢包率记下来，之后丢包不超过它（加余量）、又没有排队时
    照样算随机。码率不降，也不停止上涨（真有瓶颈时排队或随速率涨的丢包会出现）。有排队时由按延迟的规则去降。
  - 分不出（发送速率几乎没变）：降到 0.75 倍、停 5 s 不涨，慢下来的这段说明是哪种。
  - 实发码率仍算 FEC：`encoder_bps = (目标 − 声音) × (1 − FEC 比例) × 0.95`。
- FEC：`r = clamp(5 % + 2.5 × 丢包率, 5 %, 50 %)`，此外丢包 > 0.5 %（≤ 30 %）时每块至少给到「块解不出来的概率 ≤ 1 %」
  （按独立丢包算二项分布，`FecPolicy::residual`）：只按比例时小块在大丢包下不够，15 % 丢包下 5 片的块配 3 片校验有 2 % 解不出，
  60 fps 下每半秒丢一帧。
- 帧率上限（`VideoSendConfig::fps_steps`）：按编码器码率分档：≥ 3.5 Mbps 60 fps、≥ 1.3 Mbps 30、≥ 0.7 Mbps 20、≥ 0.4 Mbps 15、
  更低 10（不超过流自己的 fps；往上一档要 1.2 倍的码率，不在边界上来回跳）。低码率下帧多了每帧分到的就少，滚动的文字是糊的；
  帧少些、每帧清楚些。`can_send_frame` 挡住比 `0.85 / 上限` 来得早的一张；每帧的预算按上限算；视频放出去的速度（平时目标的 1.8 倍）
  超出目标的部分乘 `√(上限 / fps)`（帧大了，一阵发得太快会在瓶颈的队列里待得久）。按时间算码率的编码器（VideoToolbox）帧少了每帧
  自然大；按帧算的（x264 不开 VFR）要告诉它：Linux / Windows 服务端给 x264 `encoderBps × fps / 上限` 的码率，VBV 缓冲仍是 1 s 的真实
  码率（关键帧不跟着变大）。

## 拥塞控制（MediaCc）

每个会话的每条路径都用 `MediaCc`，里面两个窗口：

- **媒体窗口** `max(2 × target × srtt, 16 × MTU)`，`target` 是这个会话共享的目标码率（`TargetBitrate`：服务端是媒体层码率控制的
  `TargetRate`，客户端是固定的 3.5 Mbps；所有路径读）。随机丢包不缩窗（FEC 管）；QUIC 判定持续拥塞时把目标降到下限（300 kbps，
  窗口随之到最小）并计数（`persistent_congestion_events`），码率控制据此从下限重来。pacing 用 QUIC 默认的（窗口 / srtt × 1.25）。
  这样 QUIC 不会成为卡住画面的那一环，排队由码率控制按延迟来防。
- **批量窗口**：内嵌一个 noq 自带的 BBRv3（`noq_proto::congestion::Bbr3`，默认配置），Controller 的回调转给它（丢包先过
  下面的「丢包闸门」）。只有画面、
  输入这些少量数据时它是 app-limited 的，窗口长不大；有大块数据（RPC 下载 / 上传）时它自己探出链路的带宽 × 最小 RTT。

**没有开着的视频流**时窗口取两者的大者；批量窗口占上风时 pacing 也用 BBR 的（`pacing_rate` / `send_quantum`，BBR 靠 pacing
控排队）。`bandwidth_estimate` 取两者的大者。**开着视频流时只用媒体窗口**（和以前一样；BBR 照样收到每个回调，模型一直是新的）：
BBR 探带宽时会在瓶颈留一点队列，码率控制按延迟把它当拥塞、把码率让出来，空出来的又被下载占满——实测（20 Mbps 瓶颈）画面
从 60 fps 掉到 10 fps，下载完了十几秒还没回来。开着视频时下载照旧拿媒体窗口（≈ 画面码率），画面不受影响。

**丢包闸门**（`LossGate`）：批量窗口的 BBRv3 把一轮里丢包超过 2 % 当成拥塞（noq 的 `LOSS_THRESH`，不开放），而无线链路上
随机丢 1–5 %、还成串地丢是常态——它就一直把带宽估计往下砍。所以 `MediaCc` 自己数丢包：最近约 512 个包的丢包率（逐包的
指数平均），**低于 20 % 时丢包不告诉 BBR**（照样重传；BBR 靠送达速率和最小 RTT 的模型，本来就不靠丢包），到了 20 % 才把
`on_packet_lost` / `on_congestion_event` 转给它（那是真的把路径冲垮了：浅队列、限速器）。持续拥塞和 ECN 一直照转。
实测（2026-12-15，`5g` 档，32 MiB）：上传 6–18 Mbps（每次不一样）→ 23–25 Mbps（瓶颈 30 Mbps），RTT p90 96–104 ms；单程
20 ms、100 Mbps：下载 / 上传 49.5 / 72.7 → 80.9 / 80.7 Mbps；窄的链路上不靠丢包也守得住：单程 40 ms、2 Mbps，1.8 Mbps、
全程只丢 40 个包、同时的 50 Hz 数据报往返 p50 86.5 ms 0 丢。`bad` 档（单向约 10 % 丢包，成串）丢包率在闸门上下，BBR
时垮时起：0.5–0.7 Mbps（10 Mbps 的链路），会话不断。

**noq 的补丁**（`link/vendor/noq-proto`，crates.io 1.4.0 的源码，每处标着 `uu patch`；`link/Cargo.toml` 的
`[patch.crates-io]`）。批量窗口占上风的会话（下载 / 上传、出口）在一条干净的 100 Mbps、往返 40 ms 的路上只有 28 Mbps，
普通 TCP 有 75–90：查下来是 noq 1.4 的三处，逐个改掉后 28 → 69 → 87 Mbps（下面「出口」的对比表）。

- **BBRv3 的最大带宽窗口每个来回就翻一格。** 它该每个探测周期翻一格（Linux 的 `BBR_ACKS_PROBE_STOPPING → INIT`），noq 没有
  离开 `ProbeStopping` 的那一步，于是 DOWN / CRUISE 里每个来回都翻：带宽估计只记得最近两个来回，起步时丢一次包把
  `bw_shortterm` 压下去之后，估计就停在那（100 → 31 Mbps）再也回不来。补丁加上 `AckPhase::Init`，翻一格之后进它。
- **探带宽时每次三个来回就收。** `maybe_go_down` 拿窗口和 `inflight_longterm` 比来判断「还顶着上限」，可这个 ack 刚把上限
  抬高过（按字节数抬，几乎每个 ack 都抬），所以总是「没顶着」，带宽没涨满的计数不清零。补丁按抬高之前的上限比。
- **节拍器把迟到的额度扔了。** 按速率发的那条路（`delay_at_rate`，BBR 给 `pacing_rate` 时走它）桶里最多攒 2 ms 的量，差一个包
  就让发送方等；等的定时器是用户态的（tokio 1 ms 一格），醒晚了多出来的时间赚到的额度被桶的上限截掉，一直有数据要发的
  连接实际只发出 BBR 给的速率的 74–81 %，BBR 再把这个量成路径的带宽。补丁：被叫去等的发送方，等的这段时间赚到的都算数
  （上限 10 ms 的量、256 个包）；闲着的连接的桶照旧是 2 ms。
- **流重组器把挨着的块当缺口数**（下面「出口」的流窗口）：`Assembler` 里块数超过 2048 就关连接（`too many gaps in stream
  buffer`），而整包的块它从不合并，有没有缺口都一样——一条流有 2.4 MB 没读走连接就断。补丁：超了先把挨着的块并成一块，
  还超才算缺口太多。
- **不出声的路早点放弃、坏过的路先考察**（`connection/path_watch.rs`）：见「直连不通时换路」。`Controller` 多了两个有默认实现的方法
  `path_watch` / `on_path_watch`，不实现就和上游一样。

前四处都不是 uu 特有的，还没报给上游；升 noq 时逐个看上游修了没有，修了的就删。

**只有批量的会话**（`TargetBitrate::set_bulk_only`；出口会话两端都是）：媒体窗口退到最小（16 × MTU），窗口和 pacing 全归
BBR。否则服务端在局域网 / 回环上起步的媒体目标（12 Mbps）就成了下载的地板，BBR 说了不算。

**初始 RTT 100 ms**（QUIC 的缺省是 333）：握手时还没有 RTT 样本，丢一个握手包要等一个 PTO（3 × 初始 RTT）才重发。`5g` 档
连拨 24 次：p50 208 ms，丢了握手包的那一次 507 ms（以前约 1.2 s）。

以前只有媒体窗口：没开视频时目标停在起步的 3.5 Mbps，RPC 下载 / 上传就被卡在 ≈ 2 × 3.5 = 7 Mbps，跟链路多宽无关（把 target
调到 200 Mbps 能跑快，但等于没有拥塞控制：20 Mbps 的瓶颈上 RTT 37 → 75 ms，队列塞满）。

实测（2026-11-30，M 系列 Mac，两端都是本机编出的 Node 库 / `uu-link-probe`，经 `uu-link-netem`；服务端只绑 `::1`、客户端只绑本机
IPv4，逼它走代理；只换 `cc.rs`；下载是服务端 64 KiB 一块 `await res.write()`，上传是 8 MB 的请求体；ping 是 probe 的 50 Hz 数据报，
`--floor-mbps 0`）：

| 条件 | 以前 | 现在 |
|---|---|---|
| 单程 10 ms，不限速：下载 / 上传 | 6.5 / 6.6 Mbps | 328 / 170 Mbps |
| 单程 15 ms，`--rate 20`：下载 / 上传 | 6.3 / 6.3 Mbps | 18.5 / 18.7 Mbps |
| 同上，下载时的 ping p50 / p90 / p99（空载 35 / 37 / 42 ms） | 38 / 45 / 52 ms（6.4 Mbps） | 38 / 68 / 91 ms（17 Mbps） |
| `--profile 5g --loss 1`（30 Mbps，单程 35 ± 15 ms）：下载 / 上传 | 6.1 / 6.2 Mbps | 21.7 / 24.2 Mbps |
| 20 Mbps 瓶颈，60 fps 合成画面 + 24 MiB 下载 | 61.5 fps，画面 8.8 Mbps，下载 8.5 Mbps | 一样（61.5 fps、8.7、8.5） |
| 不限速，画面 + 64 MiB 下载 | 61.5 fps，下载 23.2 Mbps | 一样 |

下载时 p50 只比空载高 3 ms，p90 / p99 高出约一个 RTT：BBR 每隔几秒按 1.25 倍探一次带宽、窗口增益 2，会短暂排起一个 RTT 左右的队列
（noq 的 `Bbr3Config` 不开放这些增益）；比把 target 调高时一直塞满（+40 ms）好得多。

一次只发一个 UDP 数据报（`enable_segmentation_offload(false)`）：媒体层本来就匀着发，
把几个攒成一次分段发送（GSO）省不了什么；而不会分段的虚拟网卡（容器的网桥、虚拟机的）会把整批丢掉——匀速的流上那正好是一次突发的包。

## 守卫（服务端）

- **失败**（`hello` 5 s 没来、`hello` 不对、`unauthorized`；WebRTC 还有 10 s 连不通、不认识的重启秘密）按来源计，60 s 内满 10 次，
  这个来源封 5 分钟。**只在来源证明了之后才计**：握手完成就证明了来源地址，之前的失败可能来自伪造来源的包，计了会把别人的地址
  封掉。版本不对不算失败（以后版本的客户端会回落）；认证超时（`busy`）也不算（主人没及时点的真配对请求不该被记）。回环和配置的
  豁免地址不计。
- **QUIC 和 WebRTC 分开计**：WebRTC 的失败只封这个来源的 WebRTC，QUIC 的只封 QUIC。否则一个 ICE 连不通、反复重试的浏览器会把同一
  地址上的 App 也封掉。
- **来源**：IPv4 是那个地址；公网 IPv6 是它的 /64（一户人家的网络，一台主机能换用里面任何一个地址）；链路本地和 ULA 的 IPv6
  （一个局域网里的各台机器）按单个地址；经中继来的是对端的端点 id（中继验过它的钥匙，握手又证明了它）。失败、封禁和名额都按来源算。
- **封禁**：被封的地址，连接在握手前就被丢掉（`Incoming::ignore`：不回拒绝——客户端的第一个包同时从中继和各个地址发出，拒掉直连
  那份会把整条连接关掉，而中继那份本来进得来）。被封的端点 id 在握手完成后才知道，那时以 RateLimited 关掉。端点 id 不要钱，按它
  计只挡随手的；经中继这一路真正的闸门是中继的令牌（没有令牌到不了这条路，有令牌却捣乱的靠吊销通行证），猜令牌和配对码靠熵。
  不设全局的计数或退避：那个计数本身就能拿来把所有人锁在外面。
- **没认证的连接分两池，满了就请走最老的，不拒新来的**（占着名额就挡不住人）：
  - **握手中**（地址还没证明）：最多 32 个（`max_handshaking`）。新来的只挤这一池里最老的，永远挤不到下一池——伪造来源的包只能
    彼此挤、挤正在握手的。要让一个真的客户端完成不了握手，得在一个来回内把 32 个位置刷一遍（200 ms 的来回，约 1.5 Mbps 的
    Initial 包）：那是流量攻击，只能靠前面的网络挡。
  - **握手完成、等 `hello` 和认证**（来源已证明）：直连、中继、WebRTC 各一池，每池 4 个（`max_unauthenticated`），一个来源在每池
    最多 2 个（`max_unauthenticated_per_ip`）。到了份额的来源请走自己最老的；池满了请走池里最老的——**只请走还在等 `hello` 的**。
    发来格式正确的 `hello`、正在认证的不会被请走，只由认证的结论、它的超时（10 s）或连接断掉结束；没有可请走的，新来的被拒
    （Busy）。认证快的服务端，坏凭据立刻得到 `unauthorized` 并计一次失败，占不住位置。认证一有结论、连接一断，位置马上空出来。
  - 被请走的连接以 Busy 关掉（已在认证里的收到 `denied` Busy），不算失败。握手池里被请走的直接丢掉：握手完成前带不了关闭码。
  - **WebRTC 的 offer** 由信令请求（TCP，地址是真的）带来：校验过（指纹、SDP）才进 WebRTC 那池，不经握手池，**一进池就不会被请走**
    ——offer 到 `hello` 之间要走答案回信令、ICE、DTLS、SCTP，要几秒，可请走的话一串 offer 就能把真浏览器一个个挤掉。它的结局只有两种：
    连通、发 `hello`；或 10 s 连不通，在信令地址上记一次 WebRTC 失败。池满就拒新的 offer（Busy）。所以最坏只挡浏览器，挡不到 QUIC。
    没有信令地址的 offer 不按来源分、不计失败（ICE 证明的地址可能是 TURN 服务器的，所有走它的浏览器共用）。
- 同时最多 32 个会话（认证过的加第二池）。到了上限，新来的请走同一池里一个还在等 `hello` 的，没有就被拒（Busy）。
  握手 10 s、`hello` 5 s、认证 10 s。
- 可配（`GuardConfig`）：`max_unauthenticated`、`max_unauthenticated_per_ip`、`max_handshaking`、失败数和时长、豁免地址。Swift /
  Node 的 `GuardSettings` 只有第一项和失败的几项，其余用核心的默认值。

### 已知的限度

守卫的目的是把暴露在公网的端口加固到合理程度，不是完美的抗拒绝服务。下面这些是知道而接受的：

- **流量攻击**：一个来回内刷满握手池（见上），只能靠前面的网络挡。
- **认证慢的服务端**：「问主人」那样、对坏凭据也不马上回答的认证最多 10 s。发来格式正确 `hello` 的来源能占着位置直到认证超时，
  **且不计失败**（超时是 `busy`）：两个地址每 10 s 发 4 个 `hello` 就能占满直连那池，新来的（连局域网的）都拿 Busy。认证快的服务端
  不受影响（nest 的网关入口和屏幕的票据认证都在本机，毫秒级）。归 uu 的产品去定。
- **WebRTC 那池能被 offer 占满**：offer 不会被请走，一个来源每 10 s 能占 2 个位置，代价是每个一次 WebRTC 失败（10 次封）；用很多地址
  （IPv6 的各个 /64）就能一直占着，浏览器进不来。QUIC 不受影响。nest 的浏览器 offer 走登录后的接口，不经公开的信令服务器。
- **没有信令地址的 offer**（宿主替客户端转 offer、不知道来源）：不分来源、不计失败，一个来源就能占满 WebRTC 那池，只受信令服务器的
  限速约束。归 uu 的产品去定。
- **信令服务器的限速口径**：信令服务器按完整的 IPv6 地址限速（10 s 10 个），守卫按 /64 归并，一个 /64 里换地址就绕过了信令的限速。
  归 uu 去定。
- **到了会话上限只请走同一池的**：直连那池全是等着的、会话已满 32 个时，经中继来的新连接被拒（Busy），反过来也一样。只在接近
  32 个真会话时才有影响。
- **共用一个地址的客户端**（家里的 NAT、运营商级 NAT、NAT64 的地址池）：在守卫看来是一个来源。一个人（拿着过期令牌反复重试的
  App，或者捣乱的人）的失败会把同一地址后面的所有人封 5 分钟，他们也共用每池 2 个位置。
- **ICE 连不通也算失败**：同一个家里两个浏览器每 10 s 重试一次，一分钟就满 10 次，这个地址的 WebRTC 被封 5 分钟（QUIC 不受影响）。
- **来源靠真实地址**：按来源计数的前提是服务端看得到客户端的真实地址。服务端的 UDP 端口要是经过 NAT 才到（Docker Desktop、WSL
  的端口转发），所有客户端都成了同一个来源，每来源 2 个的份额和 10 次失败的封禁会一起落到所有人头上。那样部署时把那个 NAT 的
  地址配进豁免（`GuardConfig::exempt`）。
- **端点 id 不要钱**：经中继来的按端点 id 计份额和失败，挡不住肯换 id 的人；挡他们的是中继的令牌。

## 出口

一个会话的客户端把自己上网的流量从服务端那台电脑出去（像 VPN 的出口节点）：对面看到的是服务端的地址，客户端所在的网络只
看到 Link 的密文。服务端的选项里开了才有（`ServerOptions::exit`），只在 QUIC 会话上；客户端在 `hello.features` 里写 `exit`
（`DialOptions::exit`）、认证没把它排除（`AuthDecision` 的 `features` 为空或含 `exit`）时，`welcome.features` 里有 `exit`。

**传的是流，不是 IP 包。** WireGuard 那类出口把 IP 包装进隧道，出口那头要有虚拟网卡、路由和 NAT（要管理员权限，每个系统
一套），而且里面的 TCP 自己在有丢包的那一段上做拥塞控制。这里一条 TCP 连接是一条 QUIC 流，服务端把它接到自己开的一个
普通套接字上；UDP 是数据报，各带流号和对端地址。于是：

- 出口那头不要虚拟网卡、不要权限、不分系统：就是开套接字。
- 有丢包的那一段（手机的）由 Link 自己的传输带：每条连接一条流（互不队头阻塞），用上面的拥塞控制，没有 TCP 套 TCP；出口到
  网站那一段是出口自己的 TCP，在好的网络上。
- 新连接快一个来回：请求和头几个字节一起发，出口连上就转（隧道里的 TCP 要先握手一个来回）。实测首字节 ≈ 1 个 RTT。
- 代价：客户端要把系统给的 IP 包变回流（手机的 VPN 接口给的是包），那一层是 `uu-link-tunnel`（下面「隧道」）；ICMP 不带。

### TCP：一条连接一条流

客户端开一条双向流，第一个字节 `0xF1`（RPC 流的第一个字节是帧长的高位，总是 0；服务端按它分）：

```
c→s  u8 0xF1, u8 kind (1 = tcp), u8 atyp, 地址, u16 端口        然后就是连接的字节
       atyp 4：4 字节 IPv4；6：16 字节 IPv6；3：u8 长度 + 域名（出口自己解析）
s→c  u8 状态                                                     0 之后就是连接的字节
       0 连上了  1 被拒  2 到不了  3 超时  4 不允许  5 没有这个名字  6 流太多  7 别的错
```

- 流的 FIN = TCP 的半关（另一个方向照常），流的 reset / stop = 连接被重置。连接超时 10 s；域名解析出的地址先按策略过滤，
  再逐个试（隔 250 ms 起下一个，先连上的赢）。套接字开 `TCP_NODELAY`。
- 客户端不等状态就可以写（TLS 的 ClientHello 跟着请求走）；连不上时那些字节丢掉，客户端读到非 0 的状态。
- 半关的连接不会一直留着：一个方向结束以后，另一个方向 120 s 没有字节（`ExitConfig::tcp_half_idle`，和 NAT 给半关连接的时间
  一样），或者客户端不再读、会话结束，出口就关掉那条连接，客户端读到 reset（不是对端正常结束）。对端从不关连接时，它不会
  比会话活得久。两个方向都开着的连接照旧不动。
- 一个会话最多 1024 条（`ExitConfig::max_tcp_flows`），再多的回 6；出口会话的并发流上限相应放大。
- 流的接收窗口 4 000 000 字节（QUIC 缺省 1.25 MB）：一条流一个来回最多走一个窗口（往返 40 ms 时缺省的是 250 Mbps，这个是
  800；150 ms 时 67 对 210）。上限来自 noq 的流重组器（块数超过 2048 就关连接）：打过补丁的只数真的缺口（「拥塞控制」里的
  「noq 的补丁」），4 MB 里按最小的包也放不下 2048 个；没打补丁时 4 MiB 的窗口在 300 Mbps 下 2 s 内就断，现在往返 20 ms、
  丢 5 %、340 Mbps 下传 128 MiB 不断。服务端一个出口会话所有流合计最多留 32 MiB 没读的。

### UDP：通道 6 的数据报

```
u8 hdr (通道 6), u8 0x61, u8 atyp | 0x10（分片）, u16 flow, [地址, u16 端口], [u8 片号, u8 第几片 0/1], 载荷
  atyp 4 / 6：对端地址（c→s 发往，s→c 来自）；1：出口自己的 DNS 解析器，没有地址
```

- `flow` 由客户端定（它的一个本地套接字一个号）。服务端每个（flow，IPv4 / IPv6 / 解析器）一个自己的套接字，只把这条流
  发过去过的地址回来的包转回去（和家用路由器的 NAT 一样严）。120 s 没用就收掉；一个会话最多 1024 条，满了收最久没用的。
- 比 `max_datagram_size` 大的包分成两片（同一个片号），2 s 内到齐才交出去；再大的不带（一个 1400 字节的包在 1414 的路径上
  是一片，会话刚开始的 1288 上是两片）。
- **DNS**：`atyp 1` 的数据报原样转给出口的解析器（`ExitConfig::dns`；空 = 系统的：macOS 读 `scutil --dns` 里不带域名限定的
  那几个，别的读 `/etc/resolv.conf`，都没有就 1.1.1.1；连着 4 个问题没回答就换下一个），回答按原样回来。客户端不用知道出口
  那边的解析器是谁；名字也可以直接放在 TCP 的请求里（`atyp 3`）。

### 能到哪

`ExitConfig { lan, local, dns, … }`（Node：`listen({ exit: { lan?, local?, dns? } })`）。默认只到公网：

| 目的地 | 默认 |
| --- | --- |
| 公网地址 | 可以 |
| 私有网段（RFC 1918、100.64/10、链路本地、fc00::/7）：出口的局域网 | 不行，`lan` 才行 |
| 回环：出口这台电脑自己 | 不行，`local` 才行 |
| 0.0.0.0/8、组播、广播、240/4 | 永远不行 |

域名按解析出的地址判（映射成 IPv6 的 IPv4 按 IPv4），不允许的回状态 4。会话结束时一行日志：
`link exit <对端>: tcp N flows (F failed) up … down …, udp up … down … dropped …`（`Session::exit_stats()`）。

### 隧道：IP 包变回流（`uu-link-tunnel`）

系统的 VPN 接口（iOS 的 Packet Tunnel、Android 的 VpnService、Linux 的 TUN）给的是 IP 包，出口带的是流。`uu-link-tunnel` 是中间
那一层，不碰任何网卡：包进（`Tunnel::send`）、包出（`Tunnel::recv`），哪个系统的接口都是外面几行胶水。

```
设备的 App ── 内核的 TCP ──▶ VPN 接口 ──IP 包──▶ Tunnel ──流 / 数据报──▶ Link 会话 ──▶ 出口 ──▶ 网站
                                                  │
                             这一头自己的 TCP（smoltcp）把设备的每条连接在本地接住
```

- **TCP**：设备每发一个新的 SYN，这里就在那个目的地址和端口上「应答」——设备以为连上了网站，其实连的是隧道自己的 TCP
  （smoltcp，一个不做 I/O 的协议栈）；连接的字节接到一条出口的流上。所以设备的 TCP 只跑「App ⇄ 隧道」这一段内存里的路
  （不丢包、没有延迟），有丢包的那一段还是 Link 自己带，上面「传的是流」的好处原样留着；设备的第一个数据包一到，请求就
  跟着流的头一起发出去（首字节仍然 ≈ 1 个 RTT）。
  - 半关、重置两个方向都对应：设备的 FIN ⇄ 流的 FIN，设备的 RST ⇄ 流的 reset；出口连不上（状态非 0）时设备收到 RST。
  - 背压是连着的：流写不动时不再从设备的连接里读（它的接收窗口关上，设备的 TCP 自己停），设备读得慢时不再从流里读
    （流的窗口关上，出口停读网站）。中间只有几块 32 KiB 的缓冲。
  - 每条连接两块缓冲（`tcp_receive_buffer` 64 KiB、`tcp_send_buffer` 128 KiB）；最多 `max_tcp_flows`（512）条，满了收掉闲了
    30 s 以上里最久的那条，没有就回 RST。握手 10 s 没完成的收掉；发出去的数据 120 s 没人确认的收掉；闲着的连接不动。
  - **停读的下载**：设备上的 App 不读了（暂停的视频、挂起的下载），那条流没读的数据就停在会话里，占一条流的窗口——而所有
    流合用一个接收窗口（下面「紧凑档」），停读的多到占满它，别的连接也都不动了。所以 10 s 一个字节都没被设备收走的下载算
    「停住」，同时停住的超过 `max_stalled`（4；紧凑档 3）就把停得最久的重置（`tcp_shed`）。设备的 TCP 当时窗口是 0，这个
    RST 它不一定认（正好有一个探测字节在路上时序号对不上）；那它一开口（App 接着读、窗口打开）就得到一个对得上的 RST。
- **UDP**：不经协议栈，直接拆包 / 装包。设备的一个（源地址，源端口）一个流号，发往哪都用它（对面的 NAT 行为见上面
  「UDP」）；回来的数据报按流号装回一个发给那个套接字的包（源地址是真正的对端）。`udp_idle`（120 s）没用就忘掉，最多
  `max_udp_flows`（512）个，满了忘最久没用的。带校验和，IPv4 / IPv6 都行；分片的包、ICMP、别的协议不带（计在 `not_carried`）。
- **DNS**：`TunnelConfig::dns` 是告诉设备的解析器地址（隧道自己的、路由进隧道的随便哪个地址）；发往它 53 端口的 UDP 走出口
  自己的解析器（`UdpPeer::Resolver`），回答装成从那个地址回来的包。设备不用知道出口那边的解析器是谁，DNS 也不会漏到设备所在
  的网络。发往别的地址 53 端口的照普通 UDP 带。
- **MTU** 1280…1500（`TunnelConfig::mtu`，缺省 1500）：TCP 是字节，和到服务端那条路的 MTU 无关（不像 IP 包隧道要给封装让出
  几十字节）；UDP 的包原样从出口发出去，所以不超过公网的 1500。试过 9000：TCP 不更快（瓶颈不在包数），大的 UDP 包带不了。
- 隧道跟着会话：会话结束 `recv` 返回 `None`；`stop()`（或丢掉 `Tunnel`）把所有连接重置。`stats()`：包和字节的进出、TCP 流数
  （开过的 / 开着的 / 拒掉的 / 因停读收掉的）、UDP 流数、没带的包。
- **紧凑档**（内存小的进程：iOS 的 Packet Tunnel 扩展只有 50 MB）。两处一起用：
  - 会话 `DialOptions::compact`：客户端这头每条流最多留 1 MB 没读的（平时 4 MB）、所有流合计 6 MB（平时 32 MiB）、发出去
    还没确认的 3 MB（平时 noq 的上限）、没取走的数据报 1 MB（平时 4 MB）——传输里最多十来 MB，不管设备上的 App 怎么读。
    代价：一条连接一个来回最多走 1 MB，往返 100 ms 时是 80 Mbps、200 ms 时 40 Mbps（多条连接各算各的）。
  - 隧道 `TunnelConfig::compact()`：384 条连接，每条 16 + 32 KiB 的缓冲（全满也就 18 MB），UDP 256 个，停读的下载 3 条。
- 接口的地址、路由是外面的事。**到服务端自己的那条路不能进隧道**（Link 的包要走真的网卡）：iOS / Android 的扩展自己发的包
  系统本来就不绕回去，Linux 上别把服务端的地址路由进 TUN。

**实测**（2026-12-16，两个 Linux 容器，同上面那张对比表的做法；客户端容器里 `uu-link-probe tun` 开一个 TUN，内核的 TCP 把
`target` 的地址路由进去，`exit-bench --direct` 连它——所以走的是「内核 TCP → TUN → 隧道 → 流 → 出口 → target」）：

| 路（往返） | 新连接首字节 p50：TCP / 流 / 隧道 | 下载 / 上传：普通 TCP | 直接用流 | 经隧道 |
| --- | --- | --- | --- | --- |
| 不限速，不加延迟 | 0.6 / 1.2 / 1.3 ms | 29 / 39 Gbps | 2306 / 2464 Mbps | 2733 / 2337 Mbps |
| 100 Mbps，40 ms，不丢 | 103 / 51 / 51 ms | 69 / 74 Mbps | 73 / 77 Mbps | 79 / 78 Mbps |
| 30 Mbps，42 ms，丢 1 % | 107 / 53 / 52 ms | 5.5 / 3.3 Mbps | 24.6 / 25.0 Mbps | 25.4 / 22.6 Mbps |
| 10 Mbps，120 ms，丢 3 % | 264 / 131 / 129 ms | 0.9 / 0.8 Mbps | 6.2 / 6.3 Mbps | 7.8–8.2 / 7.6–8.1 Mbps（3 次；另有一次下载 1.2） |
| 1 Gbps，10 ms，不丢 | 27 / 15 / 14 ms | 901 / 899 Mbps | 271 / 310 Mbps | 768–773 / 486–847 Mbps |

- 隧道这一层不拖慢：每种路上「经隧道」和「直接用流」一样（不限速时一个核的 60–70 % 带 2.3–2.7 Gbps；手机的网到不了这）。
  有丢包的路上内核的 TCP 经隧道走是它自己直连的 5–9 倍，新连接首字节一半——上面「和普通 TCP 比」的结论对系统里所有的
  App 都成立了，不只是直接用流的那个。
- 千兆那一行「直接用流」只有隧道的一半、每次差得多：`exit-bench` 一口气读写，BBR 起步时冲过头（上传丢了 671 个包）；隧道
  有背压，发得平。是 Link 起步阶段的事，不是出口的上限（还没修，「还没做」）。
- 收尾干净：2000 条短连接后 0 条开着，进程常驻内存 14.6 MB（8 条并行下载 + iperf3 时 21–28 MB）。UDP：iperf3 50 Mbps 双向、
  1448 和 1472 字节的包（两片）都是 0 丢；200 Mbps 丢 1.3 %。
- 整机的流量都进隧道（默认路由指进 TUN，`resolv.conf` 指隧道的解析器地址），真的公网：HTTPS 页面 0.14–1.1 s 打开；100 MB
  下载 161 Mbps（出口那台直接下 166），20 MB 上传 102 Mbps（直接 108）——到顶的是那条宽带。
- 紧凑档（`tun --compact`）：不限速 2099 / 1874 Mbps，100 Mbps / 40 ms 71 / 76，1 Gbps / 10 ms 474 / 394（8 条并行 722），
  30 Mbps 丢 1 % 27.3 / 27.4——和平时那档一样；进程常驻内存 17–21 MB。只有又快又远的路上一条连接碰到 1 MB 的流窗口：
  300 Mbps、往返 100 ms 时下载 63–66 Mbps（平时那档 197–208）。

### 实测

2026-12-15 / 16，M 系列 Mac，release。`uu-link-probe target`（一个收发字节的 TCP 服务 + UDP 回声）当网站，`serve --exit local`
当出口，`exit-bench` 当客户端（「测试工具」）；本机的几行经 `uu-link-netem`。

| 路径 | 新连接首字节 p50 | 下载 / 上传（一条连接） | 4 条并行 | UDP 往返 p50 |
| --- | --- | --- | --- | --- |
| 本机回环（不经出口的直连 TCP：0.6 ms） | 1.4 ms | 760–885 / 890–927 Mbps | 1037 Mbps（8 条） | 0.7–0.9 ms |
| 单程 20 ms，100 Mbps | 46 ms | 80.5 / 80.1 Mbps | 92.6 Mbps | 44 ms |
| `5g`（30 Mbps，RTT ≈ 95 ms，丢 1 % + 成串） | 96–100 ms | 20–26 / 15–26 Mbps | 27 Mbps | 92–94 ms |
| `bad` | 185 ms（p90 390–600） | 0.7–0.9 / 0.5–0.6 Mbps | | 173 ms，19–33 % 丢 |
| **公网**：家里的 Mac 当出口，美西的 VPS 当客户端，打洞的直连，RTT 37 ms | 40 ms | 434 / 336 Mbps（256 MiB；96 MiB 282 / 268） | 477 Mbps | 38 ms，0 丢 |

- 公网那一行：同一条路上 `ssh` 管道（普通 TCP）传 96 MiB 是 150–400 Mbps，出口不比它慢。那台 VPS（2 核）上客户端进程
  占 89 %（下载）/ 98 %（上传）的一个核：到顶的是它，不是路（流窗口 1.875 MB、noq 没打补丁时是 301 / 279 Mbps）。经出口开一个真的 HTTPS 页面：TLS 握完 203 ms、首字节 307 ms；从 CDN 拉 50 MB
  102 Mbps；对面看到的是家里的地址；默认策略下出口的局域网和回环都连不上（SOCKS 报 2）。
- 首字节 ≈ 1 个 RTT + 出口连网站的时间，UDP 往返 ≈ RTT：出口这层几乎不加延迟。
- `5g` 的一条连接每次差得多（上传 15–26 Mbps）：成串的丢包把丢包率推到闸门附近时 BBR 会垮一下。

**和普通 TCP 比**（同一条路、同一个 `target`，`exit-bench --direct` 是不经出口直接连）。问题是「传流」比「传 IP 包」的隧道
强在哪：IP 包隧道里的 TCP 自己端到端地扛这条路上的丢包，所以隧道最好也就是下表「普通 TCP」那一列（还要再扣封装）。
2026-12-16，两个 Linux 容器（arm64，内核的 cubic），两头的网卡各挂 `tc netem`（单程的延迟 / 丢包 / 限速，关掉 TSO / GSO / GRO）：

| 路（往返） | 新连接首字节 p50：TCP / 出口 | 下载 / 上传：普通 TCP | 下载 / 上传：经出口 |
| --- | --- | --- | --- |
| 100 Mbps，40 ms，不丢 | 102 / 48 ms | 78 / 91 Mbps | 86–88 / 88 Mbps（刚连上就传；先开过 20 条连接再传 71 / 77） |
| 100 Mbps，40 ms，丢 0.1 % | 98 / 51 ms | 13.4 / 13.7 Mbps | 78 / 80 Mbps |
| 30 Mbps，42 ms，丢 1 % | 107 / 52 ms | 3.9 / 3.8 Mbps | 25.7 / 24.1 Mbps |
| 10 Mbps，120 ms，丢 3 % | 267 / 129 ms | 0.8 / 0.9 Mbps | 5.1 / 6.4 Mbps |
| 1 Gbps，10 ms，不丢 | 27 / 14 ms | 907 / 888 Mbps | 430 / 479 Mbps |

- 有丢包的路上经出口是普通 TCP 的 6–7 倍：丢包那一段由 Link 的拥塞控制带（丢包闸门 + BBR），不是 cubic。成串丢包更悬殊
  （`loss gemodel` 0.2 % 进、8 % 出的那种，普通 TCP 16 MiB 传了 19 分钟）。
- 新连接首字节是一半：请求跟着第一个包走，不先握手。
- 干净的路上打平；千兆上这一次输一半——一口气读写的流在 BBR 起步时冲过头丢包，有背压的隧道在同一条路上是 770–850 Mbps（「隧道」的实测）。
- 表里每一格是一次 4–256 MiB 的传输，不是多次的中位数。

## 统计与日志

每端每 10 s、每次路径变化、结束时记一行（日志经 App 设的 sink，没设就进 `tracing`）：

```
link: <path> <iface> rtt <min>/<p50>/<p90> ms loss <FEC 前 %> fec <FEC 补回的片> nack <补回>/<发出> lost <帧> skip <帧>
      freeze <次>/<ms> rate <目标>/<实发> Mbps cuts <按延迟>/<按丢包> jitter <ms> ms fps <送出的帧> input <p50>/<p90> ms (<n>)
      audio loss <%> red <r>
```

RTT 取最近 10 s（每 250 ms 采一次所选路径的 RTT）。媒体字段由媒体层填（`set_media_stats`），没有的那段整段不写。
日志里的每一行是**这一段**的：计数（FEC、NACK、丢帧、跳帧、冻结、降码率、输入次数）是距上一行的差，fps、实发码率和 FEC 前的丢包率是
这一段的（媒体层的 `MediaStats::since`；丢包率由收到 / 没收到的媒体数据报计数 `media_received` / `media_missing` 算，服务端的来自
反馈。以前读的是 2 s 的窗口，10 s 一行时常常是 0 %，而同一段里 FEC、NACK 补回了分片）；第一行从会话开始算；`link[phone]:` 的计数同样是客户端两次 `link.stats` 之差。`stats()` / `link.stats` 仍是从会话开始累计。
服务端记两行：`link[server]:`（自己）和 `link[phone]:`（客户端最近一次 `link.stats`）。另有
`link session opened <设备> <path>`、`link session closed <设备> after <s> s: <原因>`、`link path <旧> → <新> (<地址>)`，
以及路径和网卡的 `path:` / `network:` 行（「直连不通时换路」的「日志」）。

`link.stats` 对象（驼峰）：`path, iface, remote?, rttMinMs, rttP50Ms, rttP90Ms, bytesSent, bytesReceived, packetsLost,
datagramsSent, datagramsReceived, datagramDrops`，以及有值的媒体字段 `lossPct, fecRecovered, nackRecovered, nackSent, lostFrames,
skippedFrames, freezeCount, freezeMs, rateTargetMbps, rateSentMbps, rateCuts, rateLossCuts, jitterMs, fps, inputP50Ms, inputP90Ms, inputN, audioLossPct, audioRed`。

### 逐帧跟踪

给实测调优用：Mac 服务在 `LinkOptions.traceDirectory`（`YOYO_LINK_TRACE`，App 设成日志目录的 `link-trace/`，`off` 关）里给每个
会话写一个 `<开始时间>-<设备>.jsonl`，一行一个 JSON 对象；整个目录超过 2 GB 时开新文件前删最旧的。日志里有一行
`link <设备>: trace <路径>`。每条记录有 `t`（类型）和 `at`（Mac 的开机时钟，ms：文件里 Mac 一侧的时间都是它）：

- `session`（设备、路径、远端地址）、`clock`（每 5 s：媒体层的会话时钟 `mediaUs` 和墙钟，对上 `at`）、`end`。
- `cap`：ScreenCaptureKit 的每次回调：`st`（SCFrameStatus，0 = complete）、`gated`（被 fps 闸门丢掉）、`seq`（最新收下的画面号）、
  `latMs`（显示 → 回调）。
- `enc`：每张编出去的画面：`seq`（采集号）、`frame`（Link 帧号）、`kind`、`bytes`、`encMs`、`bitrate`、`capWaitMs`（回调 → 开始编）、
  `capToSentMs`、`sendMs`（`send_frame`）、`sinceLastMs`；`missed`（上一张编出去之后收下了却没编的画面数）和 `cause`：
  `held` = 期间 `can_send_frame` 关过（Link 的队列满），`busy` = 没关过（循环在编码、在等 fps 上限）；`heldChecks` / `heldMs`
  （关了几次、多久）、`capSleepMs`；`gate`：关着时媒体层的数（`why` = `queue` / `space`、`own` / `transport` 排队字节、`budget`、
  `limit`、`estimate`、`targetBps`、`pacingBps`，FFI 的 `send_gate`）。`drop`：编码器丢掉的画面。
- `tx`：媒体层每帧的出口（`take_tx_traces`；时间已换成 Mac 的开机时钟）：`enq`（进队列）、`firstOut` / `lastOut`（第一个 / 最后一个
  原始数据报离开限速器）、`acked`（手机的帧报告说已解码）、`lost`、`au` / `wire` 字节、`dgrams`、`parity`、`retx`（为 NACK 重发的片）、
  `ahead`（前面排着的字节）、`targetBps`、`pacingBps`、`fec`、`queueDelayMs`、`rttMs`。帧报告到了，或进队 3 s 后写出。
- `rate`：`TargetBitrate`（`targetBps`、`encoderBps`）；`need`：恢复帧 / 关键帧请求；`stats`：每秒的 `stats()`（`phone`：`peer_stats()`）。
- `phone`：手机每 2 s 的 `report`（播放报告本身，`clock` = 手机的 `hostMs` / `hostNowMs` / `mediaUs` / `wallMs`），它带来的
  `rx`（手机媒体层每帧的结局，`take_rx_traces`：`fate` = delivered / skipped / lost、`firstMs` / `lastMs` / `completeMs` / `decidedMs`
  = 手机会话时钟、`shards`、`fec`、`retx`、`nacks` = 为它发的 NACK 条数）和 `ph`（手机解码、显示：`arrivalMs` = 手机开机时钟，
  `decodedMs` / `shownMs` 是距到达的 ms，`decodeMs`、`ok`；`e2eMs` = 手机墙钟到达 − Mac 采集时间，含两边时钟差）。

`scripts/link-trace.py [文件]`（默认最新的一个）读它：每 10 s 的 fps 漏斗（采集 → 闸门 → 编码 → 没编的原因 → 发出 → 手机
送达 / 跳过 / 丢 → 显示）、各段延迟的 p50 / p90 / p99 / max、闸门原因、码率目标、手机上最长的几段空白和其间那些帧的结局；
`--frames out.csv` 按帧号把 `enc` + `tx` + `rx` + `ph` 拼成一行一帧。

## WebRTC（浏览器）

浏览器打不开任意的 UDP / QUIC，也钉不住自签的证书；WebRTC（RTCPeerConnection + DataChannel）Safari / Chrome / Firefox 都有，
自带 ICE（局域网、路由器映射、STUN 打洞）和 DTLS。所以 Link 有第二种传输 `rtc`：一条 PeerConnection 就是一个会话，上面跑
**同一个**会话协议 v1（hello / welcome、控制消息、RPC、数据报通道 1–15）和**同一个**媒体层。服务端用
[str0m](https://github.com/algesten/str0m)（sans-IO 的 ICE / DTLS / SCTP，和 Link 自己的驱动方式一样：一把锁下「改 → 取完输出」，
每个连接一个计时任务），跑在端点自己的 UDP 套接字上（`EndpointConfig::rtc`）。选它是因为：没有自己的线程和 I/O（能放进 Link 的
tokio 运行时和套接字）、有完整的 ICE（服务端也打洞）、数据通道全（协商 id、部分可靠、DCEP）、纯 Rust 能交叉编到 iOS / Linux；
webrtc-rs 自带线程和异步栈，libdatachannel 是 C++。

服务端的 host 候选里有回环地址（`127.0.0.1`、`::1`：同一台机器上的页面用得上）。但回环地址只能和回环地址说话：从 `::1` / `127.0.0.1`
发往别的地址，系统直接拒（macOS：EINVAL / EADDRNOTAVAIL）。同一台机器上的浏览器拿到麦克风权限后，从它所有的网卡地址（ULA、Tailscale、
虚拟机网桥）往回答里的回环候选发检查，系统照收；str0m 一旦把这样的一对当成提名的（Chrome 在上面带了 USE-CANDIDATE），之后服务端发的
每个包都失败——会话还在，服务端却哑了（RPC 没回应，ICE 重启又落回同一对）。所以 hub 把「从非回环地址发到回环地址」（及反过来）的包直接丢掉，
不交给 str0m（`hub::answerable`）：这对永远成不了，同样的检查发到网卡地址照常（`tests/rtc.rs` 的 `rtc_loopback_candidate_from_elsewhere`）。
另外回答里的回环候选只给 offer 里自己也有回环候选的客户端（同一台机器上、会收集回环地址的，比如 core 自己的客户端）；浏览器不收集回环地址，
别的机器也到不了它，给了只会招来回不去的那种对。回答里除了回环再没别的候选时（这台电脑没有网络）照给（`loopback_only_for_loopback`）。

| QUIC 会话的部分 | WebRTC |
| --- | --- |
| 控制流 | DataChannel `control`，negotiated id 0，有序、可靠；同样的帧（`u32 BE 长度` + JSON），不管消息边界 |
| 每条 RPC 流 | 客户端新开的 DataChannel `rpc`（DCEP），有序、可靠。请求头帧 + 体；体的结束 = 一条零长度消息（FIN）；回答一样；不带 FIN 关掉通道 = 重置。客户端读到回答的 FIN 后关掉通道（服务端不关完成了的通道：关通道的一方会复用 SCTP 流号，服务端去关会和客户端的下一条撞上）；同时最多 32 条 |
| 数据报 | DataChannel `dgram`，negotiated id 1，`ordered:false, maxRetransmits:0`；一条消息 = 一个数据报（同样的字节，字节 0 = `通道<<4\|1`），最大 1200 字节（含头：一个 SCTP 包） |
| 关闭代码 + 原因 | `control` 上的 `{"t":"bye","code":n,"reason":"…"}`，然后关 PeerConnection（250 ms 后）。收到的一方按 `code` 关 |
| 路径的 RTT | 选中的候选对上 ICE 保活（STUN）的往返（服务端每 ≤ 250 ms 一次检查，str0m 每 250 ms 报一次）；客户端用 `getStats()` 的 `currentRoundTripTime` |
| 路径种类 | 对端地址私有 → `lan`；客户端到了服务端在答复里给的 host 地址（网卡的、路由器映射的）→ `direct`（服务端：有映射或对端给的是公网 host）；其余（srflx / prflx）→ `punched`。没有 `relay`（这一轮没有 TURN） |
| 断开 | 服务端：ICE `disconnected` 10 s → 会话结束（`timed out`）；PeerConnection / `control` 被关 → 结束（对端，没有代码）。浏览器（link-web）：PeerConnection 或 ICE 一到 `disconnected` / `failed` 就结束；开着视频流时 3 s 什么都没收到（服务端每 2 s 有 `link.stats`，还有流的保活）就结束，别的时候 20 s——有别的路的页面几秒内回落 |

- 发送缓冲：会话自己的数据报队列（1 MiB，同 QUIC）在前，SCTP 在 `dgram` 上最多存 1 MiB（含在途的）；队列满了挤掉最老的没发的（新的赢）。
  `datagram_send_buffer_space` 只算会话自己的队列（SCTP 那 1 MiB 是在途的，见下）。流的写在通道存够 192 KiB 时等。
- 消息切成 ≤ 16 KiB：没有 SCTP 消息交错（RFC 8260），大消息会挡住别的通道。

### 信令

浏览器把 offer 经**某条路**（宿主自己的 HTTP、uu 的中继、本机程序）交给服务端，拿回 answer：

- 客户端 → `{"v":1,"offer":"<SDP>","device":{"id","name"}}`。不 trickle：等 ICE 收集完（≤ 1 s）再发；mDNS 的 `.local` host 候选可以带
  （服务端跳过解析不了的：对端的检查到了照样按 prflx 认出来）。
- 服务端 → `{"v":1,"answer":"<SDP>","fingerprint":"sha256:<hex>","binding":{id,key,sig},"sig":"<b64 r‖s>"}`（offer 带了 `rk` 时还有
  `"restarts":true`，下面「换网络」）。`fingerprint` = 服务端 DTLS
  证书的 SHA-256，小写十六进制不带冒号；`binding` 就是 `/status.link` 的绑定；`sig` = **身份钥匙**（P-256）的 ECDSA-SHA256，签的是 UTF-8 的
  `"yoyocontrol-rtc-v1:" + hex(SHA-256(offer SDP 的字节)) + ":" + fingerprint`。
- 客户端核对 `SHA-256(binding.key) == 钉住的指纹`（同 Link 的绑定）、用 WebCrypto 验 `sig`、answer SDP 的 `a=fingerprint:sha-256 AA:BB:…`
  （去冒号、小写）等于 `fingerprint`；任何一项不对都是硬失败。签名不覆盖 answer 的其余部分（ICE 凭据、候选）：改了它们只会连不上——DTLS
  还是要出示签过的证书——而能改 answer 的路本来就能把它扔掉。
- 服务端的候选：每个网卡地址在 rtc 端口上（host）、路由器映射（`add_rtc_external_addr`，也作为 host 给出）、配了 STUN 时问来的公网地址
  （srflx，`RtcConfig::stun_servers`，每 5 min 和网络变化时重问）。每个公网 IPv4 候选在应答里还以 NAT64 地址再给一次
  （`64:ff9b::<v4>`，同一端口，优先级低一点，`signal::with_nat64`）：只有 IPv6 的网络（5G + NAT64）上的浏览器用不了 IPv4 候选
  （Safari 不像系统给 App 那样合成 IPv6），经运营商的 NAT64 这个地址就到了同一个 IPv4 地址和端口；它的检查以 NAT64 的 IPv4 到达，
  ICE 当 peer-reflexive 认。只在 SDP 里，str0m 不知道它（服务端不从它发）；没有 NAT64 的网络上这对候选只是连不通。`RtcConfig::external_only`：只给映射和 STUN 的（容器、经 netem 的测试）。
  客户端用宿主给的 `iceServers`（默认没有；uu 的网页和 nest 给 `stun:stun.cloudflare.com:3478`；uu 的网页每次拨之前还向中继要 relay1 的
  TURN，`RELAY.md`「TURN」：直连不上时浏览器经它转发；服务端认得出：选中的对端地址是 offer 里 `typ relay` 的候选，路径就是 `relay`）。ICE：服务端是完整的 ICE（不是 lite：
  它也要发检查去打洞），客户端是 offer 方（controlling）。
- 认证不变：`control` 上 `hello.credential`（设备令牌 / 主人模式的凭据）。`AuthRequest.client_key` / `Session::remote_id()` =
  `"dtls-sha256:<hex>"`（浏览器 DTLS 证书的指纹，offer 里的 `a=fingerprint`，DTLS 验过）：设备令牌第一次用时绑定它，像绑定 Link 钥匙一样。
  所以浏览器要一直用同一张证书（`RTCPeerConnection.generateCertificate({name:"ECDSA",namedCurve:"P-256"})` 存进 IndexedDB）；换了证书 =
  重新配对（Chrome 的证书最多一年）。
- 守卫：一个 offer = WebRTC 那池里一个不会被请走的位置（见「守卫」）；10 s 内要连通（ICE + DTLS + SCTP，`control` 打开），之后 5 s
  内 `hello`。失败（连不通、没 hello、`unauthorized`）记在信令请求的来源 IP 上，只封 WebRTC（宿主知道来源时传给 `accept_rtc_offer`；
  不知道就不计）；冷却中的来源 → `Denied(RateLimited)`，满了 → `Denied(Busy)`。

入口（都是通用的）：

1. Rust：`Listener::accept_rtc_offer(offer_json, source: Option<IpAddr>) -> answer_json`（`ServerOptions::rtc_identity`：身份钥匙
   `rtc::IdentityKey::new(97 字节)` 或任何 `IdentitySigner`）。会话从同一个 `Listener::accept()` 出来，`transport() == Transport::Rtc`。
   Swift `LinkListener.acceptRtcOffer(offerJson:sourceIp:)`（`ServerSettings.identityKey`），Node `listener.acceptRtcOffer(json, ip?)`
   （`listen({ identityKey })`）。
2. Mac `POST /link/rtc`（unix socket，`LOCAL-API.md`「浏览器的 Link」）；Linux 同样在令牌监听上。
3. 中继 `POST /v1/rtc/<fp>`（`RELAY.md`「WebRTC」）→ Mac 控制连接上的 `{"type":"rtc",…}` → `rtc-answer` / `rtc-error`。
4. 拨的一方（测试、工具、Node）：`Endpoint::dial_rtc(signal, fingerprint, hello, opts)`——`signal(offer_json)` 把 offer 送到上面任何一个入口、
   返回 answer。str0m 当 offer 方，和浏览器做的一样（Swift `LinkEndpoint.dialRtc(signaler:…)`，Node `endpoint.dialRtc(signal, fp, hello)`）。

UDP 端口：rtc 自己一个套接字（`0.0.0.0` 和 `[::]`，或 `bind_ips`；按包的目的地址认出是哪个候选），默认 Link 端口 + 1（uu 的 Mac / Linux：
47821；被别的程序占着时只有 rtc 换到随机端口，Link 端口不变）；外网直连开着时同样做端口映射（UDP）。

### 换网络：ICE restart

浏览器的网络变了（Wi-Fi ↔ 5G、换了 Wi-Fi），原来那对候选就断了。会话不重拨，只重新找路：同一个 RTCPeerConnection 做 ICE restart，
DTLS、SCTP、通道、会话（令牌、正在放的视频）都不变。

- 第一次 offer 带 `rk`：一个只有浏览器知道的秘密的钥匙（`hex(SHA-256(秘密的 UTF-8))`，`newRestartSecret`）。支持的服务端记下它
  （连接 ↔ 钥匙），answer 里多一个 `"restarts": true`；旧的服务端不认这个字段，answer 里也就没有，浏览器照旧在断路时结束会话。
- 重启的 offer：`pc.createOffer({iceRestart: true})`（新的 ICE 凭据、重新收集的候选），`{"v":1,"offer","device","restart":"<秘密>",
  "rk":"<下一次的钥匙>"}`，走和第一次一样的信令路（中继 / 信令服务）。服务端按 `SHA-256(restart)` 找到连接（钥匙用一次就作废），核对 offer 的
  DTLS 指纹是同一个浏览器的，str0m `accept_offer` 接下新的凭据和候选，answer 照常签名（浏览器照常验）。找不到 / 不是同一个浏览器：
  `InvalidArgument`，记一次失败（守卫）。中继只见过钥匙，见不到还能用的秘密。
- 什么时候重启（`LinkSession`）：ICE `disconnected` / `failed` 了 1 s 还没自己回来；或者什么都没收到超过空闲限度（看视频时 3 s，
  浏览器自己认出断路往往要 5–7 s）；或者浏览器说网络变了（`online`、`navigator.connection` 的 `change`：旧路也许还通，先把新候选交过去）。
  每次重启后等 4 s 听对方的消息（`link.stats` 每 2 s 一条），没听到再来，最多 15 s（`RECOVER_MS`）；服务端拒绝了就不再试，会话结束。
  这期间 `session.recovering` 为真（`onRecovering`），找回来了 `recoveries` 加一。
- 服务端：一条连接的路断了（str0m 的 ICE `Disconnected`）后留 10 s（`LOST_GRACE`）；收到重启时从那一刻重新算。
- 实测（headless Chrome ↔ probe，经 netem 每 14 s 黑 6–10 s，`npm -w packages/link-web run e2e -- --netem handover --netem-args "…"`）：
  黑了 3 s 认出、重启，路一通 0.5 s 内就回来，会话不断、视频从下一个关键帧接着放；以前同样的黑屏会话直接结束、重拨。

### SCTP 的拥塞控制：交给媒体层

SCTP 自带的 Reno 窗口在随机丢包的路径上会塌：5G 的 1 % 丢包让它每个 RTT 减半，媒体层按延迟调出来的码率根本发不出去（最初经 netem `5g`：
目标 3.5 Mbps，实发 0–0.5 Mbps，ping 几秒）。服务端的 SCTP 是我们的（str0m → sctp-proto），所以 `link/vendor/sctp-proto` 是 0.10.8 加
uu 的补丁（每处标 `uu patch`），让它像 QUIC 上的 MediaCc 一样不碍事：

- 窗口：起始 1 MiB，**丢包不缩**（快速恢复不减半）；超时（T3，真的断了）减半、不低于 1 MiB；快速恢复里也照样增长。发多少由媒体层的
  码率控制（按延迟）和它的步调决定；会话对每个流 / `dgram` 通道在 SCTP 里存多少有上限（上面）。
- 不可重传的块（`maxRetransmits:0`）：SACK 报告它在「最高新确认 TSN」之下缺了，就当丢了，马上放弃（FORWARD-TSN 跟着就发），不等第三次
  报告、不等 T3。FORWARD-TSN 跳过对端已经确认（gap-ack）的块：以前它停在那里，每个往返只跳过一个丢了的数据报，丢包比这多时在途的越积越多
  （5G 上一分钟积到 25 000 个块）。同一个 FORWARD-TSN 半个 RTO 内不重发（过时的 FORWARD-TSN 让对端立即回 SACK，SACK 又引出 FORWARD-TSN：
  在丢包的路上互相喂，SACK 塞满了回程）。
- 快速重传：恢复期间新报告缺了三次的块也快速重传（RFC 4960 一次恢复只重传第一个丢的，其余的等 T3，而 T3 会把整个窗口重发一遍）。
- SACK 最多 200 个 gap、16 个重复 TSN（一个包装得下；以前更大的 SACK 让 DTLS 拒绝，连接断了）。RTO 最小 200 ms、初始 1 s（RFC：1 s / 3 s）。
- 每个包上不再扫整个在途队列（没有限时消息时跳过过期检查、没有 T3 标记时跳过重传扫描、TSN 表用 FxHash、有序队列追加不再整体排序）：
  以前丢包时在途的一多，收一个包要 1 ms，接收线程跟不上，延迟（连 ICE 的 RTT）涨到几秒。
- 空消息（流的 FIN）按 RFC 8831 §6.6 发一个字节（以前根本没发出去）。

浏览器→服务端方向（输入、反馈、NACK、RPC 请求）是浏览器的 SCTP（Chrome 的 dcsctp），我们改不了；这个方向的流量小，实测（下面）输入
确认、NACK 补回都正常。

### 实测

`uu-link-probe dial-rtc`（str0m 当浏览器）和真的无头 Chrome（`packages/link-web` 的 e2e，`@yoyocontrol/link-web` 拨，wasm 媒体层），
服务端是 `uu-link-probe serve-rtc`，经 netem 时客户端只能经 `uu-link-netem` 到服务端（`--advertise <netem>` `--advertise-only`）。
2026-11-03，M 系列 Mac，release；QUIC 那列是上面「测试工具」的表：

| | rtc 回环（probe / Chrome） | rtc 经 netem `5g`（probe） | rtc 经 netem `5g`（Chrome 156） | QUIC 经 netem `5g` |
| --- | --- | --- | --- | --- |
| 到 `welcome` | 8.6 ms / 229 ms（Chrome 含 ~130 ms 收集候选） | 540–550 ms | 793 ms（收集 135 + 连通 446 + hello 94） | 197 ms |
| RPC echo p50 / p90 | 0.32 / 0.37 ms / 0.9 / 1.6 ms | 196 / 205–576 ms | 103 / 108 ms | 94 / 101 ms |
| 8 MiB RPC 下载 | 768 / 464 Mbps | 6–13 Mbps | 12.7 Mbps | 22 Mbps |
| 控制消息往返 p50 / p90 | 0.07 / 0.08 ms / 0.2 / 0.2 ms | 95 / 102 ms | 98 / 104 ms | 94 / 101 ms |
| 50 Hz 数据报 ping p50 / p90 / p99 | 0.46 / 0.79 / 2.4 ms / 0.8 / 4.6 / 6.5 ms，0 丢 | 103 / 109 / 118–124 ms，5.5–8 % 丢 | 104 / 108 / 129 ms，6 % 丢 | 96 / 101 / 110 ms，5.3 % 丢 |
| 8 Mbps 数据报负载（客户端→服务端） | 0 % 丢 | 4.4–4.6 % 丢，7.6 Mbps 送达 | — | 3.6 % 丢，7.7 Mbps |
| 60 fps 合成视频（20 s） | 60 fps 26 / 29 Mbps，0 丢 | 63 fps 16.3 Mbps，码率 22.6 / 实发 20 Mbps，丢 1 帧 | 55 fps 13.7 Mbps，5 次冻结共 1.6 s，丢 5 帧 | 60 fps 7.3 Mbps，4 次冻结共 1.25 s |
| 输入确认 | 114 / 114，p50 5 ms / 200 / 200，p50 3.2 ms | 214 / 215，p50 / p90 106 / 114 ms | 200 / 200，p50 / p90 106 / 109 ms | 215 / 216，101 / 106 ms |

- 码率跟着媒体层的目标走（经 netem 22–23 Mbps 目标、实发 20–22 Mbps，30 Mbps 的瓶颈），ping 和输入在 RTT 上：SCTP 不再是卡住的那一环。
- 慢的两项：`welcome`（ICE + DTLS 1.2 的两个往返 + SCTP 的四次握手 + hello，约 5.5 个 RTT；QUIC 是 2 个）和可靠的大下载（一条流在 SCTP 里
  最多 192 KiB，丢包要等重传，经 netem 6–13 Mbps）。probe 的 RPC echo 是 2 个 RTT：str0m 开通道要等 DCEP 的 ACK 才发数据；浏览器
  （Chrome）不等，是 1 个 RTT。
- 修 SCTP 之前（同样的 netem `5g`，Chrome，B 的 e2e）：8 MiB 下载 0.7 Mbps，视频 4 fps / 0.2 Mbps、4 次冻结 4.6 s，ping p50 287 ms / p99 3.2 s、
  17.6 % 丢，输入 19 / 200 失败。

### 拿浏览器试真的服务端

```sh
cd link && cargo build --release -p uu-link-probe -p uu-link-netem
target/release/uu-link-probe serve-rtc --port 47960 --bind 127.0.0.1      # 打印 fingerprint、token、signal URL
#   signal http://127.0.0.1:47830/rtc        POST offer JSON → answer JSON（CORS 全开，只听 127.0.0.1）；GET /info
#   页面：dialRtc({ signal: (o) => fetch(url, {method:"POST", body:o}).then(r => r.text()), pinnedFingerprint: <fingerprint>,
#          credential: "Bearer probe", … })；probe 的 RPC /echo、/bytes?n=，控制 ping → pong，数据报通道 14 回显、15 计数，
#          video.open → 60 fps 合成视频
# 经 5G 损伤：服务端只给 netem 的地址
target/release/uu-link-probe serve-rtc --port 47960 --bind 127.0.0.1 --advertise '[::1]:47972' --advertise-only &
target/release/uu-link-netem --listen '[::1]:47972' --to 127.0.0.1:47961 --profile 5g &
target/release/uu-link-probe dial-rtc http://127.0.0.1:47830/rtc <fingerprint> --bind ::1 --seconds 20 [--video]
```

`--screen-clip <文件>` 让探针当一个最小的屏幕，给真的页面用（`@yoyocontrol/screen-ui` 的 e2e、它的 demo 的 `?link=`）：
`video.open` 回 `video.opened`（带 `id`），按 30 fps 循环放文件里的 H.264 AU（客户端要关键帧就从头的关键帧再来），`video.close`
停，`control.take` / `control.release` 都给。文件格式在 `tools/probe/src/main.rs` 的开头（`UUCLIP01`、宽高、每个 AU 一个
类型字节 + 长度 + Annex-B）；e2e 用浏览器自己的编码器现做一个。`welcome.principal` 是 `{device, client}`（`client` = 它看到的
客户端钥匙，测试拿来核对证书有没有存住）。

`RUST_LOG=str0m=debug,sctp_proto=debug` 打开库自己的日志（probe 的 stderr）。

## 服务端：Mac（`YoyoServer`）

`mac/Sources/YoyoServer/Link*.swift`（`#if canImport(YoyoLink)`：根 `Package.swift` 没有 `YoyoLink` 时服务照旧、没有 Link）。

- **谁来跑**：默认模式就是远程访问（`RemoteAccess`）：开着、有配对的设备或正在显示配对码时运行（同一个开关、同一个设备库、同一套控制权），
  UDP 端口默认 47820（`LinkOptions.port`）。Link 钥匙在 `<home>/link-key`。`/status` 的 `link` = `{id, key, sig, port, relays,
  direct}`（只在监听时有），`/status.features.link`；`GET /remote` 也有 `link`；信令服务的控制连接发 `{"type":"link", id, key, sig,
  relays, direct}`（`RELAY.md`「Link 绑定」）。
- **公网**：路由器给 Link 的 UDP 端口做映射（远程访问的 `PortMapper`：PCP → NAT-PMP → UPnP、租约一半时续、外网端口先要同号，
  占了就要路由器给的；跟着「允许从外网直连」开关和 `YOYO_PORTMAP=off`），日志 `link: port mapping upnp <公网>:<端口> → <本机>:<端口>`；
  映射到的地址经 `add_external_addr` 进 `direct`（`/status`、中继的 `link`），换了、没了随即更新；网络变化 2 s 后重新映射。
  停下（关开关、监听停、服务退出：最多等 2 s）删掉映射。`GET /remote` 的 `link.mapping` = `{status, address?, port?, method?}`。
- **认证**：`credential` = `Bearer <令牌>`；令牌第一次经 Link 进来时绑定客户端钥匙（存在 `devices.json` 这台设备的 `linkKey`），
  之后别的钥匙 → `unauthorized`（日志一行），重新配对后解开。`welcome.principal` = `{device: {id, name}}`（配对时的设备）。
  `Pair <配对码>`：在 Link 上配对（「配对」），日志 `link: paired <名字> (from <来源>)`。
  守卫用核心的（同远程访问的数字：60 s 内 10 次失败冷却 5 min，32 个会话，没认证的分两池，见「守卫」）。
- **RPC**：经远程访问的白名单进现有路由（`Router.handle`，认证结果就是会话的设备），流式回答照样流式。
- **提前开采集**（`CapturePrestart`）：会话一开（这里的会话就是要看屏幕），按这台设备上次 `video.open` 的参数先把 ScreenCaptureKit
  起好、编码器热好（`WarmEncoder`：新会话的第一张约多花 40–50 ms，热的时候编一张黑画面扔掉）；它的 `video.open` 参数一样就直接接着用
  （日志 `… open (…, capture started ahead)`），不一样就停掉、照旧新起；5 s 没人要就停。一台设备第一次来、上次要的是别的显示器，都照旧。
  实测（同上，`--open-after 250`）：`video.open` 到第一帧 293 ms（起采集约 140 ms：可共享内容 50–80 + `startCapture` 约 80；
  编码器 45 ms；76 KB 关键帧按 5.5 Mbps 放 128 ms）→ 只提前开采集 147 ms → 再加局域网的关键帧突发 37 ms。负载高的 Mac 上起采集
  要一秒多（一份手机的跟踪：负载 54 时第一帧 2.2 s），提前开就藏在手机连上到要流之间。
  **流结束后采集再留 10 s**（`CapturePrestart.park`，`linger`）：同一台设备 10 s 内再开（关掉画面又打开、会话重连）直接接着用，
  `startCapture`（M1 Pro 上 35–100 ms）整段省掉；编码器在留着时重新热一个；过了 10 s 或换了参数就停。
  每次起采集，第一帧到时记一行 `capture: display N started in T ms to the first frame (shareable content A ms, startCapture B ms,
  first frame C ms after[; the display was asleep])`：真实使用里两次打开隔得久，`linger` 留不住，冷启动在关键路径上（2026-12-17 手机 5G 的 6 次：会话打开到
  第一个回调 150–350 ms），先看清它花在哪。
  **显示器睡着时边唤醒边起采集**（`Displays.wakeNow`）：锁屏的 Mac 几秒后就关屏，人在外面时每次打开都碰上。原来先唤醒、每 100 ms
  看一次醒没醒、再等 300 ms 才起采集（2026-12-17 5G 上一次打开 visit 到第一帧 551 ms）；ScreenCaptureKit 的第一帧本来就等屏亮了才来，
  而且就是屏幕原样（不是黑帧），所以不用等。实测（锁屏、关屏的 M1 Pro，各 3 次）：先等再起 451–493 ms，一起起 262 ms（屏约 25 ms
  就说醒了，第一帧等面板亮）。单张截图（`/frame`）还照旧先等。
  等着的采集归**这台设备最新的会话**：手机关掉画面后约 3 s 才结束上一个会话，这期间再开，旧会话结束时只丢它自己的、不碰新会话的
  （2026-12-17 5G 上连开四次，第四次的采集被前一个会话的结束停掉，第一帧 1743 ms；`CaptureLingerTests`）。
  **一启动先热一次 ScreenCaptureKit**（`warmUpCapture`：Link 服务一开就截一张 64×40 的图，有屏幕录制权限、有图形会话时）：进程里第一次
  `startCapture` 要 571 ms（之后 35–100 ms，空闲 10–60 s 再开也是），2026-12-16 nest 每次重启后的第一次打开第一帧 751 ms 就是它。
  热编码器时的码率若低（3.5 Mbps，外网的起步），VideoToolbox 的低延迟码控会把第一张真画面当超预算跳过（HEVC、H.264 都是，
  每次都跳；8 Mbps 以上热的不跳），局域网每次开流都白等一帧（约 17–25 ms，跟踪里第一条 `drop`）。视频循环里**要的关键帧被跳过就用同一
  张立刻再编一次**（跟踪里 `drop` 带 `retry: true`），第二次总能出来、大小也是按码率的（`FirstKeyRetryTests`）。
  但这一跳本身不白给：真机四次打开（2026-12-18，5G）每次都跳，跳掉的那次花 8–11 ms；起步码率更低（2 Mbps 以下）时连再编的
  那次也被跳，要再等一帧。所以**热的那张黑图一律按 12 Mbps 编**（`VideoEncoder.warmUpBitrate`，编完码率放回会话自己的）：
  之后第一张真画面第一次就出来，0.6–6 Mbps、两种编码都是，大小一个字节不差。再编一次那条路留着兜底。
  **码率低于 8 Mbps 时要的关键帧编得轻一点**（`VideoEncoder.lightKeyQP`：这一张 `MinAllowedFrameQP` 36，下一张放开）：屏幕的关键帧
  在 3.5 Mbps 起步时约 47 KB、码率再低也差不多（量化参数约 30），36 时约 29 KB（−40 %，HEVC、H.264 一样）。5G 上按几 Mbps 放出去，
  第一帧少等约 25 ms，要丢的数据报也少；软的只有头几张，后面正常量化的帧（refine）随即补清楚。局域网 12 Mbps 起步、几 ms 发完，照旧全质量。
  （在模拟器里试过另一条路——外网也像局域网那样突发关键帧：路宽时首帧 123 → 88 ms，但 4 Mbps 的窄路上关键帧撑爆队列，166 → 613 ms，没做。）
- **视频**：`video.open` 的 `query` 按 `/stream` 解析（同一套参数、同样的 400 / 503），跑同一个视频循环（`VideoStreamLoop`：
  有变化才编、refine、keepalive、指针合并），只是出口换成 Link 的 sink：`can_send_frame` 代替确认窗口，媒体层的
  `TargetBitrate.encoder_bps` 代替码率台阶；refine 照样临时加码率，但加到的码率不超过目标 × `fps` × `refineEvery`
  （每 100 ms 一次的 refine 加起来不超过目标码率；`StreamTuning.refineBitrate`），队列关着时照样不编。
- **恢复帧**：VideoToolbox 开 `EnableLTR`。输出带 token 的帧记下来；`FrameDelivered` 到来时，最新送达帧的参考链上（中间没有关键帧、
  恢复帧的基准不在它之前）最新的那个长期参考算确认，之后每次编码都带它（`AcknowledgedLTRTokens`）。`RecoveryNeeded` → 下一帧
  `ForceLTRRefresh`，作为 kind 4、`recovery base` = 那个确认帧发出（P 帧，马上发，不受关键帧间隔限制）；没有确认的长期参考，
  或 VideoToolbox 还是给了 IDR，就是关键帧（最多 500 ms 一个）。监听开着 `recovery_on_nack`（每次 NACK 也要一个恢复帧）。
  一帧没发出去（`send_frame` 出错）也走恢复，免得下一帧引用手机没有的帧。
- **声音**：`audio.open` 订阅现有的声音采集，每个 Opus 包 → `send_audio`。
- **输入**：媒体层的 `Input` 事件按顺序进 `POST /input` 的处理（控制权、`PointerMoveGate`、显示器坐标），被拒 → `input.rejected`。
- **控制权**：`control.take` / `control.release` = 现在的 `POST /control`（`RemoteControl`），每次变化给所有会话发 `control`。
- **主人模式**（`LinkOptions.authority`，嵌入方用）：谁能进、谁能控制由本机的一个程序决定（`LOCAL-API.md`「Link 的主人」）；
  不需要远程访问，钥匙和身份放在 `LinkOptions.keyDirectory`。
- **日志**：核心的 `link session opened/closed`、`link path`、每 10 s 的 `link[server]:` / `link[phone]:`（这一段的数）都进服务的
  日志；视频流每 10 s 的 stats 行多 `missed held … busy …, held … ms; size p50/90/max … KB`（没编的画面按原因、Link 队列挡着的
  时间、画面大小）和末尾的 `link target … Mbps keys … recoveries …`、手机 `report` 的摘要，手机网络评级变化时
  `link <设备> phone net: …`。逐帧的在「逐帧跟踪」。
- **浏览器**（「WebRTC」）：同一个监听开着 rtc 套接字（`LinkOptions.rtc`，默认开；`rtcPort` 默认 Link 端口 + 1；`stunServers`），
  端口映射同 Link 端口（日志前缀 `link rtc`），`/status.link.rtc = {port, direct?}`；offer 经 `POST /link/rtc`（unix socket）和信令服务的
  `rtc` 消息进来（`LinkRtcSignaling`），answer 用远程访问的身份签。会话和手机的走同一套（设备令牌绑定浏览器证书的 `dtls-sha256:…`）。
- **选项**（`ServiceHost.Options.link` / `ScreenService(link:)`，`LinkOptions`）：`port`、`relays`（默认空 = 只直连：库里不带任何中继；
  `--remote` 的默认选项取 `YOYO_LINK_RELAYS`，逗号分隔的列表或 `off`；Yoyo Control 这个产品的可执行文件把 relay1 放进这个环境变量）、`keyDirectory`、
  `authority`、`portMapping`（默认开，`YOYO_PORTMAP=off` 关）、`bindAddresses`、`traceDirectory`（「逐帧跟踪」，默认没有；
  `--remote` 的默认选项取 `YOYO_LINK_TRACE`）。`--no-link` 关掉（远程访问也就没了）。

## 服务端：Linux（`linux/link.mjs`）

`linux/README.md`「uu Link」。用 `@yoyocontrol/link`（JS 在 `linux/vendor/link`，原生插件在发布包里）；跟着远程访问（`--remote`）起停，
UDP `--link-port`（缺省 47820），钥匙 `<home>/link-key`，认证、绑定客户端钥匙、`/status.link`、中继的 `link`、RPC 走远程路由表、
控制消息、输入的拒绝代码都同 Mac。差别：

- 只有 h264（x264）。恢复帧不靠长期参考，靠 x264 的 reference invalidation：辅助程序留着前面最多 16 幅画面，`recoveryNeeded` 来了就忘掉手机确认过的那幅
  之后的所有画面，下一幅只引用那一幅，作为 `recovery` 帧发（`recovery_base` = 那一幅）；所以也开 `recovery_on_nack`。确认的那幅已经不在留着的里面、
  或者手机还什么都没确认，才回关键帧；`keyframeNeeded` / `keyframe` 照旧回关键帧（上一个还在路上时不发下一个）。一幅画面不超过它那一份码率的几倍
  （VBV 缓冲 = 8 幅的份）。细节在 `linux/README.md`「uu Link」。Windows 的辅助程序还是老规矩（恢复 = 关键帧，不开 `recovery_on_nack`）。
- 公网：端口映射用 `@yoyocontrol/portmap`（UDP，选项同 TCP 那一份），映射到的地址和 `--advertise` 的地址都经 `add_external_addr` 进
  `direct`（容器里本机网卡的地址手机连不上）。
- 还没有逐帧跟踪（`traceDirectory`）；视频每 10 s 一行 `link <设备>: video <id> stats: …`。
- `/status.link` 另有 `fingerprint`（签绑定的身份钥匙的指纹，Mac 版不发）。
- 中继：`--link-relay <url,…|off>`（`YOYO_LINK_RELAYS` 同），缺省没有（只直连：服务端不带任何中继）；直接 `new LinkServer`
  的（测试、嵌入）不给 `relays` 也没有。发行方可以在发布包里放 `defaults.env`（`server.mjs` 旁，`KEY=value`，真实环境优先）：
  开源的发布包没有这个文件。信令服务同理：`--signal <url>`（`YOYO_SIGNAL_URL`），缺省没有。
- 浏览器：`--link-rtc-port`（缺省 Link 端口 + 1，`off`）、`--link-stun`，`POST /link/rtc` 在令牌监听上；还没有经中继的 offer，也还没有
  经 Link 的配对（`Pair <配对码>` → `unauthorized`；浏览器用令牌模式的凭据）。
- **主人模式**（不开 `--remote`：`--link on --link-home <目录>`）：同 Mac 的主人模式（`LOCAL-API.md`「Link 的主人」），接口在令牌监听上；
  钥匙和身份在 `--link-home`，地址只有本机网卡的和 `--advertise` 的（不做端口映射），RPC 只有 `GET /status`（`linux/README.md`「主人模式」）。

### 提前拨号

App 回到前台时，用户多半马上要看屏幕：拨号的握手（QUIC 一个来回、`hello` / `welcome` 一个来回，蜂窝网络从空闲醒来）在 5G 上
要 400–800 ms，比画面本身（采集、编码、关键帧的发送）还长（2026-12-17 一部手机的 6 次打开：进页面到第一帧 485–1272 ms，其中
进页面到会话打开 240–800 ms）。所以客户端可以先拨好一个**待命**的会话，真要看时直接用：

- 客户端在 `hello.features` 里带 `standby`。服务端（Mac：`LinkPeer.standby`）对这样的会话先什么都不做：不提前开采集，也不告诉
  宿主有会话开了（`authority.session("opened")`：宿主可能把它当成有人在看屏幕，比如替他解锁）。日志 `… standby (dialed ahead)`、
  跟踪里一条 `standby`。
- 第一个 `visit`（或 `video.open` / `audio.open` / `control.take`）才算打开屏幕：这时提前开采集、告诉宿主，日志
  `… visit after N ms standby`、跟踪里 `visit {standbyMs}`。没用上就关掉的会话结束时也不告诉宿主。
- 收这种会话的服务端在 `welcome.features` 里列 `standby`（Mac 列；Linux 还没有）。客户端只对上次 `welcome` 说过 `standby` 的
  电脑提前拨（老的服务端会把待命会话当成有人来看）。
- iOS：`YoyoLinkClient.dialAhead(binding, fingerprint:, credential:, keepSeconds: 60)`；之后同一台电脑、同一个凭据的 `dial` 直接拿走它
  （它还在路上就等它）并发 `visit`，日志 `link[phone]: took the session dialed ahead N ms before`；没人拿就在 `keepSeconds` 后关掉，
  `cancelAhead()` 提前关（App 进后台）。哪些电脑收待命会话由每次 `dial` 记下（`takesStandby`，UserDefaults，最近 16 台）。
  什么时候提前拨由宿主定（它知道哪台电脑、拿什么凭据）。
- 会话备好之后，屏幕页自己也不再先等一个来回：上次的状态说这台电脑的屏幕能看（`YoyoCapabilities.showable`，按 `cacheScope`，
  跨启动记着），新开的页面马上要流，和它的第一个 `GET /screen` 同时走（经服务器的隧道，5G 上一个来回 + 服务器转发，打开里的
  170–210 ms）；状态回来说不能看（没开屏幕录制、显示器不在了），流就停、页面照常说原因。第一次看、或上次说不能看的电脑照旧等状态。
  手机报告里多一个 `visitToStatusMs`，服务端那行写成 `… after the page started (asked at A, status at S)`，打开的几段一眼看清。
  走 Link 时再多一个 `visitToLinkMs`（页面开始 → 这次拿到 Link 的会话），那行是 `(link at L, asked at A, status at S)`：
  L 到 A 之间是手机自己花的（页面、解码器、要流之前的准备），L 本身是拿会话花的（提前拨好的应当接近 0）。
- **当场拿走**：会话明明拨好了，L 却量出来 73–79 ms（2026-12-18 一部手机在 5G 上连开 4 次，页面到第一帧 230–249 ms）。
  连接器里没有一处在等网络：竞速是几步异步的（问候选、探、拿会话、换路），每一步都要回主线程排一次队，而页面刚出现的
  那几十毫秒主线程正忙着把它建出来。所以拨好的会话不走竞速：`YoyoLinkClient.takeReady(…)` 是同步的——提前拨的会话里有一条路
  现在就能用（`dial` 不用等就会给的那个）就给它并发 `visit`，否则给 nil、什么都不动（还在拨的照旧等 `dial`）；连接器每次
  要起竞速前先问 `ConnectSource.ready`（宿主拿手里的凭据调 `takeReady`），有就在同一个调用里换上这条路，页面那一下要开的流
  直接走它，不再有 `isDeciding` 的等待。没有现成的（还在拨、没拨、已经过期）照旧竞速。
- 页面一开，连接器（`YoyoConnector`）就去拿这个会话；系统对网络的第一个回答（`NWPathMonitor`）往往在它拿到之前来。在蜂窝网络上
  它说「没有局域网」，和开头假设的不一样——以前这会取消正在拿会话的那一轮、等网络稳定（0.3 s）再来，实际是等状态回来时要流才把它
  重新叫起来：5G / LTE 上要流总在状态之后，进页面 130–200 ms（2026-12-18）。现在第一个回答只要还在线，正在为 Link 跑的那一轮照旧
  跑完（Link 哪种网络都走；局域网的路这时到了也不会被用上）。

### 另一条路

手机离开一个 Wi-Fi 时，系统还会把它当默认路由留好几秒，尽管上面已经什么都过不去了；而一个会话的路径只在路径新开或关掉时
重新选（iroh 的选路不看 RTT 变没变坏），所以拨在这种 Wi-Fi 上的会话只能等系统自己放弃它。2026-12-18 一部手机出门时连开四次：
第一次 5.9 s（拿到了提前拨的会话，它还在 RTT 1.7–2 s、丢 5 % 的 Wi-Fi 上，约 3 s 后系统才换到蜂窝），第二次一帧没出，第三次
3.6 s，第四次 1.6 s。所以 Wi-Fi 是默认路由、蜂窝网络也在时，客户端到同一台电脑备**两条路**上的会话，谁还答应用谁：

- **主路**（`main`）：系统的默认路由，以前所有会话都在这上面。**蜂窝那条**（`cellular`）：另一个客户端端点，只绑蜂窝网卡的地址
  （`EndpointConfig.bindIps`；绑在某块网卡地址上的套接字，包从那块网卡出去，不管默认路由是谁），同一把钥匙，不用中继（中继的
  连接会是同一把钥匙的第二个客户端）——所以它只到得了电脑的公网地址（`direct` 里不是私有 / 共享段 100.64/10 / 链路本地 / ULA
  的那些；没有就没有这条路）。手机自己在蜂窝上的地址是私有的也照绑（运营商多半给的就是这种，出去时替它转换）。蜂窝在省流量模式（Low Data Mode）、或用户关了这个 App 的蜂窝数据时也没有。
- 蜂窝那条上的会话一律是**待命**的（`standby`）：电脑不为它起采集、不当成有人在看，用上时才 `visit`。提前拨号（`dialAhead`）时
  两条一起拨；没提前拨的 `dial` 也两条一起拨（主路按正常会话拨）。
- **探活**：有两条路时，等着的会话每 1 s、在用的每 0.2 s 发一个 `ping`，电脑回 `pong`（走控制流；不答 `ping` 的老服务端：什么都
  不知道，照旧只用主路）。一条路**坏了** = 一个 `ping` 250 ms 没回，或上一个来回超过 400 ms。
- **打开时选路**（`LinkRoadPolicy.choose`）：主路没坏就用主路，一步不等（系统和流量套餐都偏向它）；主路坏了而蜂窝那条答应着，用
  蜂窝那条；主路还在拨而蜂窝那条已经好了，再等主路到「蜂窝那条好了 150 ms」为止；两条都坏用主路。没用上的那条接着在旁边待命
  （至少 10 s：走出门的头几秒正是 Wi-Fi 断的时候）。
- **用着的时候**：主路上一个 `ping` 250 ms 没回就先把蜂窝那条拨上（要是已经不在了），500 ms 没回而蜂窝那条答应着，就**离开主路**：
  关掉这个会话，拿着它的人重拨（`YoyoConnector` 立刻重拨），拿到的就是旁边等着的那条。（`YoyoLinkConnection.close()` 之后它马上算
  结束：`isClosed`、`ended()`、它的流都立刻知道——不通的路上 `bye` 自己要几百毫秒才放弃，以前要等它。）在蜂窝那条上、Wi-Fi 还是默认路由时，
  主路每 5 s 重拨一个待命的，连着 5 个 `pong` 都在 250 ms 内就**回主路**（同样是关掉、重拨）；系统自己换到蜂窝之后没有可回的，
  就留在这条上。
- 手机的网络变了（`NWPathMonitor`，默认路由的和只看蜂窝的两个）：等着的会话里死掉的那条重拨，蜂窝刚出现就补拨蜂窝那条。
- 日志：手机 `link[phone]: dialed ahead on the cellular road in … ms`、`on the cellular road: <为什么>`、
  `leaving the main road: the main road stalled (a ping waits … ms; cellular rtt … ms)`、`leaving the cellular road: the main road
  answers again (…)`；电脑（`road` 消息）`link <设备>: road cellular (<为什么>)`，跟踪里一条 `road`。

iOS：都在 `YoyoLinkClient` 里（`LinkRoads.swift`：`LinkRoad`、`LinkHealth`、`LinkRoadPolicy`、蜂窝端点 `LinkCellularRoad`），宿主不用
做什么；`YoyoLinkConnection.road` / `health`、`YoyoLinkClient.roadInUse` 可以看。

同一台 Mac 上的实测（2026-12-18，模拟器里的 kit ↔ `LinkServeTests`；主路经 `uu-link-netem --profile lan --fade-file`，蜂窝那条经
`--profile 5g`，`LinkSmokeTests.twoRoads`）：

| | 结果 |
| --- | --- |
| 两条都好时打开 | 主路，0.6 ms 拿到 |
| 用着时主路全断 | 650–730 ms 后离开（探到 520–550 ms 没回），重拨 1–2 ms 拿到蜂窝那条 |
| 主路恢复 | 4.2–4.3 s 后回主路 |
| 主路在待命时断了，这时打开 | 蜂窝那条，1–3 ms 拿到（以前：等系统换网，3–6 s） |
| 没提前拨、主路不通时打开 | 170–190 ms 后在蜂窝那条上（150 ms 是给主路的宽限） |

真机上还要量的：绑蜂窝地址的套接字在 Wi-Fi 连着时确实从蜂窝出去（电脑日志里待命会话的来源地址）、运营商只给 IPv6 时
（电脑只有 IPv4 公网地址）这条路拨不通。

## 客户端：iOS（YoyoKit）

**出口**（`YoyoExit`，一个 product；「出口」里的「隧道」）：App 的 Packet Tunnel 扩展继承 `YoyoExitTunnelProvider`，只回答
「拨谁、以谁的身份」（`exitDial() -> Dial(target:hello:)`，每次拨之前问一遍），别的都在基类里——

- 拨出口会话（紧凑档）、开隧道、`packetFlow` 的包两个方向地搬；`welcome` 里没有 `exit`、被拒（`denied`）、`exitDial` 说没人
  （`Failure.nobody`）时隧道结束并带着原因，别的失败重试。
- 网卡：198.18.0.2/30 和一个 ULA 地址，IPv4 / IPv6 的默认路由都进隧道，MTU 1500，解析器是隧道自己的地址 198.18.0.1（出口
  用它那边的解析器回答，`matchDomains = [""]`：隧道开着时设备不问别的解析器）。扩展自己的套接字（Link 会话）系统不绕回隧道。
  那台电脑的**公网**地址（拨号的 `direct` 里的、会话实际连着的那个）不进隧道（`excludedRoutes`，重拨后变了就重设）：App
  自己和这台电脑的 Link 会话直接走，不从出口绕一圈回到它自己。它在私有网段的地址照常进隧道——人在外面时，那是经出口才到
  得了的家里的网络。
- 会话丢了：网卡不撤（`reasserting`），0.5 s 起翻倍到 15 s 地重拨，拨上了换一条新的隧道——设备原来的连接都断了（各 App 自己
  重连），期间设备发的包丢掉。
- `handleAppMessage` 的任何消息都回 `YoyoExitStatus` 的 JSON（`up`、`path`、`since`、`redials`、字节数、开着的连接数）。

App 这一侧是 `YoyoExitControl(providerBundleIdentifier:)`（主线程）：`refresh()` 读现有的 VPN 配置，`start(name:server:
configuration:)` 存配置并打开（第一次系统会问用户允不允许加 VPN 配置；`configuration` 原样到扩展的 `providerConfiguration`），
`stop()`，`state`（`off` / `connecting` / `on` / `reconnecting` / `stopping`，跟着系统的 VPN 状态，系统设置里关掉它也会变）、
`isInstalled`、`onChange`，`status()` 问扩展要 `YoyoExitStatus`，`lastFailure()` 是隧道上次自己结束的原因（扩展的
`Failure`：没人、被拒、不是出口、连不上；iOS 16 起系统才留着，手动关的没有）。宿主要做的：一个 `com.apple.networkextension.packet-tunnel`
扩展、App 和扩展都有 `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`、两边读得到同一把 Link
钥匙和凭证（同一个钥匙串组）。模拟器里跑不了 Packet Tunnel，只能真机。

`YoyoLinkClient`（根 `Package.swift` 有 YoyoLink 时才有的 product）是手机这一端，kit 其余部分不依赖 Rust：

- `YoyoLinkClient.shared`：每个进程一个客户端端点（随机端口、不映射；中继 `YoyoLinkClient.relays`，默认没有（kit 不带任何中继），宿主在第一次
  `endpoint()` 前设自己的，`YOYO_LINK_RELAYS` 给测试用——端点不用中继就拨不了绑定里的中继，也打不了洞）；钥匙每次安装一把，存钥匙串
  （本机、不同步，`<namespace>LinkClientKey`；钥匙串用不了时只给这个进程一把）；每次 `NWPathMonitor` 更新都调
  `network_changed(iface)`。`dial(binding, fingerprint:, hints:, credential:)` 先用核心的 `verify_binding` 核对钉住的指纹
  （对不上：`Failure.binding`，记一行，不拨），`direct` = 绑定的地址 + `hints`（配对链接里的地址，用绑定的端口）。
  `isEnabled`（`<namespace>Link`，默认开）是 kit 的开关。核心的日志行进系统日志（`ca.sarria.yoyocontrol` / `link`）和
  `logHandler`：本机的 `link:` 统计行写成 `link[phone]:`（同服务端记手机那行），另有 `connected in … ms`、`denied`、
  `dial failed`、`binding refused`。
  Wi-Fi 是默认路由、蜂窝也在时，到同一台电脑备两条路上的会话（「另一条路」）：`dial` / `dialAhead` 自己管，宿主不用知道。
- `YoyoLinkConnection`：一个会话。自己读控制消息和媒体事件，按流 id 分给各路；实现 YoyoCore 的 `YoyoScreenLink`
  （画面、声音、指针、输入、`report`）；`control(take:)`；`data(for: URLRequest)` / `lines(for:)` 把一个 HTTP 请求
  原样走 RPC（方法、路径 + 查询、小写的头、正文），`/events` 是流式的。
  `speedTest(durationMs:)` → `(YoyoLinkSpeedTest, json)`：「测速」（报告按 Link 的 JSON 解码；给一条不显示画面的连接用）。
- YoyoCore `YoyoScreenLink` + `YoyoBackend.screenLink(for:)`（缺省 nil）：路是一个 Link 会话时，屏幕页的流走
  `video.open`（`/stream` 的查询，没有 `ack`），画面直接进解码器和平滑播放（不走 multipart 解析、没有确认），每帧解码结果
  回 `frame_decoded`，解码失败要关键帧，每 2 s 发 `report`；链路的 RTT 代替确认的 RTT 给触摸预算；声音 `audio.open`
  进同一个声音输出；指针位置 + `cursor.shape`；输入不等回答直接 `send_input`（`move` = 1，其余 = 0），`input.rejected`
  走页面现在的错误处理；没确认的（2 s 放弃、或会话先断了）报成带那条输入 JSON 的 `URLError`（`YoyoUnconfirmedInput`）；
  电脑还答不答：`askForAnswer()` 发一个 `ping`，`unansweredMs` 看会话收到的字节数（`stats().bytesReceived`）之后涨没涨——对每个服务端都发，
  不看 `welcome.features`：不认识 `ping` 的（Linux / Windows 服务端现在就是）忽略它，但它那端的 QUIC 照样确认这个包，这就够了
  （`PROTOCOL.md`「链路停住」）；统计行的路写 `link lan / direct / punched / relay`，第三行是链路自己的 `link:` 数字。
- YoyoConnect：候选种类 `.link`（排在 `lan` 前面）。`ConnectPolicy.offsets[.link] = −250 ms`：它先起跑，别的晚 250 ms，
  250 ms 内连上就不起别的；别的先连上就先用，`linkGrace`（1.5 s）内 Link 连上还是换过去（流跟着搬）；Link 在跑时要开的流
  最多等 `decisionWait`。`YoyoConnector.linkPossible`（宿主设）让它在任何别的路上都去试 Link，之后每 `retryInterval` 30 s 再试
  （一次什么都没连上时更快：`missRetry` 1 s 起翻倍，封顶 `retryInterval`，见 `ios/README.md`「YoyoConnect」）；
  `ConnectSource.ended` 说一个链接自己断了：有回落就回落，然后马上再竞速；没有回落时这条路标成「已断」，什么候选都能顶上
  （包括同一个 Link 的新会话）。换网络（Wi-Fi ↔ 5G）不离开 Link，只有断网才离开。
- Yoyo Control 自己的后端（YoyoDirect）只有这一个候选：配对（`YoyoClient.pair`：`Pair <码>`）、连接（`YoyoClient.connect`）都在 Link 上；
  `/status`、剪贴板、焦点、`/events` 走 RPC，控制走 `control.take` / `control.release`，会话断了 YoyoConnector 拨一个新的。记录里没有绑定时
  问一次信令服务的 `/v1/candidates`；记录里的绑定拨不通时也问一次（换了中继、地址）。没有 Pro：会话要在 1.5 s 内落在局域网路径上，
  否则算 `needsPro`（`RemoteAccess`）。

端到端（模拟器里的 kit ↔ Mac 的 `LinkServer`，同一台 Mac）：Mac 的测试 `LinkServeTests` 起真的监听、设备库、控制、视频循环、
LTR 编码器和 Link 出口（假画面：没打包的测试程序没有屏幕录制权限；输入只记下，不发到这台 Mac），把绑定和配对好的令牌写进一个文件；
kit 的 `LinkSmokeTests` 读它，用 Yoyo Control 自己的后端和连接器连过去。经 netem 时客户端只绑 `::1`（`YOYO_LINK_BIND`）：

```sh
cd mac && YOYO_LINK_SERVE=$TMPDIR/serve.json YOYO_LINK_TEST_SERVER=127.0.0.1:47942 YOYO_LINK_SERVE_SECONDS=150 \
  [YOYO_LINK_SERVE_DIRECT='[::1]:47952'] swift test --filter LinkServeTests &
[link/target/release/uu-link-netem --listen '[::1]:47952' --to 127.0.0.1:47942 --profile 5g &]
TEST_RUNNER_YOYO_LINK_SMOKE=$TMPDIR/serve.json TEST_RUNNER_YOYO_LINK_SMOKE_SECONDS=20 [TEST_RUNNER_YOYO_LINK_BIND=::1] \
  YOYO_KIT_TESTS=1 xcodebuild test -scheme YoyoKit-Package -destination "id=<模拟器>" -collect-test-diagnostics never \
  -only-testing:YoyoKitTests/LinkSmokeTests
```

链路停住（`docs/PROTOCOL.md`「链路停住」，`LinkSmokeTests.aLinkThatStopsStallsThePage`）：netem 加 `--fade-file $TMPDIR/fade`，kit 那边加
`TEST_RUNNER_YOYO_LINK_STALL=$TMPDIR/fade`。

两条路（「另一条路」，`LinkSmokeTests.twoRoads`）：主路经一个掐得断的 netem，`127.0.0.1` 充当蜂窝网卡的地址，经另一个 netem——

```sh
cd mac && YOYO_LINK_SERVE=$TMPDIR/serve.json YOYO_LINK_TEST_SERVER=127.0.0.1:47942 YOYO_LINK_SERVE_SECONDS=400 \
  YOYO_LINK_SERVE_DIRECT='[::1]:47952,127.0.0.1:47953' swift test --filter LinkServeTests &
link/target/release/uu-link-netem --listen '[::1]:47952' --to 127.0.0.1:47942 --profile lan --fade-file $TMPDIR/fade &
link/target/release/uu-link-netem --listen 127.0.0.1:47953 --to 127.0.0.1:47942 --profile 5g &
TEST_RUNNER_YOYO_LINK_SMOKE=$TMPDIR/serve.json TEST_RUNNER_YOYO_LINK_BIND=::1 TEST_RUNNER_YOYO_LINK_OTHER_BIND=127.0.0.1 \
  TEST_RUNNER_YOYO_LINK_FADE=$TMPDIR/fade YOYO_KIT_TESTS=1 xcodebuild test -scheme YoyoKit-Package -destination "id=<模拟器>" \
  -collect-test-diagnostics never -only-testing:YoyoKitTests/LinkSmokeTests
```

2026-11-01，20 s，960 px 的假桌面 30 fps（编码约 24 fps），每 100 ms 一个移动、每 300 ms 一个按键：

| | 直连回环 | 经 netem `5g` |
| --- | --- | --- |
| 连上（`welcome`） | 5 ms | 205 ms |
| 第一个画面（页面出现起） | 179 ms | 486 ms |
| 帧（关键帧 / 恢复帧） | 496（1 / 0） | 507（1 / 4） |
| 解码成功 / 失败 | 496 / 0 | 507 / 0 |
| 输入确认 p50 / p90 | 0.8 / 3.4 ms | 93 / 104 ms（RTT 87/91/93） |
| 冻结、丢帧、跳过 | 0 | 0（NACK 补回 8 / 8） |
| 服务端收到的输入 | 64 键 + 192 移动，没控制权时的点击被拒（409） | 64 键 + 191 移动 |

## 客户端：浏览器（`@yoyocontrol/link-web`）

浏览器开不了 UDP，也不能给 `fetch` 钉自签证书，所以浏览器走 WebRTC（「WebRTC」那一节的映射），会话协议和媒体层同上：

- `dialRtc({ signal, pinnedFingerprint, credential, device, app, iceServers?, candidates?, certificates?, timeoutMs?, media?, wasm? })`：
  一个 `RTCPeerConnection`，先建好协商的 `control`（id 0）和 `dgram`（id 1，`ordered: false`、`maxRetransmits: 0`），
  等 ICE 收集（最多 1 s）后把 `{v: 1, offer, device}` 交给宿主的 `signal`（中继、本机 `POST /link/rtc`、宿主自己的后端都行），
  拿回的回答先用 WebCrypto 核对（`SHA-256(binding.key)` = 钉住的指纹、`sig` 验签、回答 SDP 的 `a=fingerprint` = `fingerprint`，
  对不上 = `LinkError("verification")`，硬失败），再 `setRemoteDescription`，然后 `hello` → `welcome`。`denied`（以及 `welcome`
  之前带 1 / 2 / 3 的 `bye`）是 `LinkError("denied")` 带 `code`。整个拨号默认 15 s。
- `candidates`（`"all"` 默认 / `"public"`）：offer 里放哪些候选。经电脑的公网地址来的 offer，网关不收带私网候选的（会把服务端的 ICE 检查
  引进它自己的局域网），而页面拿到麦克风权限后 Chrome 给的是原始的本机地址、不是 mDNS 名字。`"public"` 只留 UDP 的 host / srflx / relay
  候选、公网地址、端口 ≥ 1024：不要 RFC 1918、ULA（fc00::/7）、站点本地（fec0::/10）、本地用的 NAT64（64:ff9b:1::/48）、CGNAT（100.64/10）、
  回环、链路本地、组播、广播、未指定地址（IPv4 映射 / 兼容的 IPv6 就是那个 IPv4；知名 NAT64 `64:ff9b::/96` / 6to4 `2002::/16` 的 IPv6 按它带着的 IPv4
  算——是公网或私网就是那个，回环之类的算「不可达」：包在里面的回环是转换器或中继的；同网关的 `addressKind`），不要 mDNS 名字和 TCP；`raddr` / `rport` 换成 `0.0.0.0` / `0`。
  两种都最多 32 个（`MAX_OFFER_CANDIDATES`，优先级高的，网关也是这个数）。签名和核对用的是**发出去的** offer（`offerSdp`），本地描述不变：
  浏览器照样从所有本机地址发检查，服务端从收到的检查学到对端反射的地址，所以一个候选都没有的 offer 也连得上（e2e：`--candidates public`）。
- `LinkSession`：`sendControl` / `onControl` / `controlMessages()`；RPC 每次开一条带内的 `rpc` 通道（头帧、正文按 16 KiB 分条、
  空消息 = FIN，没有 FIN 就关 = 重置；正文看通道的缓冲发，超过 1 MiB 没发出去就等 `bufferedamountlow`——浏览器的发送队列满了会直接拒；
  30 s 的超时从请求的 FIN 起算，上传本身多长不算，只要它在动），`request()` 和 `fetch(path, init)`（给按 HTTP 写的代码，比如一个 `ScreenTransport`）；
  双工请求 `requestDuplex(req)` → `DuplexResponse`（`status`、`headers`、`duplex`、`readAll`），`Duplex` 的样子同 Node 的（「RPC 流」的「双工请求」）；
  `probe(durationMs, {signal})` → `ProbeReport`（「测速」；`signal` 停止；wasm 没有它时 `LinkError("unsupported")`）；
  `sendDatagram` / `onDatagram`（通道 6–15，超过 1200 字节或 `dgram` 缓冲超过 256 KiB 就丢并计数）；`close(code, reason)` 发
  `bye {code, reason}`；`closed()`。每 2 s 发 `link.stats`（路径和 RTT 取 `getStats()` 里选中的候选对：`currentRoundTripTime`，
  地址私有 = `lan`、服务端的 host 公网地址 = `direct`、srflx / prflx = `punched`；网卡取 `navigator.connection`，Safari 没有就是
  `other`）；20 s 没收到服务端的任何东西、或连接 `failed` 就结束。
- 媒体层：`link/wasm`（`uu-link-media` 的 `ClientMedia` 原样编成 wasm32），`dgram` 上通道 1–5 的数据报交给它，它要发的回到
  `dgram`，事件交给监听者，定时器按它的 `poll_timeout`；每 100 ms 喂一次路径 RTT。`.wasm` 一页加载一次，默认从模块旁边
  （`new URL("./wasm/uu_link_wasm_bg.wasm", import.meta.url)`），宿主可以换（`wasm`）。帧的 AU 从 wasm 内存拷出一次。
  `link/wasm/tests/fec_fixture.rs` 提交了一个原生发送端的关键帧（含 RS 校验片、要丢的两片），`packages/link-web` 的测试把
  同样的字节喂给 wasm：同样的 AU、同样补回 2 片。
- `linkScreen(session)`：`@yoyocontrol/screen-web` 的 `ScreenLink`（iOS `YoyoLinkConnection` 的对应物）：画面、声音、指针、
  输入、`control.take` / `control.release`、`report`（附这一端每帧的结局 `rx` 和 `clock.mediaUs`），`input.rejected` 变成
  状态码形状的错误（`LinkRequestError`，同 `POST /input` 的 409 / 401…）。
- DTLS 证书就是服务端看到的客户端钥匙（`dtls-sha256:<hex>`，设备令牌绑定它）：默认存在 IndexedDB（库 `yoyocontrol-link`、
  对象库 `certificates`、键 `rtc`；`RTCPeerConnection.generateCertificate({name:"ECDSA",namedCurve:"P-256"})`，有效一年，
  离过期不到一天就换一把 = 要重新配对），第一次拨号时生成。宿主可以给自己的 `certificateStore`（`load` / `save`），或直接给
  `certificates`；`certificateStore: null` = 每次连接一把（只适合不绑定客户端钥匙的凭据）。存不了（没有 IndexedDB 又没给）就是
  每次一把；IndexedDB 出错 = `LinkError("unsupported")`。`clientKeyOf(cert)` 算出服务端看到的那个字符串。

端到端（真的 Chrome ↔ `uu-link-probe serve-rtc`）：`npm -w packages/link-web run e2e -- [--seconds 10] [--netem 5g]`
（`packages/link-web/test/e2e/run.mjs`：打包页面、起探针和本机的信令、无头 Chrome 经 CDP 跑 `test/e2e/page.ts`，打印 JSON；
`--netem` 时探针只绑回环、`--advertise <代理> --advertise-only`：回答里只有代理的地址，信令原样转发）。最后再拨一次：
探针把它看到的客户端钥匙放进 `welcome.principal.client`，两次和 IndexedDB 里那张证书的 `clientKeyOf` 要一样。`--page screen` 不要探针：
`screen-web` 的 `VideoStream` / `ScreenAudio` 走页面里的一个 `ScreenLink`，画面和声音由浏览器自己的 WebCodecs 编码器出
（真的 H.264 经 VideoDecoder、每帧的结局、平滑播放、声音缓冲和音画同步；`--codec hevc`：浏览器自己出 HEVC，页面自己要 `hevc,h264`，
走 `hevc.ts` 的 `hvcC`——Chrome 156 上 58 fps、0 失败）。

2026-11-03（rebase 到 rtc 服务端合并之后），M 系列 Mac，Chrome 156 无头，`uu-link-probe serve-rtc`；本机（`lan`）10 s 和经 netem `5g` 20 s：

| | 本机 | netem `5g` |
| --- | --- | --- |
| 到 `welcome` | 152 ms（ICE 收集 131、回答 14、ICE + DTLS + SCTP 5、`hello` → `welcome` 1；第一次另加载 `.wasm` 约 90–120 ms） | 695 ms（收集 137、回答 19、连通 449、hello 91） |
| RPC echo p50 / p90 | 1.0 / 4.6 ms | 104 / 108 ms |
| 8 MiB RPC 下载 | 441 Mbps | 14.1 Mbps |
| 控制消息往返 p50 / p90 | 0.1 / 0.2 ms | 97 / 105 ms |
| 50 Hz 数据报 ping p50 / p90 / p99 | 0.8 / 4.3 / 7.0 ms，0 丢 | 105 / 108 / 122 ms，5.9 % 丢 |
| 合成视频（探针 60 fps） | 617 帧，60 fps，22 Mbps，0 丢 / 跳 / 冻结 | 58 fps，14.7 Mbps，FEC 补回 1314 片、NACK 补回 255，丢 1 帧、跳 15、冻结 1 次 266 ms |
| 输入 | 100 / 100 确认，p50 / p90 3.1 / 5.4 ms | 200 / 200，106 / 108 ms |
| 第二次拨号的客户端钥匙 | 一样（IndexedDB 里的证书） | 一样 |

## API

三种语言是同一个形状。

### Rust（`uu-link`）

- `Endpoint::bind(EndpointConfig)`（`EndpointConfig::server(key, port)` / `::client(key)`；`relays`、`portmapper`、`guard`、
  `initial_target_bps`、`bind_ips`（只绑这些地址；Swift 的 `bindIps`、默认空）、`rtc: Option<RtcConfig { port, stun_servers,
  external_only }>`（「WebRTC」））；`id()`、`port()`、`bound_sockets()`、`addr_info()`、`watch_addr_info()`、`binding(identity_key)`、
  `network_changed(Option<Iface>)`、`add_external_addr(SocketAddr)` / `remove_external_addr`（App 自己做的端口映射）、
  `dial(&DialTarget, &Hello, &DialOptions)`、`listen(ServerOptions) -> Listener`、`close()`；rtc：`rtc_port()`、`rtc_bound_sockets()`、
  `add_rtc_external_addr` / `remove_rtc_external_addr`、`rtc_peer_count()`、`dial_rtc(signal, fingerprint, &Hello, &DialOptions)`。
- `DialTarget { id, relays, direct }`，`DialTarget::from_binding(binding, fp, relays, direct)` 先验签。
- 服务端：`ServerOptions::new(ServerInfo, Arc<dyn Authenticator>)` + `features`、`rpc: Option<Arc<dyn RpcHandler>>`、
  `rpc_blocked_paths`、`max_request_body`、`hello_timeout`、`media`（每个会话的 `ServerMedia` 配置，例如
  `video.recovery_on_nack`：每次 NACK 同时要一个恢复帧，给恢复帧便宜的编码器（VideoToolbox 长期参考帧）；默认关，Swift
  `ServerSettings.recoveryOnNack`、Node `recoveryOnNack`）；`Authenticator::authenticate(AuthRequest { hello, client_key, source })
  -> AuthDecision::{Accept { principal, features }, Deny { code, message }}`；`Listener::accept() -> Option<Session>`；
  `ServerOptions::rtc_identity: Option<Arc<dyn rtc::IdentitySigner>>`（`rtc::IdentityKey`）+ `Listener::accept_rtc_offer(json, source)`。
  `ServerOptions::exit: Option<ExitConfig>`（「出口」；`DialOptions::exit` 是客户端那一半，`DialOptions::compact` 是它的紧凑档）。
- `Session`：`id`、`side`、`transport()`（`Transport::Quic` / `Rtc`）、`remote_id`、`hello`、`welcome`、`principal`；`send_control(&Value)` / `recv_control()`；
  `request(&RpcRequest, body) -> RpcResponse { status, headers, body: RpcBody }`（`chunk()`、`read_all(limit)`、`cancel()`）；
  `request_duplex(&RpcRequest) -> DuplexResponse { status, headers, duplex: Option<Duplex>, body }`（`Duplex { sender, receiver }`：
  `DuplexSender::send(&DuplexMessage)` / `finish()` / `stopped()`，`DuplexReceiver::recv()` / `cancel()`）；
  `send_datagram(channel, payload)`、`send_datagram_raw(bytes)`、`recv_datagram(channel)`、`try_recv_datagram`、`max_datagram_size`、
  `datagram_send_buffer_space`；`target_bitrate()`；`path()` / `watch_path()`；`stats()`、`peer_stats()`、`set_media_stats`；
  `close(CloseCode, reason)`、`closed()`、`close_info()`；`connection()`（QUIC 的连接，rtc 上 `None`）；`probe(Duration) -> ProbeReport`
  （客户端：「测速」；丢掉 future = 停止）。会话的最后一个句柄丢掉时自动关闭（代码 0）。
  出口：`exit_available()`、`open_flow(&FlowDest::{Addr, Name}) -> Flow { writer, reader }`（`FlowWriter::write_all` / `finish` /
  `reset` / `stopped`，`FlowReader::status() -> FlowStatus` / `read_chunk(max)` / `read(&mut buf)` / `cancel`）、`send_udp_flow(&UdpDatagram { flow,
  peer: UdpPeer::{Addr, Resolver}, payload })`、`recv_udp_flow()`、`exit_stats()`。
  媒体：见「媒体」（`media::{FrameMeta, Codec, FrameKind, InputKind, ServerEvent, ClientEvent, …}`）。
- 隧道（另一个 crate `uu-link-tunnel`，「出口」里的「隧道」）：`Tunnel::start(session, TunnelConfig { mtu, dns, max_tcp_flows,
  tcp_receive_buffer, tcp_send_buffer, max_stalled, max_udp_flows, udp_idle })`（`TunnelConfig::compact()` 是紧凑档；会话要有
  出口；要在 tokio 运行时里）、`send(Bytes) -> bool`（设备发出的一个 IP 包；隧道停了返回 `false`）、`recv(max) ->
  Option<Vec<Bytes>>`（给设备的包，等到有为止）、`stats() -> TunnelStats`、`is_stopped()`、`stop()`。
- `RpcHandler::handle(session, request, body, RpcResponder)`；`RpcResponder`：`head`、`write`、`finish`、`respond`、`stopped()`、
  双工请求的 `is_duplex()` / `accept_duplex(headers) -> Duplex`。
- `binding::{sign_binding, verify_binding, fingerprint, identity_fingerprint, generate_link_key, link_public_key,
  load_or_create_link_key}`；`cc::{MediaCc, MediaCcFactory, TargetBitrate}`；`guard::{Guard, GuardConfig}`；
  `stats::{StatsSnapshot, MediaStats}`；`log::set_log_sink`；`runtime::runtime()`（绑定层共用的 tokio 运行时，2 个线程）；
  `rtc::{RtcOffer, RtcAnswer, sign_answer, verify_answer, sdp_fingerprint, IdentityKey, IdentitySigner}`（信令的类型和核对）；
  `transport::Transport`。

### Swift（`YoyoLink`）

`import YoyoLink`。生成的部分（`Generated/YoyoLink.swift`，别手改）：`bindEndpoint(config:)`、`LinkEndpoint`（`id()`、`port()`、
`addrInfo()`、`watchAddr(observer:)`、`binding(identityKey:)`、`networkChanged(iface:)`、`addExternalAddr(addr:)` /
`removeExternalAddr(addr:)`、`dial(target:hello:connectTimeoutMs:)`、
`listen(settings:authenticator:rpc:)`、`close()`；rtc：`EndpointConfig.rtcPort` / `rtcStunServers` / `rtcExternalOnly`、`rtcPort()`、
`addRtcExternalAddr(addr:)` / `removeRtcExternalAddr(addr:)`、`dialRtc(signaler:fingerprint:hello:connectTimeoutMs:)`（回调协议
`RtcSignaler` + `SignalReply`）、`ServerSettings.identityKey`）、`LinkListener.accept()` / `acceptRtcOffer(offerJson:sourceIp:)`、
`LinkSession`（`transport()` → `Transport`、`sendControl(json:)`、`recvControl()`、
`request(request:body:)`、`sendDatagram(channel:payload:)`、`recvDatagram(channel:)`、`targetBitrate()` / `setTargetBitrate(bps:)`、
`path()`、`stats()`、`peerStats()`、`setMediaStats(stats:)`、`probe(durationMs:)` → `ProbeReport`（「测速」，带 `json`；取消 Task = 停止）、
`close(code:reason:)`、`closed()`）、`RpcResponse`（`status()`、
`headers()`、`chunk()`、`readAll(limit:)`、`cancel()`）、`RpcResponder`（`head`、`write`、`finish`、`respond`、`stopped`）、
`LinkSession.requestDuplex(request:)` → `DuplexResponse`（`status()`、`headers()`、`duplex()` → `LinkDuplex`：`send(message:)`、
`recv()`、`finish()`、`cancel()`；`DuplexMessage` 的 `.text` / `.binary` / `.close(code:reason:)`；Swift 这边只有客户端）、
`AuthReply`（`accept(principalJson:features:)`、`deny(code:message:)`），媒体（`openVideo(stream:)`、`canSendFrame(stream:)`、
`sendFrame(stream:meta:au:)`、`sendAudio`、`sendCursor`、`requestKeyframe`、`nextServerEvent()` → `ServerMediaEvent`、
`sendInput(kind:json:)`、`frameDecoded(stream:frame:ok:)`、`nextClientEvent()` → `ClientMediaEvent`；`FrameMeta`、`VideoFrame`、
`AudioPacket`、`InputEvent`），回调协议 `Authenticator`、`RpcHandler`、`AddrObserver`、
`LogSink`，函数 `generateLinkKey()`、`linkPublicKey(secretKey:)`、`loadOrCreateLinkKey(path:)`、`identityFingerprint(identityKey:)`、
`signBinding(identityKey:linkPublicKey:)`、`verifyBinding(binding:fingerprint:)`、`setLogSink(sink:)`、`defaultGuardSettings()`，
错误 `LinkError`（`.Denied(code:message:)` 等）。出口（「出口」）：服务端 `ServerSettings.exit: ExitSettings?`（`lan`、`local`、
`dns`；缺省 nil = 不是出口）；客户端 `endpoint.dialExit(target:hello:connectTimeoutMs:compact:)` → `LinkSession`，
`session.exitAvailable()`，`session.startTunnel(settings: PacketTunnelSettings(mtu:dns:compact:))` → `LinkPacketTunnel`
（`send(packets: [Data]) -> Bool`、`recv(max:) -> [Data]?`、`stats()` → `PacketTunnelStats`、`stop()`）。Kotlin 同名。

`LinkSupport.swift` 加的：`LinkChannel`、`LinkCloseCode`、`LinkControlMessage`（`type`、`json`、`decode(_:)`）、
`session.send(control:)`（Encodable）/ `send(controlObject:)`、`session.controlMessages`、
`session.send(_:onChannel:)` / `datagrams(onChannel:)`（App 的通道 6–15）、`session.serverEvents` / `clientEvents`、
`session.principal`、`listener.sessions`、`endpoint.addressUpdates`、
`endpoint.listen(_:authenticate:rpc:)`（闭包版，`LinkAuthDecision`）、`response.body`（AsyncThrowingStream）、`LinkLog.setHandler`。

回调在 Rust 的线程上同步调用；要花时间的回答走回答对象（`AuthReply`、`RpcResponder`），闭包版替你开 `Task`。异步调用都在
Rust 的运行时上跑，里面的 panic 变成 `LinkError.Internal`（发布版 `panic = abort`）。

### Kotlin / Android（`com.yoyocontrol.link`）

`android/link` 是一个 Android 库（AAR）：生成的 Kotlin（`src/main/kotlin/com/yoyocontrol/link/uu_link_ffi.kt`，别手改，
`scripts/link-android.sh` 生成并提交）+ 每个 ABI 一份 `libuu_link_ffi.so`（arm64-v8a、x86_64、armeabi-v7a，构建产物不提交）+ 手写的
`YoyoLink.kt`。API 和 Swift 是同一个形状、Kotlin 的写法：`bindEndpoint(config)`（`suspend`）、`LinkEndpoint`、`LinkListener`、
`LinkSession`、`RpcResponse`、`RpcResponder`、`DuplexResponse` / `LinkDuplex`、`AuthReply`，回调接口 `Authenticator`、`RpcHandler`、
`AddrObserver`、`LogSink`、`RtcSignaler`，函数 `generateLinkKey()`、`linkPublicKey(secretKey)`、`loadOrCreateLinkKey(path)`、
`identityFingerprint(identityKey)`、`signBinding(…)`、`verifyBinding(…)`、`setLogSink(sink)`、`defaultGuardSettings()`、`linkVersion()`；
异步的调用都是 `suspend fun`，数字是无符号类型（`UShort`、`UInt`、`ULong`），字节是 `ByteArray`。和 Swift 不同的两处（Kotlin 里
重名，`link/ffi/uniffi.toml` 的 `[bindings.kotlin.rename]`）：错误 `LinkException`（`.Denied(code, detail)` 等）的字段叫 `detail`
（`message` 是 Throwable 自己的）；端点的关闭叫 `shutdown()`（`close()` 是 AutoCloseable 的：只放掉句柄）。
`LinkSupport.kt` 是 `LinkSupport.swift` 的 Kotlin 版：`LinkChannel`、`LinkCloseCode`、`LinkControlMessage`（kotlinx-serialization 的 `JsonObject`）、
`sendControl(JsonObject)`、Flow 版的 `controlMessages()` / `clientEvents()` / `serverEvents()` / `datagrams(channel)` / `sessions()` /
`addressUpdates()`、挂起 lambda 版的 `listen(settings, scope, authenticate, rpc)`（回调立刻返回，活在 `scope` 的协程里做）、`LinkLog.setHandler`。
`LinkClientStreams(session, scope)` 是客户端的分流（iOS `YoyoLinkConnection` 的读取那一半）：它自己读控制流和媒体事件，按流 id 分给每一路视频 / 声音
各自的 Flow（这一路的控制消息、帧、包、指针位置，最后 `Ended`），`openVideo(query)` / `openAudio(query)` 先 `open_video` 再发 `video.open`，
不属于任何流的控制消息进 `messages`，输入确认进 `inputEvents`。屏幕库 `android/screen` 用它（`android/README.md`）。

- **先 `YoyoLink.init(context)`**（`Application.onCreate` 里，一次）：iroh 的 DNS（系统的 DNS 服务器）和网卡信息经 JNI 问 Android，
  要 App 的 `Context`（`ndk-context`；`link/ffi/src/android.rs`）。不调的话第一个端点就让进程 abort（`android context was not initialized`）。
- 权限：库的 manifest 带 `INTERNET`（合并进 App）。Android 11 起 App 读不了 netlink 的网卡列表、`/sys/class/net`（日志里有
  `avc: denied { nlmsg_readpriv }`、`{ search } … sysfs_net`），iroh 照样能用：不是错。
- **回调别阻塞**：`Authenticator`、`RpcHandler` 等在 Rust 的线程上同步调用（JNA 临时挂到 JVM 上），要立刻返回；回答经回答对象，
  在自己的协程里做（`scope.launch { responder.respond(…) }`）。在回调里 `runBlocking` 调异步的 `respond` 会让进程 abort
  （`attempting to detach while still running code`：JNA 在内层回调结束时把线程从 JVM 摘掉）。
- 依赖：JNA（`net.java.dev.jna:jna@aar`，带它自己每个 ABI 的 `libjnidispatch.so`）、kotlinx-coroutines；`minSdk` 26。
  `consumer-rules.pro` 给使用方的 R8 留住 JNA 和绑定（反射找的类、回调）。

### Node（`@yoyocontrol/link`）

`bindEndpoint({ role, secretKey, port?, relays?, portmapper?, guard?, rtcPort?, rtcStunServers?, rtcExternalOnly?, bindIps? })` → `Endpoint`
（`id`、`port`、`rtcPort`、`addRtcExternalAddr` / `removeRtcExternalAddr`、`dialRtc(signal, fingerprint, hello)`、`addrInfo()`、`watchAddr(cb)`、
`binding(identityKey)`、`networkChanged(iface?)`、`dial(target, hello, { connectTimeoutMs })`、
`listen({ server, features, authenticate, rpc, rpcBlockedPaths, maxRequestBody, identityKey, exit })`（`exit: { lan?, local?, dns? }`：
「出口」）、`close()`）；`Listener`（`accept()`，可
`for await`；`acceptRtcOffer(json, ip?)`）；`Session.transport`（`"quic"` / `"rtc"`）；
`Session`（`sendControl` / `recvControl` / `controlMessages()`、`request(req, body?)`、`sendDatagram` / `sendDatagramRaw` /
`recvDatagram` / `datagrams(channel)`、`targetBitrate`、`path()`、`stats()`、`peerStats()`、`setMediaStats`、`close(code, reason)`、
`closed()`；媒体 `openVideo`、`canSendFrame`、`frameRateCap(stream)`（旧的原生插件没有：null）、`sendFrame(stream, { codec, kind, width, height }, au)`、`sendAudio`、`sendCursor`、
`requestKeyframe`、`nextServerEvent()` / `serverEvents()`、`sendInput("discrete" | "move", event)`、`frameDecoded`、
`nextClientEvent()` / `clientEvents()`，事件是带 `type` 的对象）；`RpcResponse`（`status`、`headers`、`chunk()`、`readAll()`、`text()`、`json()`、`for await`、`cancel()`）；
`RpcResponder`（`head`、`write`、`finish`、`respond`、`json`、`stopped`、双工请求的 `acceptDuplex(headers)`）；`Session.requestDuplex(req)` →
`DuplexResponse`（`status`、`headers`、`duplex`、`readAll`）；`Duplex`（`send({type,…})` / `sendText` / `sendBinary`、`recv()`、`for await`、
`finish`、`cancel`、`stopped`）；`generateLinkKey`、`linkPublicKey`、`loadOrCreateLinkKey`、
`identityFingerprint`、`signBinding`、`verifyBinding`、`setLogSink`；`Channel`、`CloseCode`；错误都是 `LinkError`（`kind`，拒绝时
`code`）。`authenticate(request)` 返回（或 resolve 成）`{ ok: true, principal, features? }` / `{ ok: false, code, message? }`；
`rpc(session, request, body, response)` 抛错时回 500。

## 构建

- Rust：`cd link && cargo test`（沙盒外，第一次要下载 crate）。iOS 静态库：
  `cargo build --release --target aarch64-apple-ios -p uu-link-ffi`。
- Swift：`scripts/link-apple.sh build` 编三个切片（ios-arm64、ios-arm64-simulator、macos-arm64），去掉调试信息（约 80 MB → 17 MB
  一个切片），打成 `link/target/apple/YoyoLinkFFI.xcframework`（不提交），并把生成的 Swift 写进 `Generated/`（提交）。
  根 `Package.swift` 看到本地的 xcframework 就有 `YoyoLink` 这个 product：`swift build --product YoyoLink`。没有本地构建时用
  发布的二进制：公开仓库 `yoyocontrol/yoyo-control` 的 release `link-apple-vX.Y.Z` 里那个 zip（`linkRelease`：URL + SwiftPM
  校验和，`.binaryTarget(url:checksum:)`，谁都能下，不用任何账号）；设成 nil 时包里就没有 `YoyoLink`，别的 product 不受影响。
  换了 `link/` 的代码要发新版本再改 `linkRelease`：发布的二进制和提交的 Swift 绑定要出自同一份代码。
  `scripts/link-apple.sh check` 核对提交的绑定和代码一致；`scripts/link-apple.sh release <x.y.z>` 构建、核对、打 zip 并给出
  校验和（上传为 release 的附件，再把 URL 和校验和写进 `linkRelease`）。
- 链接需要的系统库（根 `Package.swift` 已写）：Network、SystemConfiguration、Security、CoreFoundation、iconv、objc。
- Kotlin / Android：`scripts/link-android.sh build`（沙盒外；要 NDK：`ANDROID_NDK_HOME` / `ANDROID_NDK_ROOT`，或 `$ANDROID_HOME/ndk/`
  下最新的那个）按 API 26 用 NDK 的 clang 编三个 ABI 的 `.so`（`cargo rustc --crate-type cdylib`：`link/ffi/Cargo.toml` 不列 cdylib，
  Apple 的构建不变；release profile，但留着符号表给 UniFFI 读绑定的元数据，拷进 `link/target/android/jniLibs/<abi>/` 时再
  `llvm-strip`；按 16 KB 的页链接），用 `uniffi-bindgen`（`link/ffi` 的 bin，`bindgen` feature）从 arm64 的 `.so` 生成 Kotlin，
  写进 `android/link`（提交）。`scripts/link-android.sh check` 核对提交的 Kotlin 和代码一致。然后 `cd android && ./gradlew :link:assembleRelease`
  （JDK 17）→ `android/link/build/outputs/aar/link-release.aar`；没先编 `.so` 时 Gradle 直接报错。
  2026-12-07 在 M 系列 Mac 上（NDK 27.2）：第一次 `build` 约 8 分钟（三个 ABI 各约 2.5–3 分钟的 fat LTO + 生成器），`.so`：arm64-v8a
  12.5 MB、x86_64 15.3 MB、armeabi-v7a 8.6 MB（剥过符号），AAR 18.7 MB（压缩后，三个 ABI 都在里面；App 按 ABI 分包后只装一个）。
  依赖只有 Android 的 `libc` / `libm` / `libdl`，不要 `libc++_shared.so`。
  设备上的测试：`android/link/src/androidTest`（`ANDROID_SERIAL=<设备> ./gradlew :link:connectedDebugAndroidTest`）：库加载、钥匙、
  身份绑定的签名和核对、同一进程里服务端 + 客户端两个端点经回环开会话（拒绝错的凭证、`welcome`、控制消息、RPC、数据报、关闭）；
  加 `-Pandroid.testInstrumentationRunnerArguments.linkProbe=<id>@<ip:port>` 再和另一台机器上的 `uu-link-probe serve` 开一个会话
  （RPC `/echo`、控制 ping → pong、数据报通道 14 回显；模拟器里本机是 `10.0.2.2`）。2026-12-07 在 Android 15（API 35，arm64 模拟器）
  上五个都过了，probe 在这台 Mac 上（`serve --bind 127.0.0.1`，经模拟器的 NAT，RTT 10–100 ms）；同一天在一部真机上（Android 11，arm64，
  家里的 Wi-Fi，probe `serve --bind <Mac 的局域网地址>`）五个也都过了，probe 记的是 `session opened Phone lan`。没验证的：x86_64 和
  armeabi-v7a 的 `.so`（编了没在设备上跑过）、中继和打洞、换网络（App 要自己在网络变化时调 `networkChanged`）、App 开着 R8 时的规则、
  WebRTC。媒体（2026-12-14，`LinkMediaTest`）：同一进程里的服务端把本机 MediaCodec 编的 H.264（768×432，30 fps）经媒体层发给客户端，
  `LinkClientStreams` 开流、MediaCodec 解码每一帧并回 `frame_decoded`、要关键帧、`report`、关流；模拟器上 90 帧全部解出，第一帧 164 ms
  （共用的服务端在 `src/androidTestShared`，`:screen` 的设备测试也用它）。
- Node：`npm -w packages/link run native` 编本机的 `.node`（`release-node` profile：`panic = unwind`）放进
  `packages/link/native/uu-link.<platform>-<arch>[-gnu].node`；加载顺序 `$YOYO_LINK_NATIVE` → `native/` → JS 旁边（`dist/` 的拷贝，Linux 的 `vendor/link`）→ 仓库里的
  `link/target/{release-node,debug}`。`npm -w packages/link test`。
- 浏览器：`npm -w packages/link-web run wasm` 编 `uu-link-wasm`（`wasm32-unknown-unknown`，`release-wasm` profile：保留 wasm-bindgen
  要读的 `target_features`），用 Cargo.lock 里同版本的 wasm-bindgen-cli（没有就装一次到 `link/target/tools`）生成胶水：
  `packages/link-web/src/wasm/uu_link_wasm.js` / `.d.ts` 提交，`.wasm`（约 250 KB，gzip 约 90 KB）不提交，`npm run build` 把它放进
  `dist/wasm/`，`git-dist.sh link-web` 发布时随 dist 提交。`npm run wasm:check` 核对提交的胶水和代码一致。
- Linux 的 `.node`：`linux/release.Dockerfile` 的 `link-addon` 阶段，在构建机上用 `rust:1.96-slim-bookworm` 交叉编译到目标架构
  （gcc 的交叉链接器，glibc 同 Debian 12），产物放进发布包的 `vendor/link/uu-link.linux-<x64|arm64>-gnu.node`（`linux/README.md`「发布」）。
  也可在 Mac 上 `cargo zigbuild --target x86_64-unknown-linux-gnu.2.36`（glibc 2.36 = Debian 12）。
- Windows 的 `.node`：`windows/build.sh` 在 Mac 上按 `x86_64-pc-windows-gnu`（mingw-w64）编，放成 `vendor/link/uu-link.win32-x64.node`；N-API 的
  符号经一个指向 `node.exe` 的导入库链接（`windows/README.md`「发布」）。

- Node 的发布包：`scripts/link-node.sh release <x.y.z>` 一次编出四个系统的插件（darwin-arm64 本机；linux-x64 / arm64 用上面
  `link-addon` 阶段，docker buildx；win32-x64 照 `windows/build.sh` 用 mingw-w64），每个系统打一个
  `uu-link-node-<x.y.z>-<os>-<arch>.tgz`（`package.json`、`dist/`、`native/` 里那一个 `.node`、LICENSE、NOTICE），写出 `SHA256SUMS`。
  上传为公开仓库的 release `link-node-v<x.y.z>`：不想自己编 Rust 的程序（比如 nest 的网关）按版本和 sha256 下载它，解开就能
  `import` 它的 `dist/index.js`（加载器在 `native/` 里找到插件）。

## 测试工具

- `uu-link-netem --listen <ip:port> --to <ip:port> --profile lan|5g|bad|handover`：两个方向各自损伤。

  | 配置 | 内容 |
  | --- | --- |
  | `lan` | 单程 2 ms |
  | `wifi`（只在模拟器里） | 单程 3 ms + 0–3 ms，0.1 % 丢包，约每 8 s 扣住 80–250 ms（不丢，一起送到），约每 20 s 一次 20–60 ms 的连续丢包，80 Mbps |
  | `5g` | 单程 35 ms + 0–15 ms 抖动（不乱序），1 % 随机丢包，0.2 % 的包开始一串 5–20 个的连续丢包，30 Mbps 瓶颈、队列 60 ms |
  | `bad` | 60 ms + 0–40 ms，5 % 丢包，0.5 % 开始 30 个的连续丢包，10 Mbps、队列 100 ms |
  | `handover` | 35 ms + 0–5 ms，从第 10 s 起每 10 s 断 300 ms，之后 3 s 多 20 ms |

  单项可以在 `--profile` 后覆盖（`--delay`、`--jitter`、`--loss`、`--burst`、`--reorder`、`--rate`、`--queue`、`--handover-every`…）。
  `--fade-file <路径>`：测试说什么时候变坏的网络。文件在时每个包多扣它写的毫秒数（第二个数：再丢这么多 %），空文件 = 全丢；
  每 20 ms 看一次（「另一条路」的端到端测试掐主路用）。
  一串连续丢包最多持续 300 ms（按个数算的一串，在很慢的流上会变成几秒的全黑，那就不是「成串丢包」了）。
- `link/core/tests/failover.rs`：直连不通时换路（「直连不通时换路」）。`cargo test -p uu-link --test failover -- --nocapture` 打印改前改后的秒数，约 1 分钟。
- `uu-link-probe serve [--port] [--key] [--token] [--bind <ip>] [--rtc …] [--floor-mbps 40]` / `uu-link-probe dial <id> <ip:port> [--seconds 10]
  [--load-mbps 8] [--video] [--download <MiB>] [--bind <ip>]`（WebRTC：`serve-rtc` / `dial-rtc <signal url> <fingerprint>`，「WebRTC」「拿浏览器试真的服务端」）：握手时间、RPC 往返和 8 MiB 下载、控制消息往返，然后同时跑 50 Hz 的数据报 ping
  （通道 14）和合成的数据报负载（通道 15），打印 `link:` 行和汇总。服务端默认不碰路由器（`--portmap` 才映射）。服务端给每个会话
  的目标设 `--floor-mbps` 的下限（给负载留地方；`0`：只跟码率控制，和真的服务端一样，量拥塞控制时用这个）。`--download` 在同一个
  会话里从第 2 s 起拉这么多 `/bytes`，打印速度（和 `--video` 一起：画面旁边的大文件传输）。
- 出口（「出口」）：`uu-link-probe serve … --exit [lan,local]` 是一个出口；`uu-link-probe target [--port 47990] [--bind <ip>]` 是给它
  连的「网站」（TCP：`D <字节数>` 下载、`U` 上传、`E` 回声；UDP 回声）；`uu-link-probe exit-bench <id> <ip:port> --target <ip:port>
  [--mib 64] [--connects 40] [--parallel 8] [--tests first,down,up,par,udp,dns] [--name <域名>] [--direct] [--relay <url>]`
  量新连接的首字节、下载、上传（带进程的 CPU）、并行下载、UDP 回声（50 Hz 和 1400 字节的）、经出口的 DNS；
  `uu-link-probe socks <id> <ip:port> [--listen 127.0.0.1:1080]` 是一个经出口的 SOCKS5 代理（`curl --socks5-hostname`），拿真的
  网站试。只经中继拨时地址写 `,`。
- 隧道（「出口」里的「隧道」），只在 Linux：`uu-link-probe tun <id> <ip:port> [--dev uutun0] [--mtu 1500] [--dns <ip>] [--compact]` 开一个
  TUN 设备（要 `CAP_NET_ADMIN` 和 `/dev/net/tun`），内核路由进去的包经出口出去；打印 `tun <dev> …` 之后给它地址和路由
  （`ip addr add 10.111.0.2/24 dev uutun0 && ip link set uutun0 mtu 1500 up && ip route add <目的> dev uutun0`；别把服务端的
  地址路由进去），每 10 s 一行 `tunnel:` 统计。容器里 `docker run --cap-add NET_ADMIN --device /dev/net/tun`。
- `uu-link-probe watch <id> <ip:port> [--credential <text>] [--query <流的查询>] [--seconds 30] [--open-after <ms>] [--csv <file>] [--h264 <file>] [--bind <ip>]`：
  一台没有屏幕的手机，接真的屏幕服务端（Mac 的、yoyo-linux）：按 `--credential` 开会话、`video.open`，每帧回「解码了」，每 5 s 一行 `link:`，最后汇总——各类帧数、
  fps、`first picture … ms after video.open`（`--open-after`：`welcome` 之后过这么久才要流，像手机的屏幕页那样）、变了的画面从截屏到到达的时间（服务端的墙钟对本机的，同一台机器上才准；`over best` 以最快的一帧当两边时钟的差）、最长的几段空白、丢了 / 跳过多少。
  `--csv` 一帧一行，`--h264` 把交给解码器的访问单元原样写成一个 Annex-B 文件（解码器放得出来的话，画面坏就是流坏）。
  yoyo-linux 在一台 Mac 上整条跑：`YOYO_VIDEO_HELPER=<linux/test/synthvideo> YOYO_LINK_NATIVE=<.node> node linux/server.mjs --host 127.0.0.1 --port 7390
  --link on --link-home <dir> --link-bind 127.0.0.1 --link-rtc-port off`（令牌经 stdin；另起一个程序握着 `GET /link/authority`、对每个 `auth` 回 `ok`），
  netem 在 `[::1]` 上收，`watch … --bind ::1`。
- `UU_LINK_TEST_CLOCK=4:1.072,8:1.057,3:0.978`：这个进程里每个会话的媒体时钟按这些「秒数:快慢」一段一段地走，周而复始——
  一台时钟被对时服务拉着走的虚拟机。给 probe 的客户端设上（`dial --video`、`watch`），对面的码率控制看到的就是「对端时钟快
  7 %」：没有往返那一步的服务端 3 s 内到 300 kbps，有的不降（真有瓶颈时照降：中间再放一个 `uu-link-netem --rate 6`）。
- 同一台机器上不用容器也行：让客户端只能经 netem 到服务端——服务端只绑 IPv4 回环，netem 在 IPv6 回环上收，客户端只绑 `::1`
  （它拿到服务端的 `127.0.0.1` 也发不过去）。Mac 服务端的 Link 测试这样跑：

  ```sh
  link/target/release/uu-link-netem --listen '[::1]:47952' --to 127.0.0.1:47951 --profile 5g &
  cd mac && YOYO_LINK_TEST_SERVER=127.0.0.1:47951 YOYO_LINK_TEST_CLIENT_BIND=::1 YOYO_LINK_TEST_DIAL='[::1]:47952' \
    YOYO_LINK_TEST_SECONDS=20 swift test --filter LinkSessionTests
  ```

  经 netem `5g` 偶尔要 0.5 s 才到 `welcome`（通常约 200 ms）：握手的一个包被丢了，而握手时还没有 RTT 样本，QUIC 按初始 RTT
  等一个 PTO 才重发（初始 RTT 现在是 100 ms，「拥塞控制」；333 ms 时那一次要 1.2 s）。netem 的随机数有固定种子，所以同样的
  测试每次丢的都是同一个包、每次都慢。
  （两边都绑 IPv4 时不行：macOS 上绑在 `127.0.0.1` 的套接字也发得到本机的局域网地址，反过来也一样，iroh 就换到直连的路径上。）
- 同一台机器上 netem 会被绕过：服务端把自己所有的地址告诉客户端，iroh 找到直连的路径就换过去（RTT 更低）。所以服务端放进
  容器，只经发布的端口可达：

  ```sh
  docker run --rm -v "$PWD/link:/src" -w /src -e CARGO_TARGET_DIR=/src/target/linux rust:1.96-slim-bookworm \
    cargo build --locked --release -p uu-link-probe
  docker run -d --rm --name link-probe -p 127.0.0.1:47921:47911/udp -v "$PWD/link/target/linux/release:/probe:ro" \
    rust:1.96-slim-bookworm /probe/uu-link-probe serve --port 47911
  link/target/release/uu-link-netem --listen 127.0.0.1:47922 --to 127.0.0.1:47921 --profile 5g &
  link/target/release/uu-link-probe dial <id> 127.0.0.1:47922 --bind 127.0.0.1 --seconds 20
  ```

  2026-11-01 在 M 系列 Mac 上（release）：

  | | 本机回环 | 经 netem `5g` |
  | --- | --- | --- |
  | 到 `welcome` | 1.8 ms | 197 ms |
  | RPC echo p50 / p90 | 0.14 / 0.16 ms | 94 / 101 ms |
  | 8 MiB RPC 下载 | 833 Mbps | 22 Mbps（30 Mbps 瓶颈） |
  | 控制消息往返 p50 / p90 | 0.08 / 0.10 ms | 94 / 101 ms |
  | 50 Hz 数据报 ping p50 / p90 / p99 | 0.21 / 0.63 / 5.9 ms，0 丢 | 96 / 101 / 110 ms，5.3 % 丢（两个方向） |
  | 8 Mbps 数据报负载 | 0 % 丢 | 3.6 % 丢（= 单向的随机 + 连续丢包），7.7 Mbps 送达 |

  `--video`：服务端按 `encoder_bps` 发 60 fps 的合成帧，客户端解码确认，同时 10 Hz 发离散输入。经 netem `5g` 20 s：
  1208 帧送达（60 fps，7.3 Mbps），FEC 补回 188 片、NACK 补回 230 / 发出 328，丢 5 帧、跳过 72 帧、4 次冻结（共 1.25 s），
  码率控制 13 → 17.7 Mbps；输入 216 发出 215 确认，确认往返 p50 101 ms / p90 106 ms（RTT ≈ 95 ms）。

## 还没做

- 局域网直连在 Mac 的虚拟网卡来去时断开的机理（「直连不通时换路」末尾）。
- 出口：iOS 这一侧（`YoyoExit`）编得过、绑定在 Mac 上端到端测过，**还没在真机的 Packet Tunnel 里跑过**（模拟器跑不了；
  50 MB 的上限下实际占多少、睡眠 / 换网络后重拨得怎样，都要真机上看）。Android 只有绑定（`dialExit` / `startTunnel`），
  VpnService 那层没做；Mac 服务端（`YoyoServer`）的绑定能当出口了（`ServerSettings.exit`），App 里还没开关。ICMP 不带
  （`ping` 不通）。IPv6 的目的地要出口自己有 IPv6。紧凑档一条连接一个来回最多 1 MB（又快又远的路上是它在限速）：流窗口
  是连接建立时定死的，按读的快慢伸缩要改 noq。
- 千兆的干净链路上一口气读写的一条流只有 270–480 Mbps、每次差得多（普通 TCP 900；有背压的隧道 770–850）：BBR 起步时冲过
  头丢包，没修。
- noq 的几处补丁（「拥塞控制」）还没报给上游，`link/vendor/noq-proto` 是整份源码：升 noq 要重新对一遍。
- 很差的链路（`bad`：单向 10 % 的成串丢包）上批量传输只有链路的 5–7 %：丢包率在闸门的 20 % 上下，BBR 时垮时起。
- 时钟：往另一个方向偏时（单程延迟越走越小）排队被少算，那时只剩丢包和趋势在管；`rtc` 传输没有往返下限（上面「媒体」）。
  Linux 的媒体时钟还是 CLOCK_MONOTONIC（跟着对时走），帧和声音的时间戳也是它的。
- WebRTC：Linux 还不接信令服务的 `rtc`（只有令牌监听的 `POST /link/rtc`）；`welcome` 比 QUIC 多 3 个多 RTT；可靠的大下载 6–13 Mbps（QUIC 22）。
- 中继只有一台（relay1，美西）：单点，欧洲、亚洲的用户绕远；多了用户再加地区（iroh 按 RTT 选）。iroh 的中继走 TCP（WebSocket）：
  经它的会话丢包时有队头阻塞，靠尽快打洞换成直连。
- 客户端：Link 上的剪贴板文件按整块读，没有进度。
