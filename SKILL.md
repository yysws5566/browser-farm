---
name: browser-pool
displayName: 浏览器池 · AI Agent 的唯一浏览器入口
description: 你的 AI Agent 一跑网页任务就满屏弹浏览器、抢焦点没法干活？装它。所有网页任务统一从一个池子起浏览器：一任务一端口一 profile 互不干扰，默认无头后台跑不抢焦点；登录闸门自动认登录页——没登录自动弹窗等你登（扫码/输密码），登完自动收回无头后台，登录态扫码一次永久复用；Agent 自己乱开的浏览器 3 秒强制收纳进池子统一看管（白名单可跳过）；空闲的实例和标签页自动回收不堆积（任务在跑的绝不误杀，等登录中的也不杀）；操作日志默认遮隐私（文本和网址 query 不落明文）；指挥中心面板实时看见它在页面上每一步干了什么，接口防 CSRF。Windows 零依赖（自带 PowerShell + 本机 Chrome/Edge 即可，不需要 Node/Python/Docker）。触发词：起浏览器、开浏览器、浏览器池、多实例浏览器、登录态复用、网页任务要浏览器、抓数要登录、CDP 端口、操作日志、收纳浏览器、浏览器太多、浏览器抢焦点、回收浏览器、无头浏览器、登录安检、要扫码、任务路由、多号隔离、多账号、重任务独占。
version: 1.6.4
---

# BrowserPool 浏览器池：AI Agent 的唯一浏览器入口

定位一句话：**Agent 的所有网页任务都在这里起浏览器、开出来的也全都归这里管**——不抢焦点（默认无头）、不串任务（一任务一端口一 profile）、不堆积（空闲自动回收）、看得见（面板一任务一卡）。

零依赖：Windows 自带 PowerShell 5.1 + 本机已装 Chrome/Edge。不需要 Node / Python / Docker / Playwright。

## 六个核心行为（装完即生效，不用背命令）

1. **入口前置**：Agent 接活先 `farm route <任务名> [网址]`（任务路由，见下节）拿端口，再连 CDP；自己直接管实例用 `farm open <实例> [网址]`。禁止自己 `Start-Process chrome`。
2. **端口唯一映射**：实例名 ↔ 端口按 MD5 派生（9360-9399 段，避开其它工具常用的 9330-9339）——**同名跨机器同端口**，登记后终身绑定；`farm port <名字>` 随时查。撞车/被占会按序后探，以 farm open 输出为准。
3. **强制收纳**：任何 farm 命令都会自动确保收纳守护在跑；Agent 技能自己开的带调试端口的浏览器，3 秒内被纳管（不杀进程、不换 profile、登录态原样），面板立刻能看到。白名单端口跳过：`farm whitelist`。**专机可开 strong**（`farm watch adopt strong`）：非白名单的浏览器出现就强收编转正——kill 自起 → 池子 profile **同端口**重起 → 带回首页，技能侧端口无感；登一次（`farm show` 扫码 → `farm hide`）登录态永久锁进池子。
4. **空闲回收**：实例空闲 30 分钟关进程（profile 和登录态保留）、标签页空闲 15 分钟关（保底留 1 页）。有客户端连接（任务正在驱动浏览器）、近期有操作、或**正在等登录**的不动——不会误杀在跑的任务。参数：`farm recycle [实例分] [tab分]`。
5. **登录闸门**：`farm open` 起完自动做一次登录安检（全自动、零配置）：判到停在登录页 → 自动切有头弹窗等你登（每 3 秒探一次、不反复抢焦点）→ 登录成功自动转回无头收纳。已有登录态（cookie 还有效）不打扰，直接无头跑。
6. **无头为主，登录有路**：默认无头后台跑。要扫码/人工操作时 `farm show <实例>` 切有头（标签页自动还原），登完 `farm hide <实例>` 收回后台。

## 任务路由与多号隔离（farm route）

一句话：**Agent 只报任务名，池子决定开哪台浏览器**——治「高频任务全挤一个实例里互相打架」。

- `farm route <任务名> [网址]` —— **重任务（默认）独占一台**：任务名=实例名，同名再路由直接复用（登录态还在），没有就新开端口+独立 profile。截图连拍、高频点击这类大家伙各起各的，互不抢。走和 open 同一条登录闸门。
- `farm route <任务名> [网址] -Light` —— **轻任务落共用实例**（默认名「共用」，环境变量 `BROWSER_POOL_SHARED` 可改）：一个任务一个 tab，低频杂活不用每件事开一台 Chrome。共用浏览器**不带账号隔离**，跑前会提醒：要登录、多号的活走重任务。
- 位置参数写「轻/重」也认：`farm route X 轻` = `-Light`。
- **多号隔离靠命名约定**：实例名带「平台-账号」——`farm route xhs-主号-巡检`、`farm route xhs-工作号-取数` = 各账号**各自一台浏览器**：独立 profile、独立端口、独立登录态，cookie 永不混；同一个号的所有任务自动落同一台（名字在=浏览器在）。哪个号掉登录只弹哪个号的窗，别的号不受打扰。
- **内存护栏**：新实例起之前查可用内存（门槛默认 1200MB，`farm.json` 的 `minFreeMB` 改）——不够就先拦下不硬塞：交互终端把在跑实例按内存从大到小摆出来，你点名停几个（输序号），停完自动重试；agent 非交互环境不弹问，给 `farm close <名字>` 指引并退码 5。已登记实例复活、登录闸门重开不受拦（续旧活不拦）。open 和 route 都走这条护栏。
- 不做的：共用实例内不做任务级隔离（要隔离就转重任务）；不做账号库/密码托管（登录态归浏览器 profile 管，工具不碰账密）。

## 登录闸门（怎么做到「扫码一次永久复用」）

底线流程：**登录态 → 有头 → 登录成功才收纳 → 无头**。登录没成功就不算收纳。

- `farm open` 起完立刻做一次登录安检，**全自动、零配置**：三个信号自己判——① 页面有可见密码框（最硬）② 网址落在 login / sso / passport / oauth / auth 这类路径且正文很短 ③ 标题/正文出现登录字样且正文很短。
- 未登录：自动关掉无头实例 → 用**同一 profile 以有头重开**（登录态不丢）→ 窗口弹到前台，每 3 秒探一次，提示「请在窗口登录，登完自动继续」。只在首次弹出时抢一次前台，等你登录期间不再反复置顶。
- 登录成功（页面离开登录页）：自动转回无头收纳，任务拿到的就是无头实例；转完还会自检一次，登录态没带过去就退回有头让你登，不会静默死循环。
- **已有登录态（cookie 还有效）不打扰**，直接无头跑——对大多数任务这步只是一次网址判断。
- 等登录期间登记表打 `loginPending=true`（回收见到它绝不杀这个实例），期望模式另存 `loginDesiredHeadless`。超时默认 600 秒（`-LoginTimeout N`，0 = 一直等），超时退出码 3、窗口保持有头等你登；登完 `farm login <名字>` 一次即自动收纳。
- 单独安检 / 登录后收纳：`farm login <名字>`。排障跳过：`farm open ... -NoLoginGate`（本次）或环境变量 `BROWSER_POOL_LOGIN_GATE=0`（全局）。
- 关实例走 CDP 优雅关闭（`Browser.close`），Chrome 自己把 cookie 写进 profile 再退出——强杀会丢登录态，这就是「登一次管很久」的底层保证。

## 操作日志的隐私（默认就是安全档）

- **默认遮罩**：输入/复制的文本只记「[已隐藏 N 字符]」，网址 query（常带 token、订单号）一起遮，不落明文
- **默认只留当天**：当天跑多久记多久、不按行数截断，跨天自动删
- 要看原文须显式确认：`farm log mask off -Yes`（不带 `-Yes` 会被拒，exit 4）；`farm log off` 整个关；`farm log days N` 改保留天数；`farm log purge` 立刻删
- 设置落 `logs\settings.json`；等价环境变量：`BROWSER_POOL_ACTIVITY` / `BROWSER_POOL_ACTIVITY_MASK` / `BROWSER_POOL_LOG_DAYS`

## 30 秒上手

```powershell
cd <本技能目录>

# 起一个实例（返回 CDP 端口，默认无头）
powershell -NoProfile -ExecutionPolicy Bypass -File browser-pool.ps1 farm open 报表后台 https://example.com/

# 在它里面开一个新任务段（面板上一张卡）
powershell -NoProfile -ExecutionPolicy Bypass -File browser-pool.ps1 farm task 报表后台 "月度取数"

# 看日志面板（farm open 也会自动确保面板在跑）
powershell -NoProfile -ExecutionPolicy Bypass -File browser-pool.ps1 panel
```

Agent 侧拿到 `http://127.0.0.1:<端口>` 后用标准 CDP 连接：`GET /json/list` 拿页面，`webSocketDebuggerUrl` 走 WebSocket。

## 接进 Agent（双保险）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -AgentHome "C:\Agent根目录"
```

- 保险一：把「唯一浏览器」铁律幂等写进 Agent 常驻规则（SOUL.md / AGENTS.md 自动识别，四级探测：参数 > 环境变量 AGENT_HOME > `~/.openclaw` > 向上找）
- 保险二：把整个本目录拷进 Agent 的 skill 目录（OpenClaw 系通常 `~/openclaw-skills/`），SKILL.md 触发词已配好

## 命令面

| 命令 | 说明 |
|---|---|
| `farm route <任务名> [网址] [-Light]` | 任务路由（Agent 接活入口）：重任务默认独占实例（任务名=实例名，同名复用登录态，带登录闸门）；`-Light` 落共用实例开自己的 tab |
| `farm open <名字> [网址] [-Headful]` | 起/复用实例，输出端口；自动确保面板与收纳守护在跑；起完自动登录安检 |
| `farm login <名字> [-LoginTimeout 600]` | 单独做一次登录安检：未登录先切有头等人登，登录成功才转无头收纳 |
| `farm list` | 实例总表（端口/模式/内存/标签页/空闲分钟） |
| `farm close <名字>` | 关实例，保留 profile（登录态不丢） |
| `farm show / hide <名字>` | 切有头/无头，**标签页自动还原**（扫码登录用 show，登完 hide） |
| `farm park <名字>` | 有头窗口挪屏幕外（不抢焦点，进程照跑） |
| `farm goto / tabs / tabnew / tabclose` | 导航与标签页 |
| `farm task <名字> [任务名]` | 开新任务段（面板一张卡） |
| `farm alert <名字> <info\|warn\|error> <消息>` | 写告警到 `logs\alerts.jsonl` |
| `farm scan` / `farm adopt <端口> [名字]` | 扫外部浏览器 / 手动强收编（关掉重起进池子 profile，需重登） |
| `farm port <名字>` | 查实例端口（同名跨机器一致的派生映射，9360-9399 段） |
| `farm watch on / off` | 收纳守护总开关（默认开；off 后 farm 命令不再拉起） |
| `farm watch adopt see\|strong\|off` | 收纳模式：see=纳管不杀（默认）/ strong=非白名单一律强收编转正（Agent 专机用）/ off=不收纳 |
| `farm whitelist [端口,...]` | 白名单：这些端口不收纳不收编；`reset` 回默认 9222,9223 |
| `farm recycle [实例分] [tab分]` | 回收参数（默认 30/15；`off` 全关；`sweep` 立即扫一轮） |
| `farm log [on\|off\|mask\|days\|purge\|status]` | 操作日志隐私：默认开·只留当天·文本遮罩；关遮罩必须 `-Yes` |
| `farm limits [N]` / `farm forget <名字>` | 实例数上限 / 移除登记 |
| `farm openapp <入口名>` / `farm apps` | webapps.json 后台入口 |
| `panel [-Port] [-Bg]` / `stop` | 面板 / 停面板 |

## 回收怎么判定「在用」（不误杀的三道保底）

1. 调试端口上有客户端连接（CDP WebSocket 连着 = 任务正在驱动）→ 不动
2. 近期有操作事件（面板每 3 秒采集页面活动）或 `lastUsedAt` 新鲜（每次 open/goto/tabnew/task 都刷新）→ 不动
3. 没时间戳可判 → 保守不动

回收动作：关进程但**永远保留 profile 和登录态**；下次 `farm open` 同名实例直接复活。**自动回收只管池子亲生的实例**（`farm open` 起的）；外部纳管的浏览器只看得见、能手动关，要纳入回收生命周期先 `farm adopt` 转正（关掉重起进池子 profile）。

## 面板 = 指挥中心

`http://127.0.0.1:9410/`（farm open 自动确保服务在跑，**不弹窗**——地址打在 open 的输出里，想看就点）

- 顶部指挥条：**在跑任务数**（大数字发光）、登记实例数、收纳守护在线状态、回收参数、白名单端口数
- **运行中区**：一任务一张发光卡片——任务名、实例、端口、步数、持续时长、最近动作时间，卡内 3 行滚动操作流水，「打开浏览器」一键拉窗口
- **已结束区**：默认收起变暗，展开看每段的步数与尾部流水
- 事件标签：复制/粘贴/选日期/输入/点击/收纳/回收 等全中文

## 数据在哪

默认 `%USERPROFILE%\BrowserPool`（独立于其它浏览器池工具，互不干扰）：

```
farm.json          实例登记表 + 配置（回收参数/白名单/守护开关都在这，改坏了可整份删掉重建）
browser\farm_<名>  各实例的 user-data-dir（登录态在这）
logs\activity.jsonl  操作流水（默认只留当天、跨天自动删；文本与网址 query 默认遮罩）
logs\settings.json   日志隐私开关（farm log 写这里：activityLog / logDays / mask）
logs\watch.log       收纳与回收的执行记录（查「为什么被关」看这里）
logs\alerts.jsonl    告警队列
```

环境变量：`BROWSER_POOL_HOME`（数据目录，旧名 `AGENTBROWSER_HOME` 仍认）、`AGENTBROWSER_PANEL_PORT`（面板端口）、`BROWSER_POOL_LOGIN_GATE=0`（全局关登录闸门）、`BROWSER_POOL_SHARED`（轻任务共用实例的名字，默认「共用」）、`BROWSER_POOL_ACTIVITY / BROWSER_POOL_ACTIVITY_MASK / BROWSER_POOL_LOG_DAYS`（日志隐私）。

## 可选小工具（要 Node ≥22，不装不影响主功能）

- `node scripts/probe-activity.mjs check <端口>`：埋点取证——hook 装没装、队列长度、iframe 列表、当前网址
- `node scripts/probe-activity.mjs selftest <端口>`：合成一次点击，8 秒内应落一条 click（脚本会自动清掉自己写的测试行）
- 用途：面板上某实例「只有打开页面、没有点击」时，先取证再下结论，别凭感觉说埋点坏了

## 坑（实测踩过的）

| 现象 | 原因 / 处理 |
|---|---|
| 日志一直空 | 实例是旧代码起的没埋点（等一次 drain 自动补）；页面在 iframe 里；CDP 连不上（`farm list` 看端口）；先 `farm log status` 看是不是被关了 |
| 面板上某实例只有「打开页面」没有点击 | 别凭感觉说埋点坏了，先取证：`node scripts/probe-activity.mjs check <端口>` 再 `selftest <端口>`；`hook=1`+`queue=0` 是常态（已被 drain 走了），`iframes` 非空才是已知漏记场景 |
| headless 实例关最后一个标签页就整个退出 | Chrome 的行为；任何关页逻辑必须保底留 1 页（回收已内置） |
| 面板整页打不开、接口全超时 | 在 HttpListener 请求线程里跑了长任务；长任务必须丢独立进程 |
| `farm open` 起了无头但我想要有头（要扫码） | `farm show <名字>`：无头切有头，标签页会自动还原；或 `farm login <名字>` 走登录闸门自动切 |
| 登录成功后重开又要登一遍 | 老版本强杀进程丢 cookie：现在关实例走 CDP 优雅关闭（Browser.close 先落盘 cookie 再退）；若还复现，确认跑的是 1.5.0+ |
| 自己日常用的调试浏览器被纳管了 | `farm whitelist <端口>` 加白；默认白名单 9222、9223 |
| 实例被回收了但任务还要用 | 任务侧重新 `farm open` 同名实例即复活（登录态在）；或调大 `farm recycle` 分钟数；等登录中的实例（loginPending）回收会自动跳过 |
| 担心别的网页驱动我的面板（CSRF） | `/api/*` 已校验来源（Host / Sec-Fetch-Site / Origin / Referer 对不上本机一律 403），浏览器跨站请求打不进来；curl、脚本这类无来源头的请求照常可用。面板代码改动后要 `stop` 再 `panel` 重启才生效 |
| 两个会话同时 `farm open` 同一个名字 | 有跨进程锁：后到的等前一个启动完再复用，不会各起一个 Chrome 抢同一 profile；等超 120 秒会明确报「另一个进程正在启动/关闭同名实例」，重试一次即可 |
| 多个高频任务挤一个实例、tab 互相卡 | 用 `farm route`：重任务（默认）各起各的独占实例；只有低频杂活才 `-Light` 落共用 |
| 同平台多个账号登录态串了 | 命名没带账号：实例名用「平台-账号」（xhs-主号-巡检 / xhs-工作号-取数），一号一台浏览器一个 profile |
| 包放在「Program Files」或带空格目录后，面板/子进程秒退 | 已修（所有子进程参数走统一引号处理）；仍复现贴 `logs\panel_auto.log` |
| 数据目录里冒出 `farm.json.bad-<时间戳>` | 登记表被写坏（手改坏/断电）；坏文件留证、自动重建，正在跑的浏览器不受影响 |

## 自检

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File test.ps1
```

会真起无头 Chrome（约 3-4 分钟），覆盖命令面、实例池、端口隔离、标签页、面板接口、任务分段、告警、有头/无头切换保页、强制收纳、白名单、空闲回收，以及：并发 `farm open` 同名只起一个（跨进程锁）、操作日志隐私全套（开关/高危确认/保留期/清空）、网址 query 遮罩、登录闸门（登录页自动切有头→登完自动收纳、密码框判据、超时退出码 3）、导航后埋点仍落盘、含空格中文路径起面板、面板接口防 CSRF（伪造来源 403）、回收豁免等登录中的实例、任务路由（重任务独占/轻任务共用/同名复用/多号隔离）、内存护栏（不够先拦下退码 5、点名停实例腾地方）。

## 许可与免责

- MIT（全文见 `免责声明.md` 附录）
- **使用前必读 `免责声明.md`**：现状提供、不担保、不担责；合规使用（目标网站条款、当地法律）责任完全在用户
- 不提供绕过验证码 / 反爬 / 登录墙的能力
