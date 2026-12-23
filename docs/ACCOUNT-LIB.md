# 账号库：注册账号、用账号绑定设备

2026-11-22 定的方向，**在做**。一个人注册一个账号，他的电脑、手机、浏览器都挂在账号下：新设备登录一次，账号里的电脑就都出现；
移除一部设备，在线的电脑几秒内就不认它。这一整套做成 Yoyo Control 的**库和服务端程序**，任何产品拿去配上自己的登录方式和服务就能用，
不用自己写一行账号代码。产品之间互不相干：每个产品跑自己的账号服务器，账号不互通。

状态的写法和每一步做到哪：见文末「顺序」。

## 不变的规矩

- **电脑只认它自己发的令牌。** 账号服务器签的是**入场券**（短，只给一台电脑）；电脑验过入场券才发自己的令牌，之后每个请求只验它自己的令牌。
- **主人钉在电脑上。** 电脑加入账号时记下账号服务器的地址、签名公钥和主人；之后账号服务器说什么都改不了，换主人只能在电脑上先退出再加入。
- **账号服务器不在数据的路上。** 画面、声音、请求照旧在设备和电脑之间走 uu Link（直连、打洞，不行再经中继），端到端加密（`LINK.md`）。
  它停了，已登录的设备照常用，只是新设备登不进来、撤销发不出去。
- **不登录也能用。** 扫码配对、令牌、Link 和账号无关，一直都在。
- **库里不带任何地址和使用方的名字。** 登录系统、中继、信令、推送……都是运营者在配置里给的。

## 设备锁（每个账号一个开关）

账号服务器能不能直接放人进电脑，是唯一要产品自己选的事。

- **锁关着**：入场券就够。设备登录 → 账号服务器签券 → 电脑认。方便；代价是运营账号服务器的人（或攻破它、盗了登录账号的人）能进账号里的每台电脑。
- **锁开着**：电脑还要看到一台**已信任设备**的签名为这部新设备背书。已信任的设备各有一把锁钥匙（Ed25519，在设备上生成、不出设备）；
  新设备登录后，已信任的设备上弹出「允许“B”吗？」，点允许 = 用锁钥匙签 `{ account, device, key }`。电脑同时核对入场券和背书。
  攻破账号服务器、盗了登录账号，都只拿得到入场券。和 Tailscale 的 Tailnet Lock 一个思路。

细节：

- 锁钥匙的集合是一条**签名链**：第一条（开锁）由开锁的设备签，之后每次加 / 减锁钥匙都要集合里现有的一把签。电脑加入时钉住链头，之后跟着撤销名单
  一起取新的条目，逐条验签。账号服务器只能转交，造不出、删不掉。
- 开锁时生成几个**关锁密钥**（只显示一次，链里只存哈希）：所有已信任的设备都丢了，用它关锁。另一条退路一直在：走到电脑前扫码配对。
- 锁关着时电脑也接受一条新的开锁链（那只会让它更严）；锁开着时，关锁要关锁密钥，账号服务器单独做不到。
- 默认开还是关由运营者在配置里定（`lock: "on" | "off"`），用户可以改。

## 一部设备登几个账号

App 和网页可以**同时登着几个账号**（自己的、测试用的、帮家人看的），用哪台电脑就是在用哪个账号，不用来回退出登录，每个账号的电脑的通知都照常来。
账号服务器不用为此改：同一把设备钥匙登进每个账号，在每个账号里都是它自己的一部设备、各有各的会话。客户端库要做到：

- 存一份**登录的列表**，每个账号一条，键 = 账号服务器 + 账号 id；同一个账号再登录替换它那条，不算两个。只存一份的旧数据读成只有它的列表。
- 「再登一个账号」时登录窗口不沿用登录系统记着的身份：`/v1/signin` 带 `prompt=login`（App 另用不共享 cookie 的窗口），才登得上另一个人。
- 每条登录各自列电脑、要入场券、拿掉不再列的电脑，只动它自己的：账号列出的电脑就算这个账号的（之前自己配对的也算），一台电脑换了账号，
  列出它的那个账号接管它。一个 401 只忘掉它那一条，退出一个账号就拿走它列出过的电脑，从没在账号里的留着。
- 加入码带着服务器时只给那台服务器上的账号；登着几个时由使用方的界面问加到哪个。「我的设备」、移除电脑都按电脑所属的账号做。
- 设备锁开着时，锁钥匙也是每个账号各一把，在各自的链里。

（第一个使用方的 App 和网页这样做；`account-web` 0.4.0 有登录的列表、`prompt=login` 和按账号忘掉；`YoyoAccount` 有
`AccountSessionStore`（登录的列表、设备钥匙）、`AccountSignInRequest` 的 `prompt`；Android 的 `android/account`（2026-12-07）有同样的几样，
另加 `AccountSessionStore.withSession`（401 只忘掉那一条）；列电脑和对账仍在使用方那边。）

## 组成

| 包 | 在哪跑 | 做什么 |
| --- | --- | --- |
| `@yoyocontrol/account-server`（`packages/account-server`） | 运营者的服务器 | 账号服务器本身：登录、目录、入场券、撤销名单、设备锁的链、服务、订阅、管理命令 |
| `@yoyocontrol/account`（`packages/account`） | 电脑（Node：Linux、Windows 服务端，及任何 Node 写的服务）；借出服务的那一端 | 电脑这一半（`AccountMember`）：加入 / 退出、钉主人、验入场券和背书、跟撤销名单、取服务；服务验服务票（`ServiceKeys`） |
| `YoyoServer` 里的 `AccountMembership` | 电脑（Mac） | 同上，Swift，同一份成员文件，含加入码（`startJoin` / `confirmJoin` / `cancelJoin`）；还没有：服务 |
| YoyoKit 的 `YoyoAccount` | iPhone / iPad | `AccountClient`（会话由 kit 存）：通过 Apple 登录、邮箱、电脑清单、入场券、加入钥匙、订阅、设备、退出、删除、同意扫码登录和加入码；给自己存登录的 App：`AccountServerClient` + `AccountSignInRequest`（经运营者的登录系统：授权码 + PKCE）+ `AccountSessionStore`（几个账号、设备钥匙）（`AccountServerAPI.swift`）。还没有：锁钥匙和批准 |
| `android/account`（Gradle 模块 `:account`，包 `com.yoyocontrol.account`） | Android（API 26 起）及任何 JVM | `AccountServerAPI.swift` 的 Kotlin 版，给自己存登录的 App：`AccountServerClient`（OkHttp、挂起函数）+ `AccountSignInRequest`（登录窗口是 App 自己的 Custom Tab）+ `AccountSessionStore`（几个账号、设备钥匙：Ed25519 用 Bouncy Castle，各个 API 级别同一份）+ `AccountJoinCode`。纯 Kotlin/JVM，没有 Android 的类；`:account-device` 在设备上跑同一套测试。还没有：通过 Apple 登录、邮箱（`AccountClient` 那一半）、锁钥匙和批准 |
| `@yoyocontrol/account-web`（`packages/account-web`） | 浏览器 | 网页的登录（会话绑在不可导出的设备钥匙上，每个请求签名；含扫码登录）、清单、入场券、同意别的端的码 |

电脑这一半给服务端的只是一个判断：「这个 hello 带的入场券（和背书）放不放行，放行的是账号里的哪部设备」，以及撤销名单变了时「哪些令牌作废」。
令牌怎么发、存在哪仍是服务端自己的事（Mac / Linux 的 `devices.json`：`RemoteDevices.admit` / `@yoyocontrol/remote` 的 `DeviceStore.admit` 发、
`prune` 跟着名单删，或使用方自己的登录模块）。

## 账号服务器

一个 SQLite 文件（`node:sqlite`）加签名钥匙文件，都 0600。可以作为程序跑（`yoyo-account-server`，配置是环境变量，全部列在
`packages/account-server/src/main.ts` 开头；管理命令 `yoyo-account-admin`），也可以作为库挂进运营者自己的 HTTP 服务
（自己建 `AccountConfig`，`new AccountService({ cfg, store, ring, idp }).handle` 是 Node 的请求处理函数）。

**登录**（`providers`，可以同时开几种）：

- `oidc`：任意 OpenID Connect（自己的、Keycloak、Google、微软……）：发现文档、授权码 + PKCE、nonce。账号 = `iss` + `sub`。
  谁都能注册的登录系统必须给 `allow`（`sub` 或 `@域名`）或明说 `open`。
- `apple`：iOS 上的原生「通过 Apple 登录」（`POST /v1/auth/apple { identityToken, nonce, name?, device }`：服务器验 Apple 的公钥、`aud` 在
  `ACCOUNT_APPLE_AUDIENCES` 里、nonce 的 SHA-256）。只有它时不用配 OIDC（`/v1/signin` 404）。Apple 谁都能注册：要 `ACCOUNT_OPEN=1` 或 `ACCOUNT_ALLOW`。
  Apple 也是 OIDC 提供方，网页走 `oidc` 那条（同一个 `iss` + `sub`，同一个账号）：`ACCOUNT_OIDC_ISSUER=https://appleid.apple.com`、
  `ACCOUNT_OIDC_CLIENT_ID=<Services ID>`（开发者网站 › Identifiers › Services IDs，开 Sign in with Apple，主 App ID 是 App 的，
  Return URL 是 `<ACCOUNT_PUBLIC_URL>/v1/callback`）；不给 `ACCOUNT_OIDC_CLIENT_SECRET` 时，客户端密钥用 Sign in with Apple 的钥匙
  （`ACCOUNT_APPLE_TEAM_ID` / `_KEY_ID` / `_KEY`）每次现签（`AccountConfig.appleSecret`）。对 Apple 只要 `openid`（Apple 不认 `profile`，
  `name` / `email` 要 form_post 回调）：网页上新注册的账号没有名字，App 先登录过的账号沿用它的。删除账号时撤销 Apple 授权（`ACCOUNT_APPLE_TEAM_ID` +
  `_KEY_ID` + `_KEY`，三个一起给才做）。
- `password`：**邮箱和密码**，账号服务器自己就是登录系统（`ACCOUNT_PASSWORD=1`；`AccountConfig.password = { mailer }`）。
  注册：`POST /v1/auth/password/register { email, password, locale? }` 往邮箱发 6 位验证码，`POST /v1/auth/password/verify { email, code, name?, device }`
  建账号、发会话；登录：`POST /v1/auth/password { email, password, device }`；忘记密码：`/v1/auth/password/reset { email }` 发码、
  `/reset/confirm { email, code, password, device }` 换密码（账号的其他会话全部结束）。账号 = `iss` `<ACCOUNT_PUBLIC_URL>/password` + 随机的 `sub`，
  邮箱（小写）记在 `password_logins`；和 Apple 登录的账号是两个账号。密码 8–256 字符，存 scrypt（N 2^15、r 8、p 1，加盐）；验证码只存哈希，
  10 分钟、5 次错就作废，同一个邮箱一分钟一封、一小时最多 5 封；同一个邮箱 15 分钟错 10 次密码就等着。对外不泄露谁注册过：已注册的邮箱再注册
  回答一样（邮件里说「已经有账号」，不给码），忘记密码对没注册的邮箱也回答一样（不发信）。请求带着网页的 `Origin`（`ACCOUNT_WEB_REDIRECTS`
  的源）时，会话就是网页的那种（绑设备钥匙，要 `device.key`）。谁都能注册：要 `ACCOUNT_OPEN=1` 或 `ACCOUNT_ALLOW` 的 `@域名`。
  发信：`Mailer`（`send({ to, subject, text })`，使用方自己给），或环境变量里的 Amazon SES（`ACCOUNT_MAIL_FROM`、`ACCOUNT_SES_REGION`、
  `ACCOUNT_SES_ACCESS_KEY_ID`、`ACCOUNT_SES_SECRET_ACCESS_KEY`；v2 `SendEmail`，请求在库里用 SigV4 签，不带 AWS SDK）。
  客户端：`@yoyocontrol/account-web` 的 `emailSignIn`，YoyoKit `YoyoAccount` 的 `registerEmail` / `verifyEmail` / `signIn(email:password:)` /
  `requestPasswordReset` / `resetPassword`。试用：`yoyo-account-dev --password`（邮件打在终端里）。
- 设备拿到的会话：令牌只存 SHA-256；App 最长 90 天，网页 30 天且绑在设备钥匙上。

**扫码登录**（2026-11-27，`SCHEMA_VERSION` 6，表 `qr_signins`；总是开着，`/v1/config` 的 `signin.qr`）：已登录的设备把另一个端登录到同一个账号，
像 OAuth 的设备授权（RFC 8628），但新端的会话绑在它自己的钥匙上。

- 新端（浏览器、以后的桌面客户端）：`POST /v1/auth/qr { device: { name, platform?, key } }`（`key` 必须有：raw Ed25519，base64url）→
  `{ code, user_code, request, expires_in: 150, interval: 2 }`。`code`（8 个字母，同加入码的字母表）显示成二维码和文字；`request` 是只有它知道的
  轮询凭据（服务器只存哈希）。`POST /v1/auth/qr/poll { request }`：`authorization_pending` / `slow_down` / `access_denied` / `expired_token`，
  同意后 200 一次给出会话（和网页登录的一样：hosted、30 天、绑 `key`、每个请求 `<ns>-proof`），之后 `invalid_grant`。凭据被偷了也没用：
  会话离了那把私钥什么都不是。
- 已登录的设备（App 的会话，或带签名的网页会话）：`GET /v1/auth/qr/lookup?code=` 先看是什么（设备名、平台、发起时间、IP），
  `POST /v1/auth/qr/approve|decline { code }`。第一个同意的算数；码 150 秒、只能用一次；同意之后、新端取会话之前同意的那台设备被移除了，就不给。
- 限速：发起每个地址 6 个起、之后每 10 秒一个，同时开着的每个地址 5 个、总共 2000；轮询每个地址 30 个起、之后每秒一个，未知凭据算坏令牌；
  查看 / 同意的错码和加入码共用限额（每个会话每分钟 5、每个地址每分钟 10、每个账号每小时 30）。
- 新端进账号的设备列表，像别的设备一样能移除。二维码里是什么由产品定（库给 `code`）：一个 https 地址、码放在 `#` 后面（不进服务器日志）。
- 客户端：`@yoyocontrol/account-web` 的 `beginQrSignIn` / `qrSignInLink` / `signInCode`，`AccountClient.lookupSignIn` / `approveSignIn` /
  `declineSignIn`；YoyoKit `YoyoAccount` 的 `signInCode(_:)`、`lookupSignIn` / `approveSignIn` / `declineSignIn`（加入码：`joinCode(_:)`、
  `lookupJoin` / `approveJoin`）。试用：`yoyo-account-dev`（总是开着）。
- 删除账号（`DELETE /v1/me { authorizationCode? }`，账号自己的人）：撤销名单标记停用、列出它的电脑，账号删掉；不留墓碑（重新登录是新账号）。
  管理员的 `remove` 留墓碑。

**电脑加入**（都由那台电脑自己的 Link 钥匙签名证明它是谁）：

- 加入码：电脑要一个码，显示二维码；已登录的设备扫码同意；电脑再确认一次是谁同意的（名字和登录系统里的编号），坐在电脑前的人说「是」才算。
- 加入页（2026-12-21，`SCHEMA_VERSION` 7）：`https://<账号服务器>/c/<码>` 是真页面（账号服务器唯一的页面）：没登录就走和 App 同一套 OIDC 登录，
  回来后显示「把『<电脑名>』（<系统>，从 <IP> 发起）加入你的账号『<名字>』？」和一个「加入」按钮，同意走和 App 同一条逻辑。服务端渲染、
  没有脚本、`frame-ancestors 'none'` + `X-Frame-Options: DENY`、表单带 CSRF 令牌（POST 还查 `Origin` / `Sec-Fetch-Site`）；
  登录是这一页自己的（cookie，15 分钟，表 `page_sessions`），不是设备、不建设备会话；登录回来只回到本服务器的 `/c/<那个码>`（由码拼出，
  不收任何跳转参数），而且只在开始登录的那个浏览器里（cookie 绑定 `state`）。中文 / 英文按浏览器的 `Accept-Language`。
- 电脑自己的链接：`POST /v1/computers/enroll` 多给 `o`（只有电脑知道的 32 字节随机串，服务器只存哈希）和 `link`（`…/c/<码>?o=<o>`）；
  `enroll` 也收 `platform`（「Windows」「macOS」…，页上显示）。带对了 `o` 的同意（这个码的、没用过、码发出后 10 分钟内）标成「电脑自己打开的」，
  轮询的回答里 `computerLink: true`，`AccountMember` 见了就自己确认（电脑上不再点「是我」）；`o` 错、别的码的、用过、过期：410，码照旧等着。
  不带 `o`（二维码 `/C/<码>`、手输）的同意照旧要电脑上确认。`expect` 在页上照样生效（别的账号同意被拒，`o` 不会因此用掉）。
  Mac 的 `AccountMembership`（Swift）还没认 `computerLink`：它那边照旧要确认。
- 事先说好是谁（`expect`）：没有屏幕的电脑声明期望的账号，对的账号同意后自动确认。
- 加入钥匙：管理员给某个账号造的一次性钥匙，电脑凭它直接加入。
- 经已配对的设备：已经和电脑配对过的设备（经 Link，已有电脑自己的令牌）向账号服务器要一把一次性的加入钥匙（`POST /v1/join-keys`，
  只给 App 的会话，10 分钟，同时最多 16 把），经它们之间的连接交给电脑，电脑凭它加入（和管理员的加入钥匙同一条路）。用户登录后，App 把本机
  配对过的电脑逐台这样加进来，什么都不用点。
- 电脑说自己的时候可以带一个 `info`（JSON 对象，≤ 2 KiB，账号服务器不看）：产品自己的客户端要的东西（服务器编号、平台、怎么证明它是谁），
  清单里原样给出（`ComputerSelf.info`）。

**入场券**：`POST /v1/tickets { computer }` → EdDSA 签名的 JWT：`iss`、`sub`（账号）、`aud`（电脑的 Link id）、`dev`（设备 id、名字、公钥摘要）、
`sx`（设备在账号服务器的登录何时到期）、`jti`，120 秒。电脑发的令牌从不超过 `sx`。凭入场券进来的设备不能再替别人出配对码。

**撤销名单**：每个账号一份，带版本号，整份签名：被移除的设备、被移出的电脑、账号是否停用，加上设备锁的新条目。电脑用 Link 钥匙签名去取
（长轮询，没变就挂着等）；版本号不低于时钟，库从备份恢复也不会倒退。电脑看到签了名的名单里有自己，就退出账号（服务器只是「不再列出它」不算）。

**服务**（可选）：运营者给账号里的电脑带去的东西，库不认识它们是什么（`AccountConfig.services`，按名字）：

```
{ name: "relay", kind: "fixed", value: () => ({ url, token }) }   // 每台电脑一样，原样交出；null = 这会儿没有
{ name: "push",  kind: "token", url, service: "push" }            // 每台电脑一张自己的服务票（aud = <ns>-push，一天），服务用账号服务器的公钥验
```

环境变量给的是常用的几样：`relay`（`ACCOUNT_RELAY_URL` + 令牌）、`push`、`speech`、`signal`（只跟 relay 一起、不能等于 relay 的令牌）、
`web`（`ACCOUNT_WEB_REDIRECTS` 第一个的 origin）；别的收这台服务器服务票的服务用 `ACCOUNT_TOKEN_SERVICES=<名字>=https://<origin>,…`
（每样一张票，`aud = <ns>-<名字>`；名字不能和上面几样重）。回答是 `{ <名字>: {…} | null }`，没配的名字不出现。电脑用 Link 钥匙签名去取（启动时、
之后每 6 小时、自己的票快到期时），`AccountMember.services()` 按名字给出；电脑端的 `validServices` 只留完整的条目，使用方自己的规则
（这个要跟着那个）用 `options.validServices` 加。

**订阅**（可选，`entitlements`）：`appstore`：`POST /v1/entitlements/appstore { jws }` 验 StoreKit 的交易 JWS（证书链到 Apple Root CA - G3、
`ACCOUNT_APPSTORE_BUNDLE_ID` 和 `ACCOUNT_APPSTORE_PRODUCTS`），一份订阅归最后上报的账号。`GET /v1/me` 的 `entitlements.appstore`：
`{ active, productId, expiresAt, sandbox }`（没撤销的里最久的那份）。以后加别的来源（网页支付）也是同一个位置。

**签名钥匙**：Ed25519，第一次启动时生成；轮换时新钥匙由上一把背书，电脑只接受能从它钉住的公钥一路背书过来的。

**管理命令**：列账号、预先建账号、加入钥匙、停用 / 恢复 / 删除、撤销设备、换登录系统的 `iss`、轮换钥匙。

## 格式和已有的部署

- 报文和存储沿用库的来源——当时最完整的那份实现，库表结构一样（`SCHEMA_VERSION` 不变）。
- 线上的名字都由一个**命名空间**拼出来（`Wire`；账号服务器 `ACCOUNT_NAMESPACE`，电脑 `AccountMember` 的 `namespace`，服务 `ServiceKeys` 的
  `wire`），默认 `yoyo`：`<ns>-ticket+jwt`、`<ns>-revocations+jwt`、`<ns>-service+jwt`、`<ns>-key-endorsement+jwt`（钥匙里的
  `<ns>_endorsement`）、签名的文本 `<ns>-account-computer-v1` 等、会话 `<ns>_as_…`、加入钥匙 `<ns>_jk_…`、电脑的请求
  `Authorization: <Ns>Link …`、网页的 `<ns>-proof`、服务 `<ns>-<名字>`。已经在跑的部署把命名空间设成它原来用的那个，库、钥匙、电脑上的
  成员文件都原样接着用，已加入的电脑不用重新加入。
- 账号服务器的 `ACCOUNT_APP_REDIRECTS` 没有缺省值（以前的实现缺省是它自己 App 的地址）：要 App 登录就写上。

## 顺序

1. **账号服务器和 Node 的电脑端进库**：`packages/account-server`、`packages/account`（0.1.0，还没按 `git-dist.sh` 发布），以现有最完整的实现为底子，
   去掉具体产品的名字，测试跟着进来，另加电脑端对着真服务器的测试（`account-server/test/member.test.ts`）。（有，2026-11-22）
2. **第一个使用方换成用库**：行为不变，证明库能直接用；之后那边不再有自己的账号代码。两个包发布为 `account-v0.1.0`、`account-server-v0.1.0`
   （公开仓库的 tag）；那边用原来的命名空间，库、钥匙、电脑上的成员文件原样接着用；它的测试改用 `@yoyocontrol/account-server/testing`。（有，2026-11-22；
   它的线上部署换镜像、重启还没做）
3. **Yoyo Control 自己换过来**：`account.yoyocontrol.com`（relay1）跑 `account-server`（Apple 登录、Pro 订阅），Mac 的 `AccountMembership`、Linux / Windows
   用 `@yoyocontrol/account`，iOS 用 `YoyoAccount`；电脑由已配对的 iPhone 自动加入（加入钥匙）；「定向码」批准删了。库为此加了 Apple 原生登录、
   App 的加入钥匙、电脑的 `info`、App Store 订阅、自己删账号（0.2.0）。和第一个使用方一样先不开设备锁（入场券就够），锁在第 4 步。旧的 signal1 账号
   只有一个测试账号、没有电脑，没有迁移。（有，2026-11-23：公开仓库 `account-v0.2.0`、`account-server-v0.2.0`、`remote-v0.5.0`、`kit-v0.7.1`，Mac 1.3.0、`linux-v0.14.0` / `windows-v0.14.0`（预发布）、TestFlight 0.4.0）
4. **设备锁**：链、背书、关锁密钥，账号服务器、电脑端、iOS、网页一起。（没做）
5. **`account-web`**：网页的登录和清单。（有，2026-11-26：`packages/account-web` 0.1.0，以第一个使用方网页的账号客户端为底子，
   命名空间做成参数、去掉产品的文案、清单多给电脑的 `info`、`me()`；账号服务器能把 Apple 当网页的 OIDC 提供方（客户端密钥现签）；
   Yoyo Control 的网页用它登录（`webapp/`）、`@yoyocontrol/direct-web` 的 `admit` 凭入场券进电脑。0.4.0 加了几个账号同时登。第一个使用方的网页换用了它，iPhone App 换用了
   `YoyoAccount` 的 `AccountServerAPI.swift`（kit 0.7.9，以那个 App 的账号客户端为底子），那边不再有自己的账号代码。）
6. **Android**：`android/account`（2026-12-07）：`AccountServerAPI.swift` 的 Kotlin 版（同样的类型、报文、宽松解码、几个账号、`prompt=login`、
   回跳核对 `state`），JVM 上的单元测试、对着 `yoyo-account-dev` 走完整条路（登录、加入码加一台电脑、入场券、再登录、退出）的测试，
   都在 Android 11 上跑过（模拟器，和一部真机）。还没有：Android 上产品自己的 Apple / 邮箱登录（`AccountClient` 那一半），设备锁（第 4 步）；还没发布。

每一步做完在这里改状态；发布 npm 包按 `scripts/git-dist.sh`，Swift 按 `kit-vX.Y.Z`。
