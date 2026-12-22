# 本机 API：给同一台 Mac 上的程序用

Yoyo Control.app 在本机的一个 unix socket 上提供 HTTP API：本账号下的任何程序（自动化工具、别的 App、脚本）都可以
用它看屏幕、听声音、点击 / 打字、读写剪贴板、标出「正在被自动操作」。本文是本机使用方要知道的约定：怎么找到它、
怎么判断能不能用、兼容承诺，以及几个专门给本机使用方的能力。每个接口的参数见 `mac/README.md`「HTTP API」，
视频流 / 声音 / 输入的细节见 `PROTOCOL.md`，手机远程访问（uu Link、配对）见 `REMOTE.md`。

## 找到它

- **身份**：bundle id `ca.sarria.yoyocontrol.mac`，App 名 `Yoyo Control.app`。
- **固定的 socket**：`~/Library/Application Support/YoyoControl/screen.sock`。目录 0700、socket 0600：只有本账号能连。
  App（不带参数启动的 `yoyo-control`，菜单栏常驻、开机自启）在这里跑服务；同一个 home 只有一个 App（`app.lock` 上的 flock）。
- **`GET /status` 说明是谁**：每个回答（`ok` 与否）都带
  - `app: "YoyoControl"`：只认这个值的回答；别的东西在这个路径上应答 → 当作没有。
  - `version`（CFBundleShortVersionString，未打包时 `"dev"`）、`build`（CFBundleVersion，未打包时没有）。
  - `api`：整数，现为 **2**。HTTP API 有不兼容的变化时 +1；新增字段、接口、参数不加。使用方应声明自己支持的范围，
    超出范围按「需要更新 Yoyo Control / 需要更新自己」处理。
- **建议的发现顺序**：
  1. 连固定 socket（2 s 超时），`GET /status` 回答 `app == "YoyoControl"` 且 `api` 在支持范围内 → 用它。
  2. 没应答而 `/Applications/Yoyo Control.app` 或 `~/Applications/Yoyo Control.app` 存在 → `open -g -j <path>`（后台、
     不抢焦点），每 200 ms 探测一次，最多约 10 s → 回到 1。不建议用 Spotlight 找：它会找到各处构建目录里的旧版本。
  3. 都没有 → 告诉用户去安装。

  Node 程序可以直接用 `@yoyocontrol/local`（`packages/local/README.md`）：它按这个顺序找（也能自己拉起服务、或连一台远程的服务端），
  按调用方声明的 `api` 范围判断，保持一条 `/events` 并在断开后重连，剪贴板、流与声音的转发也在里面。
- **生命周期是 App 自己的**：服务是 App 的子进程，崩溃 / 声音失聪（exit 75）由 App 重启，缺屏幕录制权限时 App 也会定期重启
  服务以看到新授权。使用方只会看到 socket 短暂断开：`/events` 断了就重连，连不上就过一会儿再按发现顺序找。使用方不要杀它。
- 日志：`~/Library/Logs/YoyoControl/yoyo-control.log`（App 和服务的都在里面）。

### 自己拉起服务（开发用）

`yoyo-control --socket <path> --exit-on-stdin-eof` 直接跑服务，作为调用方的子进程（用 `YoyoServer` 库的 `ServiceHost`
搭的服务一样，见 `mac/README.md`「Embedding the service」）：stdin 断开（父进程没了）它就退出并删掉
socket；exit 75 表示「请马上再起一个」（不计失败、不退避），其它退出按 1 s 起翻倍、最多 60 s 退避。权限按
`Yoyo Control.app` 的签名记（启动时以 TCC responsibility disclaim 重新拉起自己），所以要用打包好的 App 里的可执行文件。
这样跑起来的服务没有远程访问。

## 兼容承诺

- `api` 不变时只做兼容的新增：新字段、新接口、新的可选参数。使用方要忽略不认识的字段（包括 `/status.features` 里不认识的键）、
  `/events` 里不认识的 `type`、流里不认识的分段类型。
- 改名时旧名字先保留，下一次 `api` +1 时删。
- 2026-11-01：发布前的另一套名字删掉了（流与声音的旧媒体类型和旧边界、`/clipboard/file` 的旧文件名头、环境变量 `YOYO_AUDIO`
  的旧名）。现在只有一套：下面「流的媒体类型」、`Content-Disposition`、`YOYO_AUDIO`。`api` 仍为 1。
- 2026-11-28，`api` 2：自动化的旧名字删掉了（`POST /agent-control`、`/status` 的 `agentControl`、`POST /automation` 的
  `title` 字段）。只用 `/automation` 的使用方不受影响，把支持范围放宽到 1–2 即可（`@yoyocontrol/local` 0.3.0 起）。
- 远程控制优先：配对的手机拿着控制权时，本机 socket 上的 `POST /input` 回 409
  `{ error, code: "controlled-elsewhere", controllerDevice: { id, name } }`。`/status` 的 `control` 和 `/events` 的
  `{"type":"control",…}` 说明现在谁在控制（`REMOTE.md`「控制权」）。本机使用方不是控制者：没有手机拿着时照常输入。

## 本机自动化：`POST /automation`

程序要替用户操作这台 Mac 时，先告诉 Yoyo Control，让用户看得见、停得下：

- `POST /automation { active: true, label?: "Claude" }` → 每块屏幕一圈橙色发光边框（不动：会动的边框让这块屏幕的每条流在画面静止时也满帧发送），顶部胶囊
  「Claude 正在使用这台电脑 · 按 Esc 停止」/ "Claude is using this computer · press Esc to stop"（按系统语言；没有 `label` 时是
  「自动化程序正在使用这台电脑」/ "Automation is using this computer"）。`label` 是谁在操作（一行，≤ 40 个字符，控制字符变空格），
  文案由 Yoyo Control 按系统语言组织，使用方不用管本地化。active 期间再发一次带新 `label` 的请求会重画胶囊。
- active 期间，用户按下不带 ⌘ ⇧ ⌥ ⌃ 的 Esc（不是本进程发出的；经 `/input` 发出的键不算）→ 吞掉这个键、结束 active，
  `/events` 发 `{"type":"abort","reason":"esc"}`。使用方收到后应当停下。没有辅助功能权限时装不上这个键盘监听：回答的 `esc: false`，
  胶囊也不提 Esc。
- `POST /automation { active: false }` 收起。使用方退出前、做完一轮操作后都应当发；Yoyo Control 不会替它超时收起。
- 回答 `{ ok: true, active, esc, label? }`；`/status` 的 `automation` 同样形状。边框窗口从不出现在任何画面里。
- 只有一个状态：两个使用方同时用会互相覆盖。

## 锁屏与解锁：`/console/*`

本机使用方可以替用户锁上 / 解开这台 Mac 的控制台。只在 unix socket 上（配对的手机经 Link 来是 404），只在服务所在账号的图形会话
**就是控制台上的那个**时可用（快速切换用户后在后台的会话回 `not-console`）。同一时间只跑一个：后来的请求等前一个做完，再重新看一遍。

**解锁** `POST /console/unlock { password }` → `{ ok, unlocked, already?, reason? }`。密码由调用方给（Yoyo Control 不存密码）。一次调用
做完整个流程：

1. `IOConsoleLocked` 不是真：`{ ok: true, unlocked: true, already: true }`，**一个字都不输**。
2. 唤醒显示器（`IOPMAssertionDeclareUserActivity`，等同 `caffeinate -u`），等它亮（≤ 3 s；没亮：`display-asleep`，一个字都没输）。
   显示器黑着时输的键会被锁屏吞掉（实测），还算一次输错。刚醒来的再等 0.5 s。
   然后**再读一次 `IOConsoleLocked`**。辅助功能看得到 loginwindow 的焦点在密码框上（`AXSecureTextField`）就**马上输**，不点不等
   （2026-12-18 一次解锁 2.35 s：密码框 0.17 s 时就在，点了反而让它消失约 1 s、再等满 1.3 s；改后约 1 s）。不在，仍是锁屏才在锁屏的
   时钟处（主显示器水平居中、从上往下 35%）点一下左键：锁屏放久了会进入空闲（macOS 27：时钟、头像、密码框都藏起来，只剩墙纸，
   显示器是亮的），声明用户活动和挪指针都叫不回来，输的字就落空（实测：`timeout`、失败计数不动）；点一下约 1.2 s 内密码框就回来了。
   点完要**看到密码框先没了、再回来**才输（辅助功能可能慢一拍，点完那一眼还看见旧的），最多等 1.3 s；看不到（读不出）就等满 1.3 s。
   此刻已经解开就不点（点下去会落在某个 App 上），回 `already`。每次解锁记一行 `console: unlock: field …`（各时刻焦点是什么）。
3. 一个字一个字地输，**每个字之前都再读一次 `IOConsoleLocked`**：途中被别的方式解开了（有人在 Mac 前、Touch ID、Apple Watch）就立刻停，
   不按回车，回 `{ ok: true, unlocked: true, already: true }`——剩下的密码不会打进某个 App 的输入框。
4. 回车，等解开（≤ 5 s）：`{ ok: true, unlocked: true }`。
5. 没解开：`{ ok: false, unlocked: false, reason }`。`wrong-password`：账号的失败登录计数（`accountPolicyData` 的 `failedLoginCount` /
   `failedLoginTimestamp`，输错后约 0.5 s 就变）动了，或者读不到这个计数（读不到时按输错报，让调用方停手）；`timeout`：计数读得到、没动，5 s 内也没解开。

- **不重试**：输错几次后 macOS 会加延迟甚至停用账号。`wrong-password` 之后调用方应当停用自己的自动解锁，直到用户换了密码。
- 密码只在服务自己的缓冲区里（不经 Foundation 的 JSON），用完清零；请求体和密码都不进日志。日志只有
  `console: unlocked in 2.1 s` / `console: unlock: wrong password …` 这样的行。
- 发出的按键是服务进程自己的事件，不算「别处来的输入」。
- 状态码：body 不是带 `password` 字符串的 JSON 对象、空、超过 1024 个 UTF-16 单元、含控制字符：400；需要输入而没有辅助功能权限：403；
  其余结果都是 200 + 上面的形状。`reason` 是开放集合：`wrong-password`、`timeout`、`display-asleep`、`not-console`。

**锁屏** `POST /console/lock`（无 body）→ `{ ok, locked, already?, reason? }`：已经锁着 `{ ok: true, locked: true, already: true }`；否则调
`SACLockScreenImmediate`（私有的 login.framework，菜单栏「锁定屏幕」用的那个；不需要权限），1 s 内没锁上（或没有这个函数）再按
Ctrl+Cmd+Q（要辅助功能权限）。显示器保持亮着。等锁上（≤ 3 s）：`{ ok: true, locked: true }`；否则 `{ ok: false, locked: false, reason }`，
`reason`：`timeout`、`not-console`、`no-permission`（没有那个函数，也没有辅助功能权限按快捷键）。

两条成功后 `/status` 的 `console` 和 `/events` 的状态行立即反映结果（不等控制台监视那 1.5 s 的稳定时间，`docs/PROTOCOL.md`「连接状态」）。

### Windows（yoyo-windows 0.13.0 起）

同样的两个接口、同样的请求和回答，在 Windows 服务端的令牌端口上（`Authorization: Bearer <令牌>`；配对的手机经 Link 来是 404）。Linux 没有（404）。

- **锁屏**：在这个用户的会话里跑 `rundll32 user32.dll,LockWorkStation`，等会话锁上（≤ 3 s）。`reason`：`timeout`、`failed`。
- **解锁**：要安全桌面的代理（`docs/BROKER.md`）：只有它起的输入辅助程序（SYSTEM，在这个会话里）够得着登录界面。没有它（没装、没授权、
  没准备好）：`{ ok: false, unlocked: false, reason: "no-secure-desktop" }`，一个字都不输。有它时，服务起一个那样的输入辅助程序，
  把密码按 UTF-16 单元写进它的 stdin（`windows/wininput.c` 的 `unlock`；不进 argv、不进日志），它这样做：
  1. 会话没锁：`already`，一个字都不输。
  2. 挪一下指针（相对移动 1 像素再回来：叫醒睡着的显示器，什么也点不到），等 0.6 s。进不了此刻的输入桌面或会话不锁着了：
     解开了就 `already`，否则 `no-secure-desktop`。（Windows 10 / 11 的锁屏和它的 PIN 框就在会话的 `Default` 桌面上，锁着时用户的程序
     拿不到键盘；`Winlogon` 桌面是 UAC 和 Ctrl+Alt+Del 的。用户自己的输入进不了锁屏的 PIN 框，只有代理起的 SYSTEM 辅助程序能。）
  3. 按一下 Ctrl（不打字的键）让锁屏的「幕布」（时钟）让开、露出 PIN / 密码框，等 1.3 s。
  4. 一个单元一个单元地输，**每个之前都再看一次**会话还锁着：解开了就立刻停（`already`；进不了输入桌面了是 `interrupted`），
     剩下的不会打进解开后桌面上的哪个窗口。数字用数字键（PIN 框认它），别的字符按 Unicode 打。
  5. PIN 输完会自己登录：全是数字时等 3 s 看它解没解开（太早按回车会落到解开后的桌面上），否则等 0.4 s；仍在登录界面才按回车，再等 ≤ 6 s。
  6. 解开了：`{ ok: true, unlocked: true }`；没解开：`wrong-password`——Windows 不给程序读失败的原因，按输错报，让调用方停手（PIN 输错几次会被锁住）。
- 一次只跑一个；不重试。请求体照 Mac 的规矩查（`password` 是 1…1024 个 UTF-16 单元、没有控制字符，否则 400）。密码在 Node 里是一个
  JS 字符串（清不掉，只活在这一个请求里），在辅助程序里用完清零。成功后 `console.locked` 立即是 false。

## 别处来的输入：`input-elsewhere`

服务在跑、有辅助功能权限时，它看着这台 Mac 上所有的键盘 / 鼠标 / 触控板输入（按键、修饰键、各个键的按下 / 抬起 / 拖动、
指针移动、滚动；一个只放行不改的事件 tap，不要「输入监控」权限）。**不是它自己发出的**（经 `POST /input` 发的都不算，不论来自
手机还是本机使用方）就是「别处来的输入」：

- `source: "hardware"`：没有发出它的进程，是 HID 系统来的：有人在用物理键盘、鼠标、触控板（虚拟 HID 驱动也算这一类）。
- `source: "process"`：别的进程发的事件（`pid`；是 App 的话还有 `app` 名字和 `bundleId`）：远程桌面工具、别的自动化程序等。

通知方式：

- `/events` 一行 `{"type":"input-elsewhere","at":<1970 年起的 ms>,"source":…,"pid"?:…,"app"?:…,"bundleId"?:…}`：一段输入的
  第一下立即发，持续时至多每秒一行。
- `/status` 的 `inputElsewhere`：最近一次（`{ at, source, pid?, app?, bundleId? }`），没有过为 `null`。
- `/status.features.inputElsewhere`：此刻在看（`true`）；没有辅助功能权限时 `false`（每 3 s 重试，授权后自己开始）。

对本机使用方，Yoyo Control 不因此做任何事（`/automation` 照旧），怎么用由使用方决定；手机的输入则会自己让开
（`REMOTE.md`「别处有人在用」：最近 2 s 有别处来的输入时回 409 `input-elsewhere`）。典型用法：自动化程序替用户操作时，看到最近几秒有
`input-elsewhere` 就先停手（有人在用这台 Mac），安静几秒后再继续，或者去问用户。用 `YoyoServer` 库搭自己服务的 App 可以用
`ServiceHost.Options.watchInputElsewhere = false` 关掉它。

## 不让别人看到的 App：`hide=`

给自动化看的画面（`GET /frame?visible=`）和单个窗口（`/app/screenshot`、`/app/ax`）里，Yoyo Control 自己的窗口永远不出现。
使用方要把自己的 App 也藏起来（免得自动化看到、点到它），在请求上带 `hide=<bundleId,…>`：

- 逗号分隔的 bundle id，不分大小写；结尾的 `*` 匹配前缀（`com.example.mine*`）。最多 64 个；不像 bundle id 的条目 → 400。
- `/frame`：从 `visible=` 里去掉被藏的 App（`hide` 优先）；遮盖模式下被藏的 App 的色块不写名字。没有 `visible=` 的 `/frame`
  是原样的整屏画面，`hide=` 不起作用。
- `/app/screenshot`、`/app/ax`：被藏的 App 的窗口 → 403。
- `/windows`、`/hit`、`/app/windows`、`/stream` 不看 `hide=`：前三个只给元数据，使用方自己过滤；`/stream` 是给人看的画面。

## 系统浮层：通知横幅这一类

有些系统进程把自己的界面画在一个盖满整块屏幕、大部分透明的窗口里，层级在 App 之上（macOS 27：通知中心的横幅和面板在
一个 level 21 的全屏窗口里；程序坞、WindowManager、控制中心也各有一个什么都不画的）。窗口列表只知道整个窗口，所以：

- `/windows`、`/hit`、`/frame?visible=` 的遮盖、`/app/windows`：这种窗口只按辅助功能里看得到的部分算（`mac/README.md`
  `/windows` 一行）——画着横幅的地方是通知中心的，旁边透明的地方还是下面那个 App 的；什么都没画（或没有辅助功能权限）就当它不存在。
- `/hit`：最上面是浮层（弹出框、浮动面板、横幅）时，再问一次系统自己的命中测试（`AXUIElementCopyElementAtPosition`），
  浮层在那一点透明就往下找；不会越过普通窗口、菜单栏和锁屏。
- `/app/screenshot`、`/app/ax`：这种窗口只给画着东西的那一块（图和元素坐标都相对这一块）；什么都没画 → 409。
- 应用的 `englishName`（与本地化的 `name` 不同时才有，如 en-CA 的 "Notification Centre" / "Notification Center"）：
  使用方按英文名找 App 时用。

## 菜单栏：`/hit` 按区域算主人

macOS 27 的整条菜单栏（App 菜单和所有状态图标）在窗口列表里只是 Window Server 的一个 main-menu 层窗口（全屏 App 在刘海屏上
顶部那条黑边、移上去才露出菜单栏的地方也是它），状态图标没有各自的窗口，所以 `/hit` 在菜单栏里问辅助功能（`mac/Sources/YoyoServer/MenuBar.swift`）：

- 状态图标 → 持有它的 App：先看每个 App 自己的 `AXExtrasMenuBar`（macOS 27 的时钟 / Wi-Fi / 控制中心按钮 / 正在播放 /
  用户切换是 `com.apple.MenuBarAgent`，旧系统是 `com.apple.controlcenter` / `com.apple.systemuiserver`，输入法菜单
  `com.apple.TextInputMenuAgent`，第三方 App 的是它们自己的），
  再看系统命中测试找到的菜单项；`menuBar: "statusItem"`。
- 苹果菜单（每个 App 菜单栏的第一项）→ 固定的 `{ bundleId: "com.apple.AppleMenu", name: "Apple menu" }`（pid 是画它的前台 App）：
  里面是重启、关机、退出登录、强制退出、系统设置这些系统的命令，不是前台 App 的；`menuBar: "appleMenu"`。
- App 的菜单标题 → 那个 App（前台 App：操作它的菜单就是操作它）；`menuBar: "appMenu"`。
- 菜单栏其余地方（菜单和图标之间、刘海、全屏时隐藏菜单栏的那条）→ 前台 App（移上去露出的是它的菜单）；`menuBar: "bar"`。
- 菜单栏里从不答 Finder（除非前台 App 就是 Finder）；Finder 只是真正桌面的主人。控制中心、SystemUIServer 也不再算 Finder 的
  （`/windows` 里是各自的 App，控制中心面板要授权控制中心）。
- 没有辅助功能（或会话切到后台，-25204）、或有 App 没及时回答而那一点可能是它的图标：`app: null`（不知道是谁的）。
  「可能是」= 这条菜单栏上已知最左边的状态图标左边 40 pt 往右（图标从右往左挨着排，没回答的 App 的图标只会在这一段）；
  一个图标都不知道时整条都算。菜单和图标之间的空白照样是前台 App 的。macOS 27 上时钟、Wi-Fi、控制中心、正在播放、
  快速用户切换这些在 `com.apple.MenuBarAgent` 的 `AXExtrasMenuBar` 里，答的就是它。
  旧 macOS 上 App 自己的状态图标窗口（status 层、属主是那个 App）不用辅助功能也认得。
- 画面：苹果自己的菜单栏窗口总是在；别的 App 在菜单栏层的窗口（旧 macOS 的状态图标）只在它可见时出现，遮盖模式下盖住。
  macOS 27 上别的 App 的图标画在 Window Server 那一个窗口里，ScreenCaptureKit 没法单独去掉，所以还看得见。

## Link 的主人：`/link/*`（主人模式）

用 `YoyoServer` 搭自己服务的程序可以开 uu Link 的监听（`LINK.md`「服务端：Mac」，`ServiceHost.Options.link` /
`ScreenService(link:)`）并选**主人模式**（`LinkOptions(authority: true, keyDirectory: …)`）：谁能开 Link 会话、谁能控制屏幕，
由本机的一个程序（主人）决定，Yoyo Control 只问、只照办；凭据和身份对它是不透明的。只在 unix socket 上（远程一律 404），
不是主人模式的服务也是 404。

- `GET /link/authority`：主人的通道，NDJSON，一直开着；同时只能有一个（第二个 409）。发给主人的行：
  - `{"type":"auth","id","credential","device":{"id","name"},"source"}`：有手机的 `hello`（`credential` 原样，`device` 是手机自报的，
    `source` 是来源地址或 `relay <url>`）。
  - `{"type":"control","id","device":{"id","name"},"want":"take"|"release"}`：会话要 / 放控制权（`device` 是主人给的身份）。
  - `{"type":"session","event":"opened"|"closed","device"}`。
  - `{"type":"activity","device"}`：这台设备的输入进来了（每台每秒至多一行）。
- `POST /link/authority/answer`：`{"id","ok":true,"principal":{"device":{"id","name"},…}}` 放行（`principal` 原样进 `welcome`，
  之后按 `principal.device` 认人）或 `{"id","ok":false,"code":"unauthorized"|"rate-limited"|"busy","message"?}` 拒绝 → `{ ok: true }`；
  不认识（或已超时）的 `id` 404，body 不对 400。3 s 没回答 = `busy`。
- `POST /link/control`：`{"holder":{"id","name"}|null}` → `{ ok: true, holder }`：现在谁能发输入。别人的输入被拒（`input.rejected`
  `controlled-elsewhere`，没人持有时 `no-control`）；每次变化发给所有会话（`control`，`granted` 按各自的设备算）。会话的
  `control.take` 只是告诉主人，由主人决定改不改。
- 主人断开：新的会话被拒（`busy`），已有的会话照常；持有者变成 `null`。没有主人连着时同样 `busy`。
- 主人模式下 Link 来的输入在路由看来是本机 socket 的输入（主人已经决定过），远程手机的控制权（`POST /control`）照旧有效：
  有手机拿着时它们也会 409。

## 浏览器的 Link：`POST /link/rtc`

uu Link 的 WebRTC 那一路（`LINK.md`「WebRTC」）：浏览器拨不了 QUIC，它把 WebRTC 的 offer 经某条路交给 Mac，拿回签过名的 answer。
本机程序替自己的客户端转交 offer 时用这个（主人模式也行：之后 `hello` 照样问主人）。只在 unix socket 上（远程 404）。

- 请求体 = 浏览器的 offer JSON（`{"v":1,"offer":"<SDP>","device":{"id","name"}}`，≤ 64 KiB），回答 200 = answer JSON
  （`{"v":1,"answer","fingerprint","binding","sig"}`），原样交回浏览器；会话之后在 WebRTC 上自己连、`hello`。
- 404：Link 没在跑，或 WebRTC 关着（`LinkOptions.rtc`）；400：offer 不对；429：来源被守卫冷却；503：会话满了
  （没认证的连接满了不拒新来的，请走最老的，见 LINK.md「守卫」）；504：15 s 没答。错误体是 `{ error }`。
- `/status.link.rtc = { port, direct? }`：WebRTC 的 UDP 端口（默认 Link 端口 + 1，即 47821）和路由器给它的映射（有时）。
- 选项（`LinkOptions`）：`rtc`（默认开）、`rtcPort`（nil = Link 端口 + 1）、`stunServers`（默认空）；环境变量 `YOYO_LINK_RTC_PORT`
  （`off` 关掉）、`YOYO_LINK_STUN`（逗号分隔的 `host:port`，`off` 或不设 = 没有）。没有 STUN、路由器也不给映射时，答复里只有内网地址：
  别的网络里的浏览器连不到，经 TURN 也不行（中继不往私有地址发）。

## 外部显示器（嵌入方自己的画面）

用 `YoyoServer` 库搭自己服务的程序，可以再提供不属于 WindowServer 的显示器：它手上有画面的任何东西（一台设备或虚拟机的帧缓冲、
自己画的画布）。接口在库里（`ExternalDisplay` / `ExternalDisplays`，`mac/README.md`「External displays」），线上和别的显示器一样：

- `/status` 的 `displays` 里排在 WindowServer 的后面：`main: false`，`kind` 和 `name` 是嵌入方给的（`kind` 是开放集合）。有了第一张画面才列出来。
- `GET /stream?display=<id>`、Link 会话的 `video.open`：同一个视频循环（编码、`maxWidth`、`fps`、确认、Link 的码率和补救）。
  画面不超过它自己的大小；`status=1` 只有一个状态分段：`ready`、`console: null`。
- `GET /frame?display=<id>`：当前画面的 JPEG（不收 `visible=` / `crop=`，400）。
- 不需要屏幕录制权限，也不需要图形登录会话。没有输入、指针、窗口、焦点、锁屏：`/input`、`/focus`、`/windows`、`/hit` 带它的 id 是
  404 `unknown display`。

Linux / Windows 版没有这个能力。

## 语音线路：`GET /voice-line`

本机程序要在另一个 App 的语音通话里说话、听对方（聊天 App 的语音通话、浏览器里的会议、网页上的语音助手）：听**这一个 App** 放出的
声音，把合成的语音放进**一个它录的麦克风**，让远程看画面的人也听得见这个语音，并且知道这个 App 什么时候开始 / 停止录麦克风
（= 电话接起 / 挂断）。一条连接就是一条线路。只在本机 socket 上（配对的手机经 Link 来是 404）。Mac 版，macOS 14.2 起（process tap）；
Windows 和 Linux 服务端做同一套线路（下面「Windows 上怎么做的」「Linux 上怎么做的」）。

**打开**：`GET /voice-line?app=<bundle id>&mic=1&hear=16000`，带 `Connection: Upgrade`、`Upgrade: yoyo-voice-line` →
`101 Switching Protocols`，之后这条连接上两个方向都是帧：`[u8 类型][u32 大端长度][载荷]`。哪一边关连接，线路就结束。

- `app=`（可选）：要听的 App 的 bundle id（不分大小写）；没有它就不听、也不报录音状态。`pid=<n>`（代替 `app=`）：一个不是 App 的
  进程（命令行程序、测试用），它和它的子进程 / 助手进程同样算。
- `mic=1`：占用语音麦克风。线路开着时系统的**默认输入**就是它，关掉时放回原来的（见下）。同一时间只能有一条 `mic=1` 的线路；
  没有 `mic` 的线路（只发类型 3）可以有多条。
- `hear=`：上行 PCM 的采样率，8000–48000、50 的倍数（20 ms 一帧是整数个采样），默认 16000。
- 升级之前的错误（JSON `{ error }`）：400 参数不对；426 没带升级头；404 没有这个 App / 进程（或经 Link 来）；409 麦克风已被另一条
  线路占着；503 没有语音麦克风（`mic=1` 时）/ 没有 process tap（macOS 14.2 之前）/ 默认输入切不过去。

**帧**：

| 类型 | 方向 | 内容 |
| --- | --- | --- |
| 1 | 双向 | JSON（UTF-8，一帧一个对象，`t` 说是什么） |
| 2 | 下行 | PCM s16le 单声道：要说的话。放进语音麦克风（`mic=1` 时），**同时**混进 `/audio` 看画面的人听到的声音 |
| 2 | 上行 | PCM s16le 单声道（只在有 `app=` / `pid=` 时）：这个 App 放出的声音，`hear` Hz，每帧 20 ms，实时；它什么都不放时补静音帧 |
| 3 | 下行 | PCM s16le 单声道：只混进 `/audio` 看画面的人听到的声音，不进麦克风（声音不在这台电脑上放的电话：对方的声音） |

不认识的类型、不认识的 `t` 跳过（新版本的客户端）。下行 JSON：

- `{"t":"rate","hz":24000}`：之后的下行 PCM（类型 2 和 3）的采样率，8000–48000；还没发过时按 **16000**。不在范围内 → `error`，线路照常。
- `{"t":"mark","id":N}`：在它之前发的**每个采样**都已经放进麦克风 / 看画面的人的混音里时，回 `{"t":"marked","id":N}`（`id` 是数字或
  字符串，原样回）。按发来的顺序回。
- `{"t":"clear"}`：丢掉排着队、还没放出去的采样（麦克风驱动里提前放好的那 20 ms 也丢）。之前发的 `mark` 随即都回 `marked`（它们前面的
  采样不会再放了）。

上行 JSON：

- `{"t":"ready","app":{"id":"<bundle id>","pids":[…]}|null,"mic":{"device":"<名字>","uid":"…","fed":true}|null}`：线路开好了（升级后的第一帧）。
  `app.pids`：这个 App 正在运行的进程；`mic.fed`：语音是交给驱动的（`true`，见下），`false` 是放进一个回环设备的（`YOYO_VOICE_MIC` 指定的
  BlackHole 之类：用苹果语音处理的 App 会把它当回声消掉）。
- `{"t":"recording","on":bool,"device":"<名字>"|null,"ours":bool}`：开线路时一次，之后每次变化（至多 0.5 s 看一次）。`on`：这个 App 的任何
  一个进程正在录输入（`kAudioProcessPropertyIsRunningInput`）；`device`：它录的输入设备（语音处理的私有 aggregate 里面那个真正的输入；
  没在录时 `null`）；`ours`：那就是语音麦克风。App 往往在电话接通时才打开麦克风、挂断时关掉；`on` 但不是 `ours`：它录的是别的麦克风
  （在线路打开之前就开了麦克风的 App 可能一直用旧的），对方听不到。
- `{"t":"marked","id":N}`；`{"t":"gone"}`：这个 App 一个进程都没有了（退出了；线路不关，App 再启动又会听它，再退出再发一次）；
  `{"t":"error","error":"…"}`：线路照常（听不到 App：tap 建不出来；下行 JSON 不对）。帧长超过 4 MiB 时发完 `error` 关线路。

**Mac 上怎么做的**（`mac/Sources/YoyoServer/VoiceLine*.swift`）：

- **听**：这个 App 的音频客户端的 Core Audio process tap——它的进程、子进程、它负责的助手进程（浏览器的音频服务、WebKit 的 GPU 进程：
  `responsibility_get_pid_responsible_for_pid`）——每 0.5 s 重新找一次（通话中才起来的助手半秒内跟上）。`CATapDescription` 混成立体声、
  不静音，放进只有它的私有 aggregate（同 `/audio`，同一个「录制系统声音」授权），再混成单声道、降到 `hear`。macOS 只在有声音时跑 tap 的
  IO，其间按主机时钟补静音（比墙钟晚 25 ms，同 `/audio`）：上行永远是每秒 50 帧，对方的引擎不会停钟。
- **录音状态**：同一批进程的 `kAudioProcessPropertyIsRunningInput`、`kAudioProcessPropertyDevices`（输入方向）。
- **说**：下行 PCM 先换成 48 kHz 排队，按主机时钟每 10 ms 取到期的那么多（客户端发得比实时快也只按实时放；队列空了之后，下一个采样到来时
  重新起钟）。取出来的 10 ms 交给麦克风驱动，同时推进看画面的人的混音。
- **语音麦克风 = 驱动**：`mac/YoyoMic`（「Yoyo Mic」，一个只有输入的 AudioServerPlugIn，单声道 Float32 48 kHz，`mac/YoyoMic/README.md`）。
  不用 BlackHole 这类回环设备：用苹果语音处理（VoiceProcessingIO：多数聊天 App 的通话、FaceTime）的 App 把这台 Mac 正在放的**所有**声音
  当回声消掉，所以靠「放出来」进麦克风的声音永远到不了对方（实测 2026-11-12：同一段语音直接读 0.6–0.8，经语音处理 0.0001–0.0002）。
  语音从不播放：服务把采样作为设备的自定义属性 `'nvpc'`（CFData，单声道 Float32 48 kHz，每次 10 ms）交给驱动，驱动把它们放在自己时钟前
  20 ms 处，录它的每个 App 在同样的采样时刻读到同样的采样（经语音处理读到 0.45–0.74，真实通话里对方立刻听到）。`'nvcl'` 清空（`clear`、
  线路结束），`'nvfl'` 读出提前放了多少帧。服务认的是这个协议，不是驱动的名字：`YOYO_VOICE_MIC=<设备 UID>` 指定另一个设备（有 `'nvpc'`
  就照样喂；没有而它有输出，就是回环设备，播放进去，`fed: false`），不设时找 Yoyo Mic（UID `ca.sarria.yoyocontrol.mic.device`）。
- **默认输入**：`mic=1` 的线路打开时，原来的默认输入先记进服务状态目录（socket 所在目录）的 `voice-line-input.json`
  （`{ previous, mic }`），再把默认输入换成语音麦克风；线路关掉、服务退出（SIGTERM、`cleanupAndExit`）时放回去；服务崩了，下次启动时
  放回去。只在默认输入**仍是**语音麦克风时才放回（中途有人选了别的输入就不动）；原来的设备不在了（耳机拔了）就放回内建麦克风。默认输入
  本来就是语音麦克风时什么都不记、不放。两个服务进程（Yoyo Control 的和另一个嵌入了 YoyoServer 的 App 的）各管各的，不互相知道。
- **看画面的人听到**：全局 tap 排除了服务自己，所以语音不靠播放：`/audio` 的编码线程在编码前把每条线路的声音加进 PCM（`VoiceMixBus`：
  每个来源一个按采集采样率的短队列，攒够 40 ms 才开始放、放空就停，最多留 250 ms，多了丢最早的：两个时钟会慢慢错开）。时间模型不变
  （`X-Audio-Time` 还是 tap 的），语音落在混进去那一刻的包里，比它送进麦克风晚约 40–60 ms。没有 `/audio` 客户端（也没有 Link 会话听声音）时
  直接丢掉。看门狗看的电平只算 tap 的，不算混进去的。
- **Core Audio 重启**：线路一律结束（tap 和麦克风的设备号都没了），客户端重开；`ServiceHost` 本来就会以 75 退出。
- `/status.features`：`voiceLine`（能听 App：有 process tap）、`voiceMic`（语音麦克风在：`mic=1` 能用）。

**Windows 上怎么做的**（`windows/winvoice.c` → `yoyo-winvoice.exe`、`linux/voiceline.mjs`）：同样的请求、帧和消息，在 Windows 服务端的令牌端口上
（`Authorization: Bearer <令牌>`；配对的手机经 Link 来是 404，那里没有升级）。`app=` 是程序名（带不带 `.exe`、不分大小写）或可执行文件的
文件说明（「Google Chrome」），`ready.app.id` 是程序名（不带 `.exe`，同 `/windows` 的 App 身份），`pids` 是 App 的根进程（父进程不是它的那些）。

- **谁做**：每条带 `app=` / `pid=` 或 `mic=1` 的线路一个 `yoyo-winvoice.exe`，它的 stdin / stdout 就是这条线路的帧，服务转发（`mark` 换成它
  自己的编号，回来时换回客户端的 `id`）；它先说 `ready` 或 `error`，服务这才回 101 或那个状态（10 s 不说话：503）。三样都不带的线路没有辅助程序：
  只往 `/audio` 里混，`mark` 按它的声音送出去的时刻回。连接一断它的 stdin 就关了，它收尾退出（3 s 不退就杀掉）；`mic=1` 的 409 一直到它退出。
- **听**：WASAPI 的进程回环（Windows build 20348 起；更早的 503），App 的每个根进程连同子进程，每秒重找一次。**进程回环听不到通信类的流**
  （`AudioCategory_Communications`：按进程、按「全部」都没有，实测），通话 App 的声音多半是这种，所以另听「房间」：默认的通信播放设备的端点回环，
  在 App 自己的流静了 1.5 s 时送它（连同那台设备上别的声音）。从不听虚拟线缆的扬声器那一端（装 VB-CABLE 会让它成为默认的通信播放设备，听它就是
  线路自己的声音：回声）：那时房间是默认播放设备，它也是线缆就没有房间。按墙钟每 20 ms 一帧，静音补齐。
- **录音状态**：App 的进程（根和子进程）里有一个在任何录音设备上有活动的采集会话，每 0.5 s 看一次；`ours`：录的是线缆的录音端。
- **说**：Windows 不装签名的内核驱动就做不出录音设备，语音放进 **VB-CABLE**（「CABLE Input」，App 录的是「CABLE Output」）：电脑的主人自己从
  vb-audio.com 装（捐赠软件、已签名；它的许可不允许打进别人的安装包，发布包不带它）。没有线缆：`mic=1` 503。放进去的是通信类的流、不让系统压低
  （ducking）。`ready.mic`：`device` 是线缆录音端的名字、`uid` 是它的端点 id、`fed: true`；Windows 的回声消除只拿通话的扬声器作参考，放进线缆的
  声音不会被当回声。`mark` 按线缆真正放完的时刻回。`YOYO_VOICE_MIC` / `YOYO_VOICE_SPEAKER`（名字的一部分）换别的虚拟线缆。
- **默认输入**：线路开着时默认录音设备（三个角色）是线缆的录音端（未公开的 `IPolicyConfig`），原来的先记进状态目录（`--remote` 的目录，没有时
  是令牌文件的目录）的 `voice-line-input.txt`；关线路时还原，线路死了没还原的，下一条 `mic=1` 线路开始时、服务启动时还原。
- **看画面的人听到**：每条线路的类型 2、3 按它的 `rate` 重采样到 48 kHz、相加，比实时提前 60 ms 交给声音辅助程序（`yoyo-winaudio.exe` 的
  stdin：`'M'` 记录，48 kHz 单声道 s16le），它加进下一包的两个声道再编码，最多排 300 ms。没有 `/audio` 客户端时丢掉。`clear` 清掉排着的类型 2，
  不动类型 3。
- `/status.features`：`voiceLine`（能听 App：build 20348 起）、`voiceMic`（有线缆），来自 `yoyo-winvoice.exe --probe`（成功记 60 s，失败 10 s）。
- **注意**：装 VB-CABLE 也会让它成为默认的播放设备：那时 `/audio` 录的就是线缆，看画面的人会听到两遍。装完在「声音」设置里把播放设备改回
  扬声器 / 耳机（录音设备线路自己会管）。手动查看：`yoyo-winvoice.exe --list`（设备、默认、线缆、进程回环、有没有没还原的状态文件）、`--restore`、
  `--tone`（往线缆里放 5 s 的 440 Hz）、`--record`（线缆录音端的峰值）。
- **实测**（Windows 11 build 26300，2026-12-19，服务从 ssh 的会话里起，测试用的 App 是一个放提示音的进程加一个录线缆的进程）：`ready` 0.2 s 内到；
  App 0.03 的声音上行是 0.0299（App 的流还没找到的那 1 s 里房间给的是 0.0137：房间在系统音量之后）；线缆录音端听到线路 0.3 的声音是 0.2685
  （VB-CABLE 自己低约 1 dB），2 s 声音的 `mark` 在 2.01–2.02 s 后回；`clear` 之后线缆和 `/audio` 约 0.1 s 内静下来；`/audio` 解码出来：类型 2 是 0.31、
  类型 3 是 0.30，和电脑自己放的声音叠在一起；录音进程退出时 `recording` off 和 `gone` 同时到；关线路后默认录音设备回到原来那个、状态文件删掉。

**Linux 上怎么做的**（`linux/pa-voice.c` → `yoyo-pa-voice`、`linux/voiceline.mjs`）：同样的请求、帧和消息，在 Linux 服务端的令牌端口上，鉴权、转发、
一条线路一个辅助程序、`mark` 换编号、三样都不带的线路，都同 Windows（同一份 `voiceline.mjs`）。要 PulseAudio（或 PipeWire 的 pulse 兼容层），不要别的：
虚拟麦克风由它自己的模块现做，没有要装的驱动。

- **哪个 App**：`app=` 是窗口的 WM_CLASS（class 或 instance，按 `_NET_WM_PID` 找到进程；最小化、收进托盘的窗口也算）或程序名（进程名、可执行文件、
  `argv[0]` 的文件名，带不带 `.exe` 都行），不分大小写；连同它们的子孙进程。`ready.app.id` 是 WM_CLASS 的 class（同 `/windows` 的 App 身份），没有窗口时是程序名；
  `pids` 是根进程。进程每 0.5 s 重找一次。流按 PulseAudio 记的 `application.process.id` 归到进程（沙盒里进程号不同的，按程序名）。
- **听**：App 的每条播放流单独录（`pa_stream_set_monitor_stream`：那一条流交给 sink 的声音），混成单声道。流留在原来的 sink 上：听得见它的人照样听得见，
  桌面上别的声音不在里面。新的流一出现就接上。
- **说**：`mic=1` 时加载一个 null sink（`yoyo_voice_out`，语音放进去）和一个 remap source（`yoyo_voice_mic`，显示为「Yoyo Voice Microphone」：很多 App 不列 monitor）。
  `ready.mic.uid` 是 `yoyo_voice_mic`，`fed: true`。`mark` 在它前面的采样都交给 PulseAudio 时回（提前至多 40 ms，`clear` 连这 40 ms 一起丢）。
- **App 录的不是它**：App 的录音流在别的设备上——线路打开前就开着的、中途重开时指定了别的设备的——立即移过来（PulseAudio 一报有新流就移，约几十 ms），移好了才报
  `recording`。App 同时录麦克风和某个 monitor（共享电脑的声音）时，monitor 那条不动。移不动（App 不许移，或移了三次都被放回去）就留着，照实报 `ours: false`。
  只给了 `mic=1` 没给 App 时不移，只换默认输入。
- **默认输入**：线路开着时默认 source 是 `yoyo_voice_mic`，原来的记在状态目录的 `voice-line-input.txt`。只在默认**仍是**它时才放回；从指定设备移过来的录音流也移回那个设备。
  PulseAudio 换默认时会把正在录旧默认设备的流一起带走（默认是桌面的 monitor 时，`/audio` 的采集就在上面）：不是这个 App 的，马上移回去。
- **不留东西**：两个模块的参数里都有这条线路的记号（`yoyo.voice.line=<记号>`），辅助程序的 PulseAudio 连接上也有同一个；连接没了的记号就是死掉的线路，只卸它的模块，
  别人的（名字像也好）不碰。线路结束、服务被杀（辅助程序的 stdin 关了）时自己收拾；辅助程序被杀时服务替它收拾；两个都被杀时，下次启动服务或下一条 `mic=1` 线路打开前收拾。
  同一个 PulseAudio 上另一个服务的线路占着麦克风：409。
- **看画面的人听到**：同 Windows，混进声音辅助程序（`yoyo-pa-opus` 的 stdin：`'M'` 记录）。
- **503**：没有 PulseAudio（`features.voiceLine` / `voiceMic` 都是 false）；它不许加载模块；只有 PulseAudio 自己垫底的输出 `auto_null`（别的 sink 一出现它就消失，App 会
  放进我们的 sink，电话就听见自己）——给桌面一个自己的 sink：`pactl load-module module-null-sink sink_name=desktop`。后两种只是 `voiceMic: false`，听照样能用。
  PulseAudio 中途没了：`error`，线路结束。
- **PipeWire**（0.3.65 试过）：都能用，除了 App 自己**指名**录某个 monitor 的流——它答应移，又放回去，于是报 `ours: false`。
- **实测**（`linux/test/pulse/run.sh`，Debian 12 容器、PulseAudio 16.1，2026-12-21）：`ready` 约 10 ms；线路 0.3 的声音在 App 的录音里是 0.30，桌面上别的声音在上下行里都低于
  0.003；3 s 语音的 `mark` 在 3.00 s 后回；App 中途在别的设备上重开录音，约 0.2 s 内新录音里就是语音，`recording` 在约 30 ms 后报。

试用（`mac/README.md`「Manual test」有完整的一段）：

```sh
python3 - <<'PY'
import socket, struct, json
s = socket.socket(socket.AF_UNIX); s.connect("/path/screen.sock")
s.sendall(b"GET /voice-line?app=com.example.chat&hear=16000 HTTP/1.1\r\nConnection: Upgrade\r\nUpgrade: yoyo-voice-line\r\n\r\n")
print(s.recv(4096))   # HTTP/1.1 101 …, then frames: [type][u32 BE length][payload]
PY
```

## 流的媒体类型

`GET /stream` 和 `GET /audio` 的回答是同一种 multipart 分段格式（`PROTOCOL.md`「媒体类型」），只有一套名字：

| 用途 | 名字 |
| --- | --- |
| `/stream` 回答 | `application/vnd.yoyo-control.stream; boundary=frame` |
| `/audio` 回答 | `application/vnd.yoyo-control.audio; boundary=frame` |
| 指针分段 | `application/vnd.yoyo-control.cursor+json` |
| 状态分段 | `application/vnd.yoyo-control.status+json` |

分隔符从回答的 `Content-Type` 读。请求带不带 `Accept` 都一样（2026-11-01 以前不带它会得到旧名字）。

## Linux 版（`linux/`，无头）

上面讲的是 Mac：App、固定 socket、发现顺序。Linux 上的服务端（`linux/README.md`）没有这些：使用方自己把它起起来（解开发布包，
`node server.mjs --host … --port … --token-file …`，或令牌经 stdin），自己管它的生命周期，经 **TCP + `Authorization: Bearer <令牌>`**
连它（不是 unix socket）。之后是同一套接口：

- **是谁**：`/status` 的 `app` 是 `"yoyo-linux"`（只认这个值的回答），`api` 同 Mac，`version` 是发布包的版本；另有 `platform: "linux"`
  与 `features`（此刻能做什么，开放集合；`docs/PROTOCOL.md`「Linux 服务端」）。Mac 版不发 `platform`，`features` 里只有 `inputElsewhere`：使用方要接受缺省。
- **兼容承诺同上**。
- **没有的**：`/console/unlock`、`/console/lock`、`/app/*`、`/focus`、`/control`（都是 404）；不会因为控制权回 409。0.8.0 起有 `/windows`、`/hit`、
  `/frame?visible=&hide=&crop=`（盖住）和 `/automation`（不画边框；App 的身份是 WM_CLASS 的 class，`features.windows` / `features.automation`），
  差别见 `docs/PROTOCOL.md`「Linux 服务端」。
- **浏览器的 Link**：同样的 `POST /link/rtc` 在令牌监听上（Link 在跑时：`--remote` 或主人模式；`--link-rtc-port <端口|off>`，
  默认 Link 端口 + 1；`--link-stun host:port`）。`--advertise` 的地址也在 WebRTC 端口上给出。
- **Windows**（`windows/`，同一个服务）：`app` 是 `"yoyo-windows"`、`platform: "windows"`；`install.ps1 -LocalPort 7380` 让它另听
  `127.0.0.1:7380`，令牌在状态目录的 `token`（那个用户、SYSTEM、管理员能读）。服务跑在登录用户的会话里（会话 0 的程序也能经回环连它）。
- **Link 的主人**：带 `--link on --link-home <目录>`（不带 `--remote`）时，上面「Link 的主人」的三个路由在令牌监听上（同样的行与回答；
  没开时 404）。`/status.link` 多一个 `fingerprint`：签绑定的身份钥匙的指纹，主人连同绑定交给手机。Link 会话的 RPC 只有 `GET /status`。
  使用方按 404 / `features` 关掉对应的功能。
- **令牌**：至少 16 个字符，进程活着时不变（换令牌 = 重起它）。一个回答 401 的服务端 = 令牌不对（被别人以别的令牌重起过）。
