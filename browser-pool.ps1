<#
  browser-pool.ps1 — Agent 专用浏览器池（BrowserPool 公开线）
  按名字管理浏览器实例：一个实例一个 profile 一个调试端口，登录态长期复用。
  池子版加的三件事：强制收纳（任意 farm 命令自动拉起守护，外部带端口浏览器 3 秒纳管）、
  空闲回收（实例/标签页空闲自动关，有连接或有活动的不杀）、白名单跳过。
  零安装：Windows 自带 PowerShell 5.1 即可，不需要 Node / Python / npm。
  数据目录：%USERPROFILE%\BrowserPool（可用环境变量 BROWSER_POOL_HOME 覆盖，旧变量 AGENTBROWSER_HOME 仍认）
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Cmd = 'help',
    [Parameter(Position = 1)][AllowNull()][object]$Arg1,
    [Parameter(Position = 2)][AllowNull()][object]$Arg2,
    [Parameter(Position = 3)][AllowNull()][object]$Arg3,
    [Parameter(Position = 4, ValueFromRemainingArguments = $true)][string[]]$Rest,
    [switch]$DryRun,
    [switch]$Agent,
    [int]$Port = 0,
    [switch]$Bg,
    [switch]$Headful,
    [switch]$Light,
    [int]$LoginTimeout = 600,
    [switch]$NoLoginGate,
    [int]$Tail = 40,
    [string]$At = '08:30',
    [string]$Days,
    [string]$Desc,
    [string]$From,
    [string]$Source,
    [switch]$Logon,
    [switch]$Alert,
    [switch]$Json,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

$Script:SkillDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$Script:HomeDir = if ($env:BROWSER_POOL_HOME) { $env:BROWSER_POOL_HOME } elseif ($env:AGENTBROWSER_HOME) { $env:AGENTBROWSER_HOME } else { Join-Path $env:USERPROFILE 'BrowserPool' }
$Script:LogDir = Join-Path $Script:HomeDir 'logs'
$Script:DfPath = $PSCommandPath   # HttpListener 请求处理里 $MyInvocation.MyCommand.Path 会是空，统一用这个
$Script:RestArgs = @($Rest)        # 高危命令显式 -Yes 判断用（farm log mask off -Yes）
$Script:YesFlag = [bool]$Yes
$Script:PanelPidFile = Join-Path $Script:HomeDir 'panel.pid'
$Script:PanelPortFile = Join-Path $Script:HomeDir 'panel.port'   # 记「这个数据目录的面板开在哪个端口」，stop 时按端口清孤儿
$Script:PanelPort = 9410
# 面板端口可配置：环境变量 AGENTBROWSER_PANEL_PORT > farm.json 的 panelPort > 9410
if ($env:AGENTBROWSER_PANEL_PORT -match '^\d+$') { $Script:PanelPort = [int]$env:AGENTBROWSER_PANEL_PORT }
try {
    $fjTmp = Join-Path $Script:HomeDir 'farm.json'
    if (Test-Path -LiteralPath $fjTmp) {
        $cfgTmp = [System.IO.File]::ReadAllText($fjTmp, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($cfgTmp.panelPort) { $Script:PanelPort = [int]$cfgTmp.panelPort }
    }
} catch { }
$Script:PidDir = Join-Path $Script:LogDir 'pids'
$Script:BrowserPortBase = 9330
$Script:BrowserPortMax = 9399
$Script:BrowserDir = Join-Path $Script:HomeDir 'browser'
$Script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
# 排障开关：设 BROWSER_POOL_DEBUG_LOG=1 时，闸门/关停/回收的关键节点带时间戳写 logs\debug.log
$Script:DebugOn = ($env:BROWSER_POOL_DEBUG_LOG -eq '1')
function Dbg([string]$m) {
    if (-not $Script:DebugOn) { return }
    try { Add-Content -Path (Join-Path $Script:LogDir 'debug.log') -Value ('[' + (Get-Date).ToString('HH:mm:ss.fff') + '] ' + $m) -Encoding UTF8 } catch { }
}
# HTTP 探活连接的空闲存活压到 0.5 秒（默认 100 秒）：不压的话 keep-alive 残留连接会把空闲实例
# 误判成「有客户端在用」，回收永远不触发；0.5 秒够单次请求用完，也够下一轮回收判定前消散
try { [System.Net.ServicePointManager]::MaxServicePointIdleTime = 500 } catch { }
# 面板轮转 drain 的游标与节流时间：必须初始化（游标不初始化时 $instsA[$null] 每轮抛错被空 catch 吞，
# 轮转 drain 永不执行——面板正常轮询时埋点事件全部不落盘，独立审查揪出）
$Script:DrainCursor = 0
$Script:LastDrainAt = $null

# ---------- 操作日志的隐私开关（回吸自内部线 2026-11-26：可禁用 / 可只记动作不记内容 / 定期清理） ----------
# 优先级：环境变量 > logs\settings.json > 默认（开、只留当天、遮文本）
$Script:LogSettingsFile = Join-Path $Script:LogDir 'settings.json'
$Script:ActivityLog = $true
$Script:LogDays = 1     # 只留「当天第一次运行到结束」这段，跨天不保存（farm log days N 可改）
$Script:ActivityMask = $true   # 默认遮文本与网址 query（只记动作类型 + 字符数）；要看原文用 farm log mask off -Yes
function Import-LogSettings {
    try {
        if (Test-Path -LiteralPath $Script:LogSettingsFile) {
            $s = [System.IO.File]::ReadAllText($Script:LogSettingsFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($s.PSObject.Properties['activityLog']) { $Script:ActivityLog = [bool]$s.activityLog }
            if ($s.PSObject.Properties['logDays'] -and [int]$s.logDays -gt 0) { $Script:LogDays = [int]$s.logDays }
            if ($s.PSObject.Properties['mask']) { $Script:ActivityMask = [bool]$s.mask }
        }
    } catch { }
    if ($env:BROWSER_POOL_ACTIVITY -eq 'off') { $Script:ActivityLog = $false }
    if ($env:BROWSER_POOL_ACTIVITY -eq 'on') { $Script:ActivityLog = $true }
    if ($env:BROWSER_POOL_ACTIVITY_MASK -eq 'on') { $Script:ActivityMask = $true }
    if ($env:BROWSER_POOL_LOG_DAYS -match '^\d+$' -and [int]$env:BROWSER_POOL_LOG_DAYS -gt 0) { $Script:LogDays = [int]$env:BROWSER_POOL_LOG_DAYS }
}
function Save-LogSettings {
    try {
        Ensure-Dir $Script:LogDir
        $o = [ordered]@{ activityLog = [bool]$Script:ActivityLog; logDays = [int]$Script:LogDays; mask = [bool]$Script:ActivityMask }
        [System.IO.File]::WriteAllText($Script:LogSettingsFile, ($o | ConvertTo-Json), $Script:Utf8NoBom)
    } catch { }
}
Import-LogSettings

function Get-MaskedUrl([string]$u) {
    # 网址隐私遮罩的唯一实现（操作日志与告警通道共用）：保留协议+主机+路径，
    # query / fragment 一律换成「[已隐藏 N 字符]」。三种分隔符都要认：
    # 原文的 ?、Chrome 转义后的 %3F（file:// 带查询串实测会转义）、#（OAuth 隐式流的 access_token 就在 # 后）
    if (-not $u) { return $u }
    $sepIdx = $u.IndexOf('?')
    $encIdx = $u.ToLower().IndexOf('%3f')
    $hashIdx = $u.IndexOf('#')
    if ($encIdx -ge 0 -and ($sepIdx -lt 0 -or $encIdx -lt $sepIdx)) { $sepIdx = $encIdx }
    if ($hashIdx -ge 0 -and ($sepIdx -lt 0 -or $hashIdx -lt $sepIdx)) { $sepIdx = $hashIdx }
    if ($sepIdx -ge 0) { return ($u.Substring(0, $sepIdx) + '?[已隐藏 ' + ($u.Length - $sepIdx - 1) + ' 字符]') }
    return $u
}

# ---------- 输出 ----------
function W-Info([string]$m) { Write-Host ("  " + $m) -ForegroundColor DarkGray }
function W-Ok([string]$m) { Write-Host ("  [OK] " + $m) -ForegroundColor Green }
function W-Warn([string]$m) { Write-Host ("  [!!] " + $m) -ForegroundColor Yellow }
function W-Bad([string]$m) { Write-Host ("  [XX] " + $m) -ForegroundColor Red }

function Quote-ProcArg([string]$s) {
    # Start-Process 的 -ArgumentList 数组是按空格拼成一行的，带空格的路径必须自己加引号，
    # 否则把包放到「D:\我的 工具」「C:\Program Files\...」「新建文件夹 (90)」这类目录后，子进程直接起不来
    # （实测：panel -Bg 报「启动后立刻退出」，其实是 -File 后面的路径被拆成了两半）
    if ($null -eq $s) { return '""' }
    if ($s -match '^".*"$') { return $s }          # 已经整体带引号的，别再包一层
    if ($s -match '^[^\s"]*$') { return $s }        # 不含空格：原样
    return ('"' + $s + '"')
}

function Join-ProcArgs($list) {
    $parts = @()
    foreach ($x in @($list)) { $parts += (Quote-ProcArg ([string]$x)) }
    return ($parts -join ' ')
}

function Enter-FarmLock([int]$timeoutMs = 120000) {
    # 同一个数据目录同一时刻只许一个进程做「判定没在跑 → 起浏览器」这段。
    # 实测：3 个进程同时 farm open 同名 → 起来 6 个 Chrome 抢同一 profile/端口，登记只剩 1 行。
    # 用系统级命名 Mutex（按数据目录取 MD5 当名字），跨进程有效；等不到就返回 $null，由调用方报错。
    # 同线程可重入（Windows 互斥体按线程记账，两次 Wait 都立即成功，Release 次数对上即可）——
    # Farm-Start 持锁期间内部再调 Update-FarmFile（自己也加锁）靠的就是这一点。
    try {
        $md5 = [System.Security.Cryptography.MD5]::Create()
        $hash = [System.BitConverter]::ToString($md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(([string]$Script:HomeDir).ToLower()))).Replace('-', '')
        $mtx = New-Object System.Threading.Mutex($false, ('BrowserPool_' + $hash))
        if ($mtx.WaitOne($timeoutMs)) { return $mtx }
        try { $mtx.Dispose() } catch { }
        return $null
    }
    catch { return $null }
}

function Exit-FarmLock($mtx) {
    if ($mtx) {
        try { $mtx.ReleaseMutex() } catch { }
        try { $mtx.Dispose() } catch { }
    }
}
function W-Title([string]$m) { Write-Host ""; Write-Host $m -ForegroundColor Cyan }

# ---------- 基础 ----------
function Ensure-Dir([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}

function Initialize-Store {
    foreach ($d in @($Script:HomeDir, $Script:LogDir, $Script:PidDir, $Script:BrowserDir)) {
        Ensure-Dir $d
    }
}


function Read-JsonFile([string]$path) {
    $txt = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    return ($txt | ConvertFrom-Json)
}

function Write-JsonFile([string]$path, $obj) {
    $json = $obj | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($path, $json, $Script:Utf8NoBom)
}

function Send-Response($stream, [int]$status, [string]$ctype, [string]$content) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($content)
    $reason = switch ($status) { 200 { 'OK' } 400 { 'Bad Request' } 404 { 'Not Found' } default { 'Error' } }
    $head = "HTTP/1.1 $status $reason`r`nContent-Type: $ctype; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`nCache-Control: no-store`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($hb, 0, $hb.Length)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

function Get-PanelHtml {
    $f = Join-Path $Script:SkillDir 'panel.html'
    if (Test-Path -LiteralPath $f) { return [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) }
    return '<h1>panel.html 缺失</h1>'
}

function Test-PanelSameOrigin($hdrs) {
    # 面板接口防 CSRF：任意网页都能向本机 127.0.0.1 发 GET（CORS 只挡读响应，不挡请求发出），
    # 所以凡是来源不是本机面板的 /api/* 一律拒掉：Host、Sec-Fetch-Site、Origin、Referer 四项逐一核。
    $uriOk = {
        param($u)
        try {
            $x = [uri]$u
            $h = $x.Host
            return ($h -eq '127.0.0.1' -or $h -eq 'localhost' -or $h -eq '::1' -or $h -eq '[::1]')
        } catch { return $false }
    }
    $hostHdr = [string]$hdrs['host']
    if ($hostHdr) {
        $hOnly = $hostHdr
        $ci2 = $hOnly.LastIndexOf(':')
        if ($ci2 -gt 0) { $hOnly = $hOnly.Substring(0, $ci2) }
        if ($hOnly -ne '127.0.0.1' -and $hOnly -ne 'localhost' -and $hOnly -ne '[::1]' -and $hOnly -ne '::1') { return $false }
    }
    $site = ([string]$hdrs['sec-fetch-site']).ToLower()
    if ($site -and $site -ne 'same-origin' -and $site -ne 'none') { return $false }
    $origin = [string]$hdrs['origin']
    if ($origin) {
        if ($origin -eq 'null') { return $false }
        return (& $uriOk $origin)
    }
    $referer = [string]$hdrs['referer']
    if ($referer) { return (& $uriOk $referer) }
    return $true   # 无 Origin / Referer（curl、脚本）= 非浏览器跨站请求，放行
}

function Handle-Client($client) {
    $stream = $client.GetStream()
    $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
    $requestLine = $reader.ReadLine()
    if ([string]::IsNullOrWhiteSpace($requestLine)) { return }
    $parts = $requestLine.Split(' ')
    $rawPath = if ($parts.Count -ge 2) { $parts[1] } else { '/' }
    $hdrs = @{}
    while ($true) {
        $line = $reader.ReadLine()
        if ([string]::IsNullOrEmpty($line)) { break }
        $ci = $line.IndexOf(':')
        if ($ci -gt 0) {
            $hn = $line.Substring(0, $ci).Trim().ToLower()
            $hv = $line.Substring($ci + 1).Trim()
            $hdrs[$hn] = $hv
        }
    }
    # 同源校验只拦 /api/*：恶意网页跨站打不进接口；面板首页本身是纯静态 HTML，谁拿都无害
    $pathChk = $rawPath
    $qiChk = $pathChk.IndexOf('?')
    if ($qiChk -ge 0) { $pathChk = $pathChk.Substring(0, $qiChk) }
    if ($pathChk.StartsWith('/api/') -and -not (Test-PanelSameOrigin $hdrs)) {
        Send-Response $stream 403 'application/json' '{"ok":false,"error":"forbidden origin"}'
        return
    }

    $path = $rawPath
    $q = @{}
    $qi = $rawPath.IndexOf('?')
    if ($qi -ge 0) {
        $path = $rawPath.Substring(0, $qi)
        foreach ($kv in $rawPath.Substring($qi + 1).Split('&')) {
            if (-not $kv) { continue }
            $p = $kv.Split('=', 2)
            if ($p.Count -eq 2) {
                $q[[System.Uri]::UnescapeDataString($p[0])] = [System.Uri]::UnescapeDataString($p[1])
            }
        }
    }

    try {
        if ($path -eq '/' -or $path -eq '/index.html') {
            Send-Response $stream 200 'text/html; charset=utf-8' (Get-PanelHtml)
        }
        elseif ($path -eq '/api/health') {
            Send-Response $stream 200 'application/json' '{"ok":true}'
        }
        elseif ($path -eq '/api/heartbeat') {
            # 面板页面每 15 秒打一次；Ensure-Panel 靠它判断窗口是不是已经开着
            try { [System.IO.File]::WriteAllText((Join-Path $Script:HomeDir 'logs\panel_alive.txt'), (Get-Date).ToString('o'), $Script:Utf8NoBom) } catch { }
            Send-Response $stream 200 'application/json' '{"ok":true}'
        }
        elseif ($path -eq '/api/apps') {
            $items = @(Get-AppsPayload)
            $body = @{ ok = $true; items = $items }
            Send-Response $stream 200 'application/json' ($body | ConvertTo-Json -Depth 6 -Compress)
        }
        elseif ($path -eq '/api/activity') {
            $actA = [string]$q['act']
            # 定向 drain：带 name 只取这一个实例（排障取证用，不等轮转转到它）
            $nmTarget = [string]$q['name']
            if ($nmTarget) {
                try { $null = Drain-FarmActivity -OnlyName $nmTarget } catch { }
            }
            else {
                # 节流 + 轮转：每次请求最多 drain 一个实例，面板不再被"一次遍历全部实例"卡住
                $nowA = Get-Date
                $lastA = $Script:LastDrainAt
                if ((-not $lastA) -or (($nowA - $lastA).TotalSeconds -ge 2)) {
                    $Script:LastDrainAt = $nowA
                    try {
                        $instsA = @(Get-FarmInstances)
                        if ($instsA.Count -gt 0) {
                            if ($Script:DrainCursor -ge $instsA.Count) { $Script:DrainCursor = 0 }
                            $nmDr = [string]$instsA[$Script:DrainCursor].name
                            $Script:DrainCursor = $Script:DrainCursor + 1
                            $null = Drain-FarmActivity -OnlyName $nmDr
                        }
                    } catch { }
                }
            }
            if ($actA -eq 'drain') {
                $drained = 0
                Send-Response $stream 200 'application/json' (@{ ok = $true; drained = $drained; mode = 'rotating' } | ConvertTo-Json -Compress)
            }
            else {
                # 按任务分组返回：一个任务 = 一个浏览器会话 = 一叠日志
                $limA = 800
                if (([string]$q['limit']) -match '^\d+$') { $limA = [int]$q['limit'] }
                $fA = Join-Path $Script:HomeDir 'logs\activity.jsonl'
                $itemsA = @()
                if (Test-Path -LiteralPath $fA) {
                    $tailA = @(Get-Content -LiteralPath $fA -Tail $limA -Encoding UTF8)
                    foreach ($lnA in $tailA) {
                        if (-not $lnA) { continue }
                        try { $itemsA += ($lnA | ConvertFrom-Json) } catch { }
                    }
                    [array]::Reverse($itemsA)
                }
                $orderA = New-Object System.Collections.ArrayList
                $buckets = @{}
                foreach ($itA in $itemsA) {
                    $kA = ''
                    try { $kA = [string]$itA.taskId } catch { }
                    if (-not $kA) { $kA = ('_none_#' + [string]$itA.name) }
                    if (-not $buckets.ContainsKey($kA)) { $buckets[$kA] = New-Object System.Collections.ArrayList; [void]$orderA.Add($kA) }
                    [void]$buckets[$kA].Add($itA)
                }
                $tasksA = @()
                $todayA = (Get-Date).ToString('yyyy-MM-dd')
                foreach ($kA in $orderA) {
                    $arrA = @($buckets[$kA])
                    if ($arrA.Count -eq 0) { continue }
                    $headA = $arrA[0]
                    # 只看当天：昨天的任务段不再占面板（2026-11-20）
                    if (-not ([string]$headA.ts).StartsWith($todayA)) { continue }
                    $nmA = ''
                    try { $nmA = [string]$headA.task } catch { }
                    if (-not $nmA) { $nmA = '未命名任务' }
                    $tasksA += [ordered]@{
                        id       = $kA
                        name     = $nmA
                        instance = [string]$headA.name
                        lastTs   = [string]$headA.ts
                        firstTs  = [string]$arrA[$arrA.Count - 1].ts
                        count    = $arrA.Count
                        items    = @($arrA | Select-Object -First 40)
                    }
                }
                $runA = @()
                foreach ($itA in @(Get-FarmInstances)) {
                    $okA = $false
                    try { $okA = [bool](Test-CdpReady ([int]$itA.port)) } catch { }
                    $runA += [ordered]@{
                        name = [string]$itA.name; port = [int]$itA.port; headless = [bool]$itA.headless; alive = $okA
                        task = (Get-FarmTaskName $itA); taskId = (Get-FarmTaskId $itA)
                    }
                }
                $pidA = ''
                try { $pidA = ((Get-Content -LiteralPath $Script:PanelPidFile -Raw) -replace '\s', '') } catch { }
                # 指挥中心条要的状态：守护在不在 / 收收参数 / 白名单端口数（面板顶部总览）
                $rcA = @{ idleMin = 30; tabIdleMin = 15 }
                try { $rcA = Get-FarmRecycleConfig } catch { }
                $watchA = @{ alive = $false; adopt = $true; idleMin = [int]$rcA.idleMin; tabIdleMin = [int]$rcA.tabIdleMin }
                try { $watchA.alive = ((Test-WatchAlive) -gt 0); $watchA.adopt = [bool](Get-FarmWatchAdopt) } catch { }
                $wlNA = 0
                try { $wlNA = @(Get-FarmExcludePorts).Count } catch { }
                Send-Response $stream 200 'application/json' (@{ ok = $true; tasks = $tasksA; running = $runA; panelPid = $pidA; watch = $watchA; whitelistN = $wlNA } | ConvertTo-Json -Depth 7 -Compress)
            }
        }
        elseif ($path -eq '/api/farm') {
            $act = $q['act']; $nm = $q['name']; $u = $q['url']; $ap = $q['app']
            if (-not $act) { $act = 'list' }
            try {
                if ($act -eq 'list') {
                    $rows = @(Get-FarmRows)
                    $lim = $null
                    try { $lim = Get-FarmLimits } catch { }
                    Send-Response $stream 200 'application/json' (@{ ok = $true; items = $rows; limits = $lim } | ConvertTo-Json -Depth 6 -Compress)
                }
                elseif ($act -eq 'openapp' -and $ap) {
                    $r = Open-WebApp $ap
                    Send-Response $stream 200 'application/json' ($r | ConvertTo-Json -Depth 6 -Compress)
                }
                elseif (@('open', 'start', 'login', 'watch', 'route') -contains [string]$act) {
                    # 面板 HTTP 是单线程的：open/login 带登录安检最长堵 10 分钟、watch 是常驻循环、route 要起浏览器，
                    # 一调整个面板（页面、轮询、drain）全冻到重启。这类操作只放命令行走
                    Send-Response $stream 400 'application/json' (@{ ok = $false; error = ('act=' + $act + ' 会长时间占用面板线程，面板会整体冻结。请走命令行：powershell -File browser-pool.ps1 farm ' + $act) } | ConvertTo-Json -Compress)
                }
                else {
                    $r = Invoke-Farm $act $nm $(if ($u) { $u } else { $Arg3 })
                    Send-Response $stream 200 'application/json' ($r | ConvertTo-Json -Depth 6 -Compress)
                }
            }
            catch {
                Send-Response $stream 500 'application/json' (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress)
            }
        }
        else {
            Send-Response $stream 404 'text/plain; charset=utf-8' ('not found: ' + $path)
        }
    }
    catch {
        try { Send-Response $stream 500 'text/plain; charset=utf-8' $_.Exception.Message } catch { }
    }
}


function Start-Panel([int]$port) {
    Initialize-Store
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
    try { $listener.Start() }
    catch { W-Bad ('端口 ' + $port + ' 起不来：' + $_.Exception.Message); return 1 }
    W-Title 'BrowserPool 浏览器池 · 面板'
    W-Ok ('已启动 http://127.0.0.1:' + $port + '/')
    W-Info ('数据目录 ' + $Script:HomeDir + '    Ctrl+C 停止')
    while ($true) {
        $client = $listener.AcceptTcpClient()
        try { Handle-Client $client } catch { } finally { $client.Close() }
    }
}

function Start-PanelBackground([int]$port) {
    Initialize-Store
    if (Test-Path -LiteralPath $Script:PanelPidFile) {
        $old = (Get-Content -LiteralPath $Script:PanelPidFile -Raw).Trim()
        if ($old) {
            # 先核身份再判「已在跑」：pid 被系统复用给别的程序时，不能误判也不能误杀
            if (Get-PanelProcById ([int]$old)) { W-Warn ('面板已经在跑（PID ' + $old + '），先 stop'); return 1 }
        }
    }
    # 引号统一走 Join-ProcArgs：路径带空格/括号（「新建文件夹 (90)」「Program Files」）截断会让子进程秒退
    $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $PSCommandPath, 'panel', '-Port', $port)
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList (Join-ProcArgs $args) -WindowStyle Hidden -PassThru
    [System.IO.File]::WriteAllText($Script:PanelPidFile, $p.Id.ToString(), $Script:Utf8NoBom)
    [System.IO.File]::WriteAllText($Script:PanelPortFile, $port.ToString(), $Script:Utf8NoBom)
    Start-Sleep -Milliseconds 1200
    $alive = Get-Process -Id $p.Id -ErrorAction SilentlyContinue
    if ($alive) {
        W-Ok ('面板已在后台启动 PID ' + $p.Id)
        W-Info ('打开 http://127.0.0.1:' + $port + '/    停止用：stop')
        return 0
    }
    W-Bad '面板启动后立刻退出，看日志排查'
    return 2
}

function Get-PanelProcById([int]$id) {
    # pid 文件里的号可能被系统复用给了别的程序。核「这真的是本脚本起的面板」：
    # 进程是 powershell，且命令行里带本脚本路径和 panel 字样才算
    try {
        $pi = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $id) -ErrorAction SilentlyContinue
        if (-not $pi) { return $null }
        $cl = [string]$pi.CommandLine
        if ($cl -and $cl.Contains([string]$PSCommandPath) -and ($cl -match 'panel')) { return $pi }
    } catch { }
    return $null
}

function Stop-Panel {
    $stoppedAny = $false
    if (Test-Path -LiteralPath $Script:PanelPidFile) {
        $pidTxt = (Get-Content -LiteralPath $Script:PanelPidFile -Raw).Trim()
        if ($pidTxt) {
            if (Get-PanelProcById ([int]$pidTxt)) {
                Stop-Process -Id ([int]$pidTxt) -Force
                W-Ok ('已停止面板 PID ' + $pidTxt)
                $stoppedAny = $true
            }
            else { W-Info ('面板进程已不在（PID ' + $pidTxt + '）') }
        }
        Remove-Item -LiteralPath $Script:PanelPidFile -Force -ErrorAction SilentlyContinue
    }
    # pid/port 文件只记最后一个：反复 start（自检 / farm 自动调起 / 换过 -Port）会把它覆盖掉，
    # 前面的面板就成了没人认领的孤儿、端口一直占着，下次 start 直接「启动后立刻退出」（实测踩过）。
    # 所以按「命令行里就是本脚本 + panel 字样」把本脚本的面板全清掉——同一脚本同一数据目录本就该只有一个面板；
    # 别人的面板（不同脚本路径）和本进程自己都不碰。
    try {
        $mine = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains([string]$PSCommandPath) -and ($_.CommandLine -match 'panel') })
        foreach ($pi in $mine) {
            if ([int]$pi.ProcessId -ne $PID) {
                Stop-Process -Id ([int]$pi.ProcessId) -Force -ErrorAction SilentlyContinue
                W-Ok ('已停止残留面板 PID ' + $pi.ProcessId)
                $stoppedAny = $true
            }
        }
    } catch { }
    Remove-Item -LiteralPath $Script:PanelPortFile -Force -ErrorAction SilentlyContinue
    if (-not $stoppedAny) { W-Info '没有后台面板在跑' }
    return 0
}

# ---------- 任务 ID · 一座一端口 · 高效模式 ----------
# 实例 = 一个固定端口 + 一个独立 profile（登录态留在这里）
# agent 只认端口号调用；要看就在那个端口上开 /watch，不抢焦点、不串任务。

function Get-BrowserDownloadDir([string]$id) {
    $d = Join-Path $Script:HomeDir 'downloads'
    return (Join-Path $d ($id -replace '[^\w.-]', '_'))
}

# 下载目录写进 profile 的 Preferences（Chrome 启动前写，比 CDP 更早生效、更稳）
function Set-ChromeDownloadPref([string]$prof, [string]$dir) {
    try {
        $def = Join-Path $prof 'Default'
        Ensure-Dir $def
        $f = Join-Path $def 'Preferences'
        $obj = $null
        if (Test-Path -LiteralPath $f) {
            try { $raw = [System.IO.File]::ReadAllText($f); if ($raw.Trim()) { $obj = $raw | ConvertFrom-Json } } catch { $obj = $null }
        }
        if (-not $obj) { $obj = New-Object psobject }
        $dl = $null
        if ($obj.PSObject.Properties.Name -contains 'download') { $dl = $obj.download } else { $dl = New-Object psobject; $obj | Add-Member -NotePropertyName 'download' -NotePropertyValue $dl }
        $pairs = @{ default_directory = $dir; prompt_for_download = $false; directory_upgrade = $true }
        foreach ($k in $pairs.Keys) {
            if ($dl.PSObject.Properties.Name -contains $k) { $dl.$k = $pairs[$k] } else { $dl | Add-Member -NotePropertyName $k -NotePropertyValue $pairs[$k] }
        }
        $json = $obj | ConvertTo-Json -Depth 12 -Compress
        [System.IO.File]::WriteAllText($f, $json, $Script:Utf8NoBom)
        return $true
    }
    catch { return $false }
}

# 把这条任务的下载目录钉死：浏览器级 + 页面级都设一遍（两种 CDP 都在不同版本上生效过）
function Set-DownloadDir([int]$port, [string]$dir) {
    Ensure-Dir $dir
    $okBrowser = $false
    $okPage = $false
    try {
        $vv = Get-CdpJson ('http://127.0.0.1:' + $port + '/json/version')
        $null = Invoke-CdpWs $vv.webSocketDebuggerUrl 'Browser.setDownloadBehavior' @{ behavior = 'allow'; downloadPath = $dir; eventsEnabled = $true }
        $okBrowser = $true
    }
    catch { }
    for ($i = 0; $i -lt 3; $i++) {
        try {
            $pg = Get-CdpPage $port
            $null = Invoke-CdpWs $pg.webSocketDebuggerUrl 'Page.setDownloadBehavior' @{ behavior = 'allow'; downloadPath = $dir }
            $okPage = $true
            break
        }
        catch { Start-Sleep -Milliseconds 300 }
    }
    return @{ browser = $okBrowser; page = $okPage }
}

function Get-ProfileDir([string]$id) { return (Join-Path $Script:BrowserDir ($id -replace '[^\w.-]', '_')) }

function Find-BrowserExe {
    $cands = @(
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe')
    )
    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    return $null
}

function Get-CdpJson([string]$url) {
    # 不走 Invoke-WebRequest：它底层的 HttpWebRequest 会复用 .NET 连接池里的旧连接，
    # 而 Chrome 的 DevTools 服务端早把那条连接关了——复用=当场报错，活端口被误判成死
    # （实测：farm close 报「本来就没在跑」但浏览器明明活着）。每次新连接、用完即关，不吃池子里的陈货。
    $rq = [System.Net.HttpWebRequest]::Create($url)
    $rq.Method = 'GET'
    $rq.Timeout = 3000
    $rq.KeepAlive = $false
    $rq.AllowAutoRedirect = $false
    $rq.Proxy = $null              # 本机回环不许走系统代理：配了代理的机器上 127.0.0.1 会被劫走，活端口误判成死
    $body = ''
    try {
        $rs = $rq.GetResponse()
        try {
            $sr = New-Object System.IO.StreamReader($rs.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $body = $sr.ReadToEnd()
            $sr.Close()
        } catch { }
        $rs.Close()
    }
    catch [System.Net.WebException] {
        # 4xx/5xx 也读响应体（有的 /json 接口出错时仍返回 JSON）；真连接不上才抛给调用方
        if ($_.Exception.Response) {
            try {
                $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $body = $sr.ReadToEnd()
                $sr.Close()
            } catch { throw }
        }
        else { throw }
    }
    if (-not $body) { throw ('CDP HTTP 空响应：' + $url) }
    return ($body | ConvertFrom-Json)
}

function Invoke-CdpPing([string]$url, [int]$timeoutSec = 5) {
    # 只关心「请求有没有成功」的 CDP GET（如 /json/close/<id>，响应是纯文本不用解析）。
    # 与 Get-CdpJson 同口径：新连接、不走代理、不吃连接池陈货（配了代理的机器上老写法会假失败）
    try {
        $rq = [System.Net.HttpWebRequest]::Create($url)
        $rq.Method = 'GET'
        $rq.Timeout = $timeoutSec * 1000
        $rq.KeepAlive = $false
        $rq.AllowAutoRedirect = $false
        $rq.Proxy = $null
        try {
            $rs = $rq.GetResponse()
            try { $rs.Close() } catch { }
            return $true
        }
        catch [System.Net.WebException] {
            return ($null -ne $_.Exception.Response)   # 4xx/5xx 也算「请求成功送达」，只有连不上才算失败
        }
    }
    catch { return $false }
}

function Test-PortOpen([int]$port, [int]$ms = 300) {
    $c = $null
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($ms)) { return $false }
        $c.EndConnect($iar); return $true
    } catch { return $false }
    finally { if ($c) { try { $c.Close() } catch { } } }
}

function Test-PortFree([int]$port) {
    $l = $null
    try {
        $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
        $l.Start()
        return $true
    }
    catch { return $false }
    finally { if ($l) { try { $l.Stop() } catch { } } }
}


function Test-CdpReady([int]$port) {
    # 先探端口：没监听就别发 HTTP（否则要等连接超时，面板会被拖慢）
    if (-not (Test-PortOpen $port 300)) { return $false }
    try { $null = Get-CdpJson ('http://127.0.0.1:' + $port + '/json/version'); return $true } catch { return $false }
}

function Invoke-CdpWs([string]$wsUrl, [string]$method, $params = @{}, [int]$timeoutSec = 30) {
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $ct = [System.Threading.CancellationToken]::None
    try {
        $ws.ConnectAsync([Uri]$wsUrl, $ct).Wait($timeoutSec * 1000) | Out-Null
        if ($ws.State -ne 'Open') { throw ('CDP 连不上（' + $ws.State + '）') }
        $mid = 1
        $payload = @{ id = $mid; method = $method; params = $params } | ConvertTo-Json -Depth 12 -Compress
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $ws.SendAsync((New-Object System.ArraySegment[byte] -ArgumentList @(, $bytes)), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $ct).Wait($timeoutSec * 1000) | Out-Null

        $buf = New-Object byte[] 8388608
        $seg = New-Object System.ArraySegment[byte] -ArgumentList @(, $buf)
        $sb = New-Object System.Text.StringBuilder
        $deadline = (Get-Date).AddSeconds($timeoutSec)
        $task = $null
        while ((Get-Date) -lt $deadline) {
            if (-not $task) { $task = $ws.ReceiveAsync($seg, $ct) }
            if (-not $task.Wait(1000)) { continue }
            $r = $task.Result
            $task = $null
            if ($r.Count -gt 0) { [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($buf, 0, $r.Count)) }
            if (-not $r.EndOfMessage) { continue }
            $txt = $sb.ToString()
            [void]$sb.Clear()
            if (-not $txt) { continue }
            $o = $txt | ConvertFrom-Json
            if ($o.id -ne $mid) { continue }
            if ($o.PSObject.Properties['error'] -and $o.error) { throw ('CDP ' + $method + ' 报错：' + $o.error.message) }
            return $o.result
        }
        throw ('CDP 超时：' + $method)
    }
    finally {
        try {
            if ($ws.State -eq 'Open') { $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, '', $ct).Wait(2000) | Out-Null }
        }
        catch { }
        try { $ws.Dispose() } catch { }
    }
}

function Get-CdpPages([int]$port) {
    # 一个实例下的所有 page（业务常常开好几个 tab，只装第一个会漏）
    try {
        $list = @(Get-CdpJson ('http://127.0.0.1:' + $port + '/json/list'))
        return @($list | Where-Object { $_.type -eq 'page' -and $_.webSocketDebuggerUrl })
    } catch { return @() }
}

function Get-CdpPage([int]$port) {
    $list = @(Get-CdpJson ('http://127.0.0.1:' + $port + '/json/list'))
    $page = $list | Where-Object { $_.type -eq 'page' } | Select-Object -First 1
    if (-not $page) {
        $v = Get-CdpJson ('http://127.0.0.1:' + $port + '/json/version')
        $null = Invoke-CdpWs $v.webSocketDebuggerUrl 'Target.createTarget' @{ url = 'about:blank' }
        Start-Sleep -Milliseconds 500
        $list = @(Get-CdpJson ('http://127.0.0.1:' + $port + '/json/list'))
        $page = $list | Where-Object { $_.type -eq 'page' } | Select-Object -First 1
    }
    return $page
}

function Get-BrowserMainProc([int]$port) {
    $pat = '--remote-debugging-port=' + $port + '(\s|$)'
    return Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match $pat -and $_.CommandLine -notmatch '--type=' } |
        Select-Object -First 1
}

function Get-BrowserMode([int]$port) {
    $p = Get-BrowserMainProc $port
    if (-not $p) { return '' }
    if ($p.CommandLine -match '--headless') { return 'headless' }
    return 'headful'
}

# pid 文件里的号可能被系统复用给了别的程序。杀之前必须核对「这个进程真的是本实例的浏览器」：
# 命令行里带本端口（--remote-debugging-port=<port>）或本实例 profile 目录（user-data-dir=...）才算。
function Test-BrowserProcForPort($procObj, [int]$port, [string]$profDir) {
    if (-not $procObj) { return $false }
    if ([string]$procObj.Name -notmatch '^(chrome|msedge)\.exe$') { return $false }
    $c = [string]$procObj.CommandLine
    if (-not $c) { return $false }
    if ($c -match ('--remote-debugging-port=' + $port + '(\s|$)')) { return $true }
    if ($profDir -and $c.ToLower().Contains(('user-data-dir=' + $profDir.ToLower()))) { return $true }
    return $false
}

# 只关「自己这个浏览器端口」的实例：先按 pid 文件精确杀，再按端口命令行兜底；禁按进程名全杀
function Stop-BrowserByPort([int]$port, [string]$id) {
    # 先请求优雅关闭（CDP Browser.close）：Chrome 收到后正常收尾、把 cookie 写进 profile。
    # 直接 Stop-Process -Force 会丢登录态——登录成功→立刻强杀→重开又未登录→逼人反复登录（内部线实测踩过）。
    # 注意 $killed 的初始化必须在整个函数最前：优雅关闭先计数、pid/端口兜底再补计，中途重置会把
    # 已关闭误报成「本来就没在跑」（实测踩过：graceful 计 1 → 后面 $killed=0 又清零）
    $killed = 0
    Dbg ('Stop-BrowserByPort enter port=' + $port + ' cdpReady=' + (Test-CdpReady $port))
    if (Test-CdpReady $port) {
        $graceful = $false
        try {
            $v0 = Get-CdpJson ('http://127.0.0.1:' + $port + '/json/version')
            if ($v0 -and $v0.webSocketDebuggerUrl) {
                $null = Invoke-CdpWs $v0.webSocketDebuggerUrl 'Browser.close' @{} 5
                $graceful = $true
                Dbg ('graceful Browser.close sent port=' + $port)
            }
        } catch { Dbg ('graceful send failed port=' + $port + ' err=' + $_.Exception.Message) }
        for ($i = 0; $i -lt 24; $i++) { if (-not (Test-PortOpen $port 200)) { break }; Start-Sleep -Milliseconds 250 }
        Start-Sleep -Milliseconds 600
        # 优雅关闭指令发出成功就算关掉了：Chrome 收到 Browser.close 一定退，但退的过程可能比这里的等待还慢，
        # 拿「端口下去没」当判据会跟它赛跑，把已关闭误报成「本来就没在跑」（实测踩过）
        if ($graceful) { $killed++ }
        Dbg ('graceful phase done port=' + $port + ' graceful=' + $graceful + ' killed=' + $killed)
    }
    $pidf = Join-Path $Script:PidDir (($id -replace '[^\w.-]', '_') + '.chrome.pid')
    $profDir = ''
    try { $profDir = Get-ProfileDir $id } catch { }
    if (Test-Path -LiteralPath $pidf) {
        $v = (Get-Content -LiteralPath $pidf -Raw).Trim()
        if ($v) {
            # 先核身份：不是本实例的浏览器就只删 pid 文件、不动进程（pid 被系统复用时会误杀别人的程序）
            $tp = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $v) -ErrorAction SilentlyContinue
            if ($tp -and (Test-BrowserProcForPort $tp $port $profDir)) {
                Get-CimInstance Win32_Process -Filter ('ParentProcessId=' + $v) -ErrorAction SilentlyContinue |
                    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
                Stop-Process -Id ([int]$v) -Force -ErrorAction SilentlyContinue
                $killed++
            }
            elseif ($tp) {
                W-Warn ('pid 文件里的 ' + $v + ' 不是这个实例的浏览器（pid 被系统复用了），跳过不杀：' + $tp.Name)
            }
        }
        Remove-Item -LiteralPath $pidf -Force -ErrorAction SilentlyContinue
    }
    if (Test-CdpReady $port) {
        $mp = Get-BrowserMainProc $port
        if ($mp) {
            Dbg ('force-kill fallback port=' + $port + ' pid=' + $mp.ProcessId)
            Get-CimInstance Win32_Process -Filter ('ParentProcessId=' + $mp.ProcessId) -ErrorAction SilentlyContinue |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            Stop-Process -Id $mp.ProcessId -Force -ErrorAction SilentlyContinue
            $killed++
        }
    }
    for ($i = 0; $i -lt 25; $i++) { if (-not (Test-CdpReady $port)) { break }; Start-Sleep -Milliseconds 200 }
    Dbg ('Stop-BrowserByPort exit port=' + $port + ' killed=' + $killed)
    return $killed
}

# ---------- 冻结状态：记住每个任务「最后停在哪」（网址 / 标题 / 滚动位置 / 模式） ----------
function Hide-BrowserWindow([int]$port) {
    # 把有头窗口挪到屏幕外：进程还在、页面照跑，只是不占屏幕。给「一次性任务跑完但先别关」的场景用。
    try {
        $v = Get-CdpJson ('http://127.0.0.1:' + $port + '/json/version')
        $page = Get-CdpPage $port
        $win = Invoke-CdpWs $v.webSocketDebuggerUrl 'Browser.getWindowForTarget' @{ targetId = $page.id }
        if (-not $win.windowId) { return $false }
        $null = Invoke-CdpWs $v.webSocketDebuggerUrl 'Browser.setWindowBounds' @{ windowId = $win.windowId; bounds = @{ left = -3000; top = -3000; width = 1280; height = 800; windowState = 'normal' } }
        return $true
    }
    catch { return $false }
}

function Show-BrowserWindow([int]$port) {
    for ($i = 0; $i -lt 10; $i++) {
        try {
            $v = Get-CdpJson ('http://127.0.0.1:' + $port + '/json/version')
            $page = Get-CdpPage $port
            $win = Invoke-CdpWs $v.webSocketDebuggerUrl 'Browser.getWindowForTarget' @{ targetId = $page.id }
            if ($win.windowId) {
                $null = Invoke-CdpWs $v.webSocketDebuggerUrl 'Browser.setWindowBounds' @{ windowId = $win.windowId; bounds = @{ left = 100; top = 80; width = 1280; height = 900; windowState = 'normal' } }
                $null = Invoke-CdpWs $page.webSocketDebuggerUrl 'Page.bringToFront' @{}
                # CDP 的 bringToFront 只是「请求」，被其他窗口盖住时还得用 Win32 真提到最前
                try {
                    if (-not ('AgentBrowserWin.Win' -as [type])) {
                        Add-Type -Namespace AgentBrowserWin -Name Win -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h,int c); [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow(); [DllImport("user32.dll")] public static extern void keybd_event(byte b, byte s, uint f, UIntPtr e);'
                    }
                    $mp = Get-BrowserMainProc $port
                    if ($mp) {
                        $h = (Get-Process -Id $mp.ProcessId -ErrorAction SilentlyContinue).MainWindowHandle
                        if ($h -and $h -ne [IntPtr]::Zero) {
                            $null = [AgentBrowserWin.Win]::ShowWindow($h, 9)
                            $null = [AgentBrowserWin.Win]::BringWindowToTop($h)
                            $null = [AgentBrowserWin.Win]::SetForegroundWindow($h)
                            Start-Sleep -Milliseconds 250
                            # 前台锁没放开时，轻点一下 ALT 再抢一次（只发生在用户点「打开页面」时，不是自动跑任务）
                            if ([AgentBrowserWin.Win]::GetForegroundWindow() -ne $h) {
                                [AgentBrowserWin.Win]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
                                Start-Sleep -Milliseconds 80
                                [AgentBrowserWin.Win]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
                                Start-Sleep -Milliseconds 120
                                $null = [AgentBrowserWin.Win]::BringWindowToTop($h)
                                $null = [AgentBrowserWin.Win]::SetForegroundWindow($h)
                            }
                        }
                    }
                }
                catch { }
                return $true
            }
        }
        catch { }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Get-FarmFile { return (Join-Path $Script:HomeDir 'farm.json') }
function Get-FarmSlug([string]$name) { return (($name -replace '[^\w\.\-]', '_')) }
function Get-FarmId([string]$name) { return ('farm_' + (Get-FarmSlug $name)) }

# farm.json 唯一写入口：读旧 JSON 为底，只覆盖传入的键，其余键原样保留。
# 底版 bug：Farm-Touch / Farm-Stop / Farm-Start 各自用硬编码字段表整写，excludePorts / autoAdoptPorts /
# idleMin 等配置会被 routine 操作静默洗掉（farm watch 设的名单，一次 farm open 就没了）。
function Update-FarmFile([hashtable]$Set, $Instances = $null) {
    # 整段读改写进同一把锁（拿不到就抛，绝不裸写）；tmp 带 PID，两个进程同时写不会抢同一个 tmp；
    # 先落 .tmp 再整体替换，中途断电/被杀也只会剩个 .tmp，farm.json 本体不会写坏。
    # 同线程可重入（见 Enter-FarmLock 注释）：Farm-Start 持锁期间调这里不会自锁。
    $lock = Enter-FarmLock 30000
    if (-not $lock) { throw '另一个进程正占用实例表（farm.json）超过 30 秒，本次写入已放弃，稍后重试' }
    try {
        $f = Get-FarmFile
        Ensure-Dir $Script:HomeDir
        $obj = $null
        if (Test-Path -LiteralPath $f) {
            try { $obj = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $obj = $null }
            if (-not $obj) {
                # 手改坏的 farm.json：先把坏文件改名留证再重建，绝不无声洗掉（登记+配置都在里面）
                try { Move-Item -LiteralPath $f -Destination ($f + '.bad-' + (Get-Date).ToString('yyyyMMddHHmmss')) -Force } catch { }
            }
        }
        if (-not $obj) { $obj = New-Object psobject }
        if ($null -ne $Instances) {
            if ($obj.PSObject.Properties['instances']) { $obj.instances = @($Instances) }
            else { $obj | Add-Member -NotePropertyName instances -NotePropertyValue @($Instances) }
        }
        if ($Set) {
            foreach ($k in @($Set.Keys)) {
                if ($obj.PSObject.Properties[$k]) { $obj.$k = $Set[$k] }
                else { $obj | Add-Member -NotePropertyName $k -NotePropertyValue $Set[$k] }
            }
        }
        $tmp = $f + '.' + $PID + '.tmp'
        [System.IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Depth 8), $Script:Utf8NoBom)
        try {
            if (Test-Path -LiteralPath $f) {
                try { [System.IO.File]::Replace($tmp, $f, $null); return } catch { }
                try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { }
            }
            [System.IO.File]::Move($tmp, $f)
        }
        catch {
            # 替换/搬移失败（farm.json 被别的进程占着读等）：清掉自己的 .tmp 再把错误抛出去，
            # 别让数据目录里攒一堆没用的残留（独立审查的可缓项）
            try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
            throw
        }
    }
    finally { Exit-FarmLock $lock }
}

function Get-FarmInstances {
    $f = Get-FarmFile
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    try {
        $d = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($d.PSObject.Properties['instances'] -and $d.instances) {
            # 过滤 null：farm.json 曾出现 [null, {...}]（写配置先于开实例时 instances 键缺失，
            # @($null) 展开成单元素 null 数组混进来），null 条目会让遍历方处处踩空
            return @($d.instances | Where-Object { $_ })
        }
        return @()
    }
    catch { return @() }
}

function Save-FarmInstances($list) {
    Update-FarmFile @{} -Instances $list
}

function Get-FarmItem([string]$name) {
    foreach ($i in (Get-FarmInstances)) {
        if ([string]$i.name -eq $name) { return $i }
    }
    return $null
}

# ---------- 端口唯一映射：名字确定性派生（同名同端口，跨机器一致） ----------
# 派生段 9360-9399（40 个）：避开本机其它工具常用的 9330-9339 段，两套永不打架。
# 哈希用 MD5 前四字节（.NET 内建、跨机跨版本稳定）；撞车或被占就按序后探，实际端口记进 farm.json，
# 以 farm open 输出 / farm port 查询为准——派生只是「首选」，不是硬保证。
$Script:DerivedPortBase = 9360
$Script:DerivedPortSpan = 40

function Get-DerivedPort([string]$name) {
    try {
        $md5 = [System.Security.Cryptography.MD5]::Create()
        try {
            $bytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($name))
            $v = [BitConverter]::ToUInt32($bytes, 0)
            return ($Script:DerivedPortBase + [int]($v % $Script:DerivedPortSpan))
        }
        finally { $md5.Dispose() }
    } catch { return 0 }
}

function Get-ProcSnapshot {
    # 一次请求内多个实例共用一份进程表；3 秒内重复请求直接用缓存
    $now = Get-Date
    if ($Script:ProcSnapCache -and $Script:ProcSnapAt -and (($now - $Script:ProcSnapAt).TotalSeconds -lt 3)) {
        return $Script:ProcSnapCache
    }
    $Script:ProcSnapCache = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction SilentlyContinue)
    $Script:ProcSnapAt = $now
    return $Script:ProcSnapCache
}

function Get-FarmMemMB([int]$port) {
    # 按进程树算：主进程带 --remote-debugging-port=<port>，renderer/gpu 是它的子孙
    try {
        $all = @(Get-ProcSnapshot)
        if ($all.Count -eq 0) { return 0 }
        $pat = 'remote-debugging-port=' + $port + '(\s|$|")'
        $roots = @($all | Where-Object { $_.CommandLine -and ($_.CommandLine -match $pat) })
        if ($roots.Count -eq 0) { return 0 }
        $ids = @{}
        foreach ($r in $roots) { $ids[[int]$r.ProcessId] = $true }
        $changed = $true
        while ($changed) {
            $changed = $false
            foreach ($c in $all) {
                $cid = [int]$c.ProcessId
                if ($ids.ContainsKey($cid)) { continue }
                if ($ids.ContainsKey([int]$c.ParentProcessId)) { $ids[$cid] = $true; $changed = $true }
            }
        }
        $mb = 0
        foreach ($k in @($ids.Keys)) {
            $gp = Get-Process -Id $k -ErrorAction SilentlyContinue
            if ($gp) { $mb += [int]($gp.WorkingSet64 / 1MB) }
        }
        return $mb
    }
    catch { return 0 }
}

function Get-FreeMemMB {
    # 可用物理内存（MB）。读不到返回 -1：护栏宁可放行也不误拦
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os -and $os.FreePhysicalMemory) { return [int]([math]::Floor([double]$os.FreePhysicalMemory / 1024)) }
    } catch { }
    return -1
}

function Get-MemGuardMinMB {
    # 内存护栏门槛（MB）：farm.json 的 minFreeMB，默认 1200（留出系统余量 + 一台新 Chrome 的量）
    try {
        $f = Get-FarmFile
        if (Test-Path -LiteralPath $f) {
            $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j -and $j.PSObject.Properties['minFreeMB'] -and ([int]$j.minFreeMB -gt 0)) { return [int]$j.minFreeMB }
        }
    } catch { }
    return 1200
}

function Get-FarmTabs([int]$port) {
    try {
        $all = @(Get-CdpJson ('http://127.0.0.1:' + $port + '/json/list'))
        $n = 0
        foreach ($t in $all) { if ($t.type -eq 'page') { $n++ } }
        return $n
    }
    catch { return 0 }
}

function Convert-DisplayUrl([string]$u) {
    # 展示层把百分号编码解回人话（file:///...%E6%96%B0... → 中文路径）；解不动就原样
    if (-not $u) { return $u }
    try { return [System.Uri]::UnescapeDataString($u) } catch { return $u }
}

function Get-FarmRows {
    $rows = @()
    foreach ($i in (Get-FarmInstances)) {
        $name = [string]$i.name
        $port = [int]$i.port
        $live = Test-CdpReady $port
        $mode = ''
        if ($live) { $mode = Get-BrowserMode $port }
        $idle = 0
        if ($i.lastUsedAt) { try { $idle = [int]((Get-Date) - [datetime]$i.lastUsedAt).TotalMinutes } catch { } }
        $rows += [pscustomobject]@{
            名称 = $name; 端口 = $port; 运行 = $(if ($live) { '是' } else { '否' }); 模式 = $mode
            内存MB = $(if ($live) { Get-FarmMemMB $port } else { 0 }); 标签页 = $(if ($live) { Get-FarmTabs $port } else { 0 })
            空闲分钟 = $idle; 网址 = (Convert-DisplayUrl ([string]$i.url))
        }
    }
    return $rows
}

function Get-FarmLimits {
    $lim = @{ maxInstances = 8 }
    $f = Join-Path $Script:HomeDir 'farm.json'
    if (Test-Path -LiteralPath $f) {
        try {
            $d = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($null -ne $d.maxInstances) { $lim.maxInstances = [int]$d.maxInstances }
        }
        catch { }
    }
    return $lim
}

function Save-FarmLimits([int]$maxInstances) {
    Update-FarmFile @{ maxInstances = $maxInstances }
}

function Farm-Start([string]$name, [string]$url = '', $headless = $null) {
    if (-not $name) { return @{ ok = $false; error = '缺名字' } }
    # 跨进程锁：两个会话同时 farm open 同名实例时，后到的等先来的启动完再复用，
    # 不会各起一个 Chrome 抢同一 profile（实测旧版 3 并发起 6 个 Chrome、登记只剩 1 行）
    $lock = Enter-FarmLock
    if (-not $lock) { return @{ ok = $false; error = '另一个进程正在启动/关闭同名实例（等了 120 秒），稍后重试' } }
    try {
    Initialize-Store
    $item = Get-FarmItem $name
    # 没显式指定模式时按实例配置走：有头实例（要人看/要弹登录窗）不能被 open 静默改成无头
    if ($null -eq $headless) {
        if ($item -and $null -ne $item.headless) { $headless = [bool]$item.headless } else { $headless = $true }
    } else { $headless = [bool]$headless }
    if ($item -and (Test-CdpReady ([int]$item.port))) {
        $port = [int]$item.port
        if ($url) { try { $null = Farm-Goto $name $url } catch { } }
        Farm-Touch $name
        Ensure-FarmTask $name
        $null = Install-ActivityHook $port
        Ensure-Panel $false
        return @{ ok = $true; name = $name; port = $port; reused = $true; mode = (Get-BrowserMode $port); downloads = (Get-BrowserDownloadDir $id) }
    }
    $lim = Get-FarmLimits
    # 上限只数池子亲生的实例：外部纳管的浏览器只是「被看见」，不能占池子的名额（实测踩过：
    # 同机 8 个真实浏览器被纳管后，池子一个实例都开不出来）
    $liveCount = 0
    foreach ($ix in @(Get-FarmInstances)) {
        $isExtL = $false
        try { $isExtL = [bool]$ix.external } catch { }
        if ($isExtL) { continue }
        try { if (Test-CdpReady ([int]$ix.port)) { $liveCount++ } } catch { }
    }
    if ($liveCount -ge $lim.maxInstances) {
        return @{ ok = $false; error = ('实例数已达上限 ' + $lim.maxInstances + '（可 farm close 关掉不用的实例，或改 farm.json 的 maxInstances）') }
    }
    # 内存护栏（2026-11-27 用户定）：内存不够就不硬塞新任务。只拦「全新名字」——
    # 已登记实例的复活/登录闸门重开是续旧活，不拦（拦了会把在跑账号的恢复路堵死）
    if (-not $item) {
        $freeMB = Get-FreeMemMB
        if ($freeMB -ge 0) {
            $minMB = Get-MemGuardMinMB
            if ($freeMB -lt $minMB) {
                return @{ ok = $false; error = ('内存不够：可用 ' + $freeMB + 'MB < 门槛 ' + $minMB + 'MB，新任务先不起（门槛在 farm.json 的 minFreeMB 改）'); memShort = $true; freeMB = $freeMB; minMB = $minMB }
            }
        }
    }
    $id = Get-FarmId $name
    $exe = Find-BrowserExe
    if (-not $exe) { return @{ ok = $false; error = '没找到 Chrome / Edge' } }
    if ($item -and [string]$item.dir) { $prof = [string]$item.dir } else { $prof = Get-ProfileDir $id }
    Ensure-Dir $prof
    $dlDir = Get-BrowserDownloadDir $id
    Ensure-Dir $dlDir
    if (-not ($item -and $item.keepDownloads)) { $null = Set-ChromeDownloadPref $prof $dlDir }
    $noFeatures = 'Translate'
    if ($item -and $item.lean) { $noFeatures += ',CalculateNativeWinOcclusion' }
    $firstUrl = $url
    if (-not $firstUrl -and $item -and $item.url) { $firstUrl = [string]$item.url }
    if (-not $firstUrl) { $firstUrl = 'about:blank' }
    # 登记里只留业务页（http/https）：chrome-untrusted:// 侧栏、chrome://new-tab-page 这类页面存进登记
    # 会被当成「目标网址」，下次重开就开成侧栏/空白页，登录闸门判据全判错
    $recordUrl = $firstUrl
    if ($item -and [string]$item.url -like 'http*' -and $firstUrl -notlike 'http*') { $recordUrl = [string]$item.url }
    # 端口与启动（带重试）：同机可能有别的工具也在 9330-9399 段起浏览器，选好的端口可能被抢先占，
    # 起不来就杀掉半启动进程换下一个端口再试，最多 3 次（登记过的实例端口固定，不参与换端口）
    $tried = @()
    $ready = $false
    $p = $null
    for ($attempt = 0; $attempt -lt 3 -and -not $ready; $attempt++) {
        if ($item -and ([int]$item.port -gt 0)) {
            $port = [int]$item.port
        }
        else {
            $port = 0
            $usedP = @()
            foreach ($i in (Get-FarmInstances)) { if ($i.port) { $usedP += [int]$i.port } }
            $usedP += $tried
            # 候选顺序：名字派生端口优先（同名跨机器同端口），派生段内按序后探，最后才动 9330-9359 余量段
            $der = Get-DerivedPort $name
            $cands = @()
            if ($der -ge $Script:DerivedPortBase) {
                for ($d = 0; $d -lt $Script:DerivedPortSpan; $d++) {
                    $cands += ($Script:DerivedPortBase + ((($der - $Script:DerivedPortBase) + $d) % $Script:DerivedPortSpan))
                }
            }
            for ($c = $Script:BrowserPortBase; $c -lt $Script:DerivedPortBase; $c++) { $cands += $c }
            foreach ($cand in $cands) {
                if (($cand -le $Script:BrowserPortMax) -and ($usedP -notcontains $cand) -and (Test-PortFree $cand)) { $port = $cand; break }
            }
            if ($port -eq 0) { return @{ ok = $false; error = ('浏览器端口池 ' + $Script:BrowserPortBase + '-' + $Script:BrowserPortMax + ' 用完了，先 farm close 关掉不用的实例') } }
        }
        # 登记过的实例端口固定：清完同 profile 僵尸后要能用原端口重试（独立审查揪出：这里 break 会让
        # 固定端口实例清完僵尸直接报失败，用户得再跑一次 open）；新实例换端口靠 $usedP 含 $tried 保证不回头
        $tried += $port
        $a = @(
            ('--remote-debugging-port=' + $port),
            ('--user-data-dir=' + $prof),
            '--no-first-run', '--no-default-browser-check',
            '--disable-extensions', '--disable-background-networking', '--disable-sync',
            '--mute-audio', '--metrics-recording-only',
            '--disable-backgrounding-occluded-windows', '--disable-renderer-backgrounding', '--disable-background-timer-throttling',
            '--window-size=1280,900'
        )
        if ($item -and $item.lean) {
            # 瘦身模式（实例级 lean:true）：只给不需要人眼看的抓数实例开
            $a += @('--disable-gpu', '--disable-software-rasterizer', '--renderer-process-limit=1')
        }
        if ($item -and $item.noImages) { $a += '--blink-settings=imagesEnabled=false' }
        if ($item -and $item.jsHeapMB) { $a += ('--js-flags=--max-old-space-size=' + [int]$item.jsHeapMB) }
        $a += ('--disable-features=' + $noFeatures)
        if ($headless) { $a += '--headless=new' } else { $a += '--window-position=100,80' }
        # 实例级额外参数（farm.json 的 extraArgs，数组）：原样追加在最后，同名参数以这里为准
        # 用途：某些站点有特殊要求（如企业统一代理、后台页面降频），参数仍只在一处定义
        if ($item -and $item.extraArgs) {
            foreach ($ea in @($item.extraArgs)) { if ($ea) { $a += [string]$ea } }
        }
        $a += $firstUrl
        # 引号统一 Join-ProcArgs 处理：profile 路径含空格/中文时不截断（老版只给 user-data-dir 手工加了引号）
        $p = Start-Process -FilePath $exe -ArgumentList (Join-ProcArgs $a) -PassThru
        Start-Sleep -Milliseconds 400
        if ($p.HasExited) {
            # 新进程秒退 ≈ 同 profile 已有僵尸 Chrome（单例转交后自杀）：按 profile 路径清掉再重试
            try {
                Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction SilentlyContinue |
                    Where-Object { $_.CommandLine -and ($_.CommandLine -match [regex]::Escape($prof)) } |
                    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
                Start-Sleep -Milliseconds 600
            } catch { }
            continue
        }
        for ($i = 0; $i -lt 80; $i++) {
            if (Test-CdpReady $port) { $ready = $true; break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $ready) { $null = Stop-BrowserByPort $port $id }
    }
    if (-not $ready) { return @{ ok = $false; error = ('浏览器起来了但端口 ' + ($tried -join '/') + ' 没响应') } }
    if (-not ($item -and $item.keepDownloads)) { Set-DownloadDir $port $dlDir }
    $now = (Get-Date).ToString('s')
    $list = @(Get-FarmInstances | Where-Object { [string]$_.name -ne $name })
    # 保留实例原有字段（lean / keepDownloads / noGc 等），只覆盖运行时字段
    $newItem = [ordered]@{}
    # 注意循环变量名：这里不能用 $p（外层 $p 是刚 Start-Process 的浏览器进程，遮蔽会让返回值 pid 丢成 null）
    if ($item) { foreach ($pr in $item.PSObject.Properties) { $newItem[$pr.Name] = $pr.Value } }
    $newItem.name = $name
    $newItem.id = $id
    $newItem.port = $port
    $newItem.url = $recordUrl
    $newItem.dir = $prof
    $newItem.headless = $headless
    if (-not $newItem.createdAt) { $newItem.createdAt = $now }
    $newItem.lastUsedAt = $now
    $list += [pscustomobject]$newItem
    $lim2 = Get-FarmLimits
    Update-FarmFile @{} -Instances @($list)
    Ensure-FarmTask $name
    $null = Install-ActivityHook $port
    if ($url -and $url -ne 'about:blank') { $null = Install-ActivityHookStable $port }
    Ensure-Panel $false
    return @{ ok = $true; name = $name; port = $port; pid = $p.Id; reused = $false; mode = $(if ($headless) { 'headless' } else { 'headful' }); profile = $prof; downloads = $dlDir }
    }
    finally { Exit-FarmLock $lock }
}

function Farm-Touch([string]$name) {
    # 拿不到锁就不写（超时后照写 = 无锁裸写，会把刚起来的实例条目覆盖掉）；Farm-Start 持锁调这里是同线程重入，不堵
    $lock = Enter-FarmLock 15000
    if (-not $lock) { return $false }
    try {
        $list = @()
        $now = (Get-Date).ToString('s')
        foreach ($i in (Get-FarmInstances)) {
            if ([string]$i.name -eq $name) { $i | Add-Member -NotePropertyName lastUsedAt -NotePropertyValue $now -Force }
            $list += $i
        }
        Update-FarmFile @{} -Instances @($list)
    }
    finally { Exit-FarmLock $lock }
    return $true
}

function Farm-Goto([string]$name, [string]$url) {
    $item = Get-FarmItem $name
    if (-not $item) { return @{ ok = $false; error = ('没有这个实例：' + $name + '（先 farm open）') } }
    $port = [int]$item.port
    if (-not (Test-CdpReady $port)) { return @{ ok = $false; error = '实例没在跑（先 farm open ' + $name + '）' } }
    $pg = Get-CdpPage $port
    $null = Invoke-CdpWs $pg.webSocketDebuggerUrl 'Page.navigate' @{ url = $url }
    Farm-Touch $name
    return @{ ok = $true; name = $name; port = $port; url = $url }
}

function Farm-TabNew([string]$name, [string]$url) {
    $item = Get-FarmItem $name
    if (-not $item) { return @{ ok = $false; error = ('没有这个实例：' + $name + '（先 farm open）') } }
    $port = [int]$item.port
    if (-not (Test-CdpReady $port)) { return @{ ok = $false; error = '实例没在跑（先 farm open ' + $name + '）' } }
    if (-not $url) { $url = 'about:blank' }
    $v = Get-CdpJson ('http://127.0.0.1:' + $port + '/json/version')
    $r = Invoke-CdpWs $v.webSocketDebuggerUrl 'Target.createTarget' @{ url = $url }
    Farm-Touch $name
    return @{ ok = $true; name = $name; port = $port; url = $url; targetId = [string]$r.targetId }
}

# ── 登录闸门（回吸自内部线 2026-11-26）────────────────────────────────
# 默认流程：登录态 → 有头 → 登录成功才收纳 → 无头。
# 已有登录态（profile 里的 cookie 还有效）不打扰，直接无头跑；判到停在登录页才切有头等人登，
# 登完自动转回无头收纳。登录没成功就不算收纳：窗口留着有头等，同时写一条告警。
# 判据全自动（零配置）：看页面本身（可见密码框 / 登录类网址 / 标题正文登录字样），不看人填的正则。

function Get-LoginSignals([int]$port) {
    # 抓三个信号：可见密码框 / 网址像不像登录路径 / 标题正文像不像登录页 + 正文长度
    if (-not (Test-CdpReady $port)) { return $null }
    $page = Get-CdpPage $port
    if (-not $page) { return $null }
    $js = "(function(){try{var pw=0,x=document.querySelectorAll('input[type=password]');for(var i=0;i<x.length;i++){if(x[i].getClientRects().length>0)pw++;}var t=(document.body&&document.body.innerText)||'';var head=(document.title||'')+' '+t.slice(0,300);var lw=/(登录|登陆|扫码|sign\s*in|log\s*in|login|sso)/i.test(head)?1:0;return JSON.stringify({pw:pw,ttl:String(document.title||'').slice(0,80),len:t.length,lw:lw,url:String(location.href),rs:String(document.readyState)});}catch(e){return JSON.stringify({err:String(e)});}})()"
    try {
        $r = Invoke-CdpWs $page.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $js; returnByValue = $true } 8
        $raw = [string]$r.result.value
        if (-not $raw) { return $null }
        $o = $raw | ConvertFrom-Json
        if ($o.PSObject.Properties['err'] -and $o.err) { return $null }
        return @{
            url         = [string]$o.url
            hasPassword = ([int]$o.pw -ge 1)
            loginWord   = ([int]$o.lw -eq 1)
            textLen     = [int]$o.len
            title       = [string]$o.ttl
            ready       = [string]$o.rs
        }
    }
    catch { return $null }
}

function Test-LoginSignals($sig) {
    # 未登录判定（全自动，零配置）：
    # ① 页面有可见密码框 → 要登录（业务页面几乎不会有，最硬的一条）
    # ② 网址落在 login/sso/passport/oauth/auth 路径且正文不到 3000 字 → 要登录（扫码登录页没有密码框，靠这条兜住）
    # ③ 标题/正文出现登录字样且正文不到 600 字 → 要登录
    if (-not $sig) { return $false }
    if ($sig.hasPassword) { return $true }
    $u = [string]$sig.url
    if (-not $u) { return $false }
    if ($u -like 'about:*' -or $u -like 'chrome://*' -or $u -like 'edge://*' -or $u -like 'devtools://*') { return $false }
    if ($u -match '(?i)(/|\.|=)(login|logon|signin|sign_in|sign-in|sso|passport|oauth|auth|unified)([/.?&=#]|$)' -and $sig.textLen -lt 3000) { return $true }
    if ($sig.loginWord -and $sig.textLen -lt 600) { return $true }
    return $false
}

function Get-LoginGateConfig($item) {
    # 只留「关不关」；判据全自动，不需要人配正则
    $on = $true
    if ($env:BROWSER_POOL_LOGIN_GATE -eq '0' -or $env:BROWSER_POOL_LOGIN_GATE -eq 'off') { $on = $false }
    if ($item -and $null -ne $item.loginGate) { $on = [bool]$item.loginGate }
    return @{ on = $on }
}

function Set-FarmLoginPending([string]$name, [bool]$pending, [bool]$desiredHeadless = $true) {
    # 等登录是「临时状态」，不能污染实例的期望模式：切有头时只打标记 loginPending=true，
    # 期望模式存 loginDesiredHeadless；登录成功后清掉标记、按期望模式收纳（无头）。
    $lock = Enter-FarmLock 15000
    if (-not $lock) { return $false }
    try {
        $list = @(Get-FarmInstances)
        $found = $false
        foreach ($x in $list) {
            if ([string]$x.name -ne $name) { continue }
            $found = $true
            if ($pending) {
                $x | Add-Member -NotePropertyName loginPending -NotePropertyValue $true -Force
                $x | Add-Member -NotePropertyName loginDesiredHeadless -NotePropertyValue $desiredHeadless -Force
            }
            else {
                $null = $x.PSObject.Properties.Remove('loginPending')
                $null = $x.PSObject.Properties.Remove('loginDesiredHeadless')
            }
        }
        if ($found) { Update-FarmFile @{} -Instances @($list) }
        return $found
    }
    finally { Exit-FarmLock $lock }
}

function Set-FarmUrl([string]$name, [string]$url) {
    # 登录成功后把业务页地址写回登记：登记里若留着登录页地址，下次重开会先打开登录页，
    # 闸门一看有密码框就判「未登录」又弹窗
    if ($url -notlike 'http*') { return $false }
    $lock = Enter-FarmLock 15000
    if (-not $lock) { return $false }
    try {
        $list = @(Get-FarmInstances)
        $found = $false
        foreach ($x in $list) {
            if ([string]$x.name -ne $name) { continue }
            $found = $true
            if ([string]$x.url -ne $url) { $x | Add-Member -NotePropertyName url -NotePropertyValue $url -Force }
        }
        if ($found) { Update-FarmFile @{} -Instances @($list) }
        return $found
    }
    finally { Exit-FarmLock $lock }
}

function Set-FarmHeadless([string]$name, [bool]$headless) {
    # 登录态要留住就必须有头：会话 cookie 不随关闭保留，关了就得重登
    $lock = Enter-FarmLock 15000
    if (-not $lock) { return $false }
    try {
        $list = @(Get-FarmInstances)
        $found = $false
        foreach ($x in $list) {
            if ([string]$x.name -ne $name) { continue }
            $found = $true
            $x | Add-Member -NotePropertyName headless -NotePropertyValue $headless -Force
        }
        if ($found) { Update-FarmFile @{} -Instances @($list) }
        return $found
    }
    finally { Exit-FarmLock $lock }
}

function Get-CurrentPageUrl([int]$port) {
    try {
        $p = Get-CdpPage $port
        if ($p) { return [string]$p.url }
    } catch { }
    return ''
}

function Invoke-FarmLoginGate([string]$name, [int]$timeoutSec = 600) {
    # 只在 Farm-Start 的锁外调用（内部会 Stop/Start，各自加锁）。
    # 返回 stage：logged-in / collected / login-timeout / gate-off / no-cdp / headful-restart-failed / headless-restart-failed
    $item = Get-FarmItem $name
    if (-not $item) { return @{ ok = $true; stage = 'no-instance' } }
    $cfg = Get-LoginGateConfig $item
    if (-not $cfg.on) { return @{ ok = $true; stage = 'gate-off' } }
    $port = [int]$item.port
    if (-not (Test-CdpReady $port)) { return @{ ok = $true; stage = 'no-cdp' } }
    Dbg ('gate enter name=' + $name + ' port=' + $port)

    # 刚起时页面可能还在 about:blank 或没渲染完：等最多 15 秒再判，避免把「还没加载」当成「已登录」。
    # 但「没有任何业务页可等」（open 没给网址、登记里也没有）时 about:blank 不可能是登录页，直接判，别白等 15 秒
    $knownTarget = $false
    if ($item -and [string]$item.url -and ([string]$item.url -ne 'about:blank')) { $knownTarget = $true }
    $sig = $null
    $waitUrl = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $waitUrl) {
        $sig = Get-LoginSignals $port
        if ($sig -and $sig.url -and $sig.url -notlike 'about:*') { break }
        if ($sig -and $sig.url -like 'about:*' -and -not $knownTarget) { break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $sig) { $sig = @{ url = ''; hasPassword = $false; loginWord = $false; textLen = 0; title = ''; ready = '' } }
    $url = [string]$sig.url
    # 浏览器可能停在侧栏/新标签页（chrome-untrusted://、chrome://）：这种页面对登录态一无所知，
    # 先导航回登记里的业务页再判（无头重开后停在 chrome://new-tab-page 会被当成已登录，来回弹窗）
    if ($url -notlike 'http*' -and $item -and ([string]$item.url) -like 'http*') {
        try {
            $pg0 = Get-CdpPage $port
            if ($pg0) {
                $null = Invoke-CdpWs $pg0.webSocketDebuggerUrl 'Page.navigate' @{ url = [string]$item.url } 15
                Start-Sleep -Seconds 3
                $sig2n = Get-LoginSignals $port
                if ($sig2n) { $sig = $sig2n; $url = [string]$sig2n.url }
            }
        } catch { }
    }
    $pending = [bool]$item.loginPending
    $desiredHeadless = $true
    if ($null -ne $item.loginDesiredHeadless) { $desiredHeadless = [bool]$item.loginDesiredHeadless }
    elseif ($null -ne $item.headless) { $desiredHeadless = [bool]$item.headless }
    if (-not (Test-LoginSignals $sig)) {
        # 已登录。上次等登录留下的有头窗口（loginPending=true）在这里收尾：登录成功就收纳成无头。
        Dbg ('gate judged logged-in url=' + $url)
        $mode0 = Get-BrowserMode $port
        if ($pending -and $desiredHeadless -and $mode0 -eq 'headful') {
            W-Ok ('登录态正常（' + $url + '）→ 转回无头收纳')
            $null = Farm-Stop $name
            for ($i = 0; $i -lt 40; $i++) { if (-not (Test-PortOpen $port 200)) { break }; Start-Sleep -Milliseconds 250 }
            $r5 = Farm-Start $name $url $true
            if (-not $r5.ok) { W-Bad ('转无头失败：' + $r5.error); return @{ ok = $false; stage = 'headless-restart-failed'; error = $r5.error } }
            $null = Set-FarmLoginPending $name $false
            $null = Add-Alert $name 'info' '登录成功，已转无头收纳'
            W-Ok ('已收纳：端口 ' + $r5.port + '（无头）')
            return @{ ok = $true; stage = 'collected'; url = $url; port = [int]$r5.port; mode = 'headless' }
        }
        if ($pending) { $null = Set-FarmLoginPending $name $false }
        return @{ ok = $true; stage = 'logged-in'; url = $url }
    }

    $mode = Get-BrowserMode $port
    # 打「等登录」标记：期望模式另存，不污染 headless 本身（切有头只是临时状态）
    Dbg ('gate judged LOGIN-NEEDED url=' + $url + ' mode=' + $mode + ' hasPassword=' + $sig.hasPassword)
    $null = Set-FarmLoginPending $name $true $desiredHeadless
    W-Title '登录安检：未登录'
    W-Warn ('当前停在登录页：' + $url)
    W-Info '规矩：先有头让你登，登录成功后才转无头收纳（登完自动接上，不用管循环）'
    # 告警里的网址也遮 query/fragment：alerts.jsonl 不受 farm log 开关和轮转管，原文带 token 就是裸泄（独立审查揪出）
    $null = Add-Alert $name 'warn' ('需要登录：' + (Get-MaskedUrl $url) + '（已切到有头窗口等你登录，登完自动转无头）')

    if ($mode -eq 'headless') {
        W-Info '当前是无头实例 → 关闭并用同一 profile 以有头重开（登录态不丢），然后把窗口弹到你面前'
        $null = Farm-Stop $name
        for ($i = 0; $i -lt 40; $i++) { if (-not (Test-PortOpen $port 200)) { break }; Start-Sleep -Milliseconds 250 }
        $r2 = Farm-Start $name $url $false
        if (-not $r2.ok) { W-Bad ('切有头失败：' + $r2.error); return @{ ok = $false; stage = 'headful-restart-failed'; error = $r2.error } }
        $port = [int]$r2.port
    }
    # 只在「首次弹出」时把窗口摆到前台；已经在等登录（loginPending=true）就不再反复抢前台——
    # 循环每轮都调闸门，每调一次就抢一次焦点的话，人没法干别的
    $alreadyWaiting = $false
    if ($item -and $null -ne $item.loginPending) { $alreadyWaiting = [bool]$item.loginPending }
    if ($alreadyWaiting) {
        W-Info '窗口之前已经弹过、正在等你登录：本轮不再置顶，你登完自动继续'
    }
    else {
        $null = Show-BrowserWindow $port
        W-Ok '登录窗口已到前台：请在这个 Chrome 窗口里登录（后台每 3 秒探一次，登完自动继续）'
    }

    $t0 = Get-Date
    $lastNote = Get-Date
    while ($true) {
        Start-Sleep -Seconds 3
        if (-not (Test-CdpReady $port)) {
            W-Warn '登录过程中浏览器不见了 → 按有头重拉一次'
            $r3 = Farm-Start $name $url $false
            if (-not $r3.ok) { W-Bad ('重拉失败：' + $r3.error); return @{ ok = $false; stage = 'chrome-lost'; error = $r3.error } }
            $port = [int]$r3.port
            $null = Show-BrowserWindow $port
            continue
        }
        $sig2 = Get-LoginSignals $port
        if (-not $sig2) { continue }
        $u = [string]$sig2.url
        if (-not (Test-LoginSignals $sig2)) {
            W-Ok ('登录成功（当前页 ' + $u + '）')
            $url = $u
            # 业务页写回登记，避免下次重开又打开登录页被再判一次「未登录」
            if ($u -like 'http*') { $null = Set-FarmUrl $name $u }
            break
        }
        if ($timeoutSec -gt 0 -and ((Get-Date) - $t0).TotalSeconds -ge $timeoutSec) {
            W-Bad ('等登录超时 ' + $timeoutSec + ' 秒：窗口保持有头，登录后再 farm open / farm login 一次')
            $null = Add-Alert $name 'error' ('登录超时 ' + $timeoutSec + ' 秒，仍停在登录页：' + (Get-MaskedUrl $u))
            return @{ ok = $false; stage = 'login-timeout'; url = $u; port = $port; mode = 'headful' }
        }
        if (((Get-Date) - $lastNote).TotalSeconds -ge 60) {
            $mins = [int]((Get-Date) - $t0).TotalSeconds / 60
            W-Info ('仍在等登录（已等 ' + $mins + ' 分钟，窗口不抢前台，你登完自动继续）')
            $lastNote = Get-Date
        }
    }

    # 登录成功 → 转回无头收纳。
    # 登录态是持久 cookie：关掉浏览器再用同一 profile 无头重开，页面直接进业务页，登录态不丢。
    # 前提是重开必须用「登录后的业务页地址」：登记里若存的是登录页，重开又停在登录页 → 判未登录 → 来回弹窗。
    # （另一个前提：Farm-Stop 走 CDP Browser.close 优雅关闭让 cookie 落盘，强杀会丢登录态）
    Start-Sleep -Seconds 2
    $null = Set-FarmLoginPending $name $false
    $wantHeadless = $desiredHeadless
    if (-not $wantHeadless) {
        $null = Set-FarmHeadless $name $false
        W-Ok '这个实例登记为有头：保持有头继续'
        return @{ ok = $true; stage = 'logged-in'; url = $url; port = $port; mode = 'headful' }
    }
    W-Info ('登录成功 → 转回无头收纳（重开用业务页 ' + $url + '）')
    $null = Farm-Stop $name
    for ($i = 0; $i -lt 40; $i++) { if (-not (Test-PortOpen $port 200)) { break }; Start-Sleep -Milliseconds 250 }
    $r4 = Farm-Start $name $url $true
    if (-not $r4.ok) { W-Bad ('转无头失败：' + $r4.error); return @{ ok = $false; stage = 'headless-restart-failed'; error = $r4.error } }
    # 收纳后自检：万一登录态没带过去，别静默死循环，直接退回有头让人登
    Start-Sleep -Seconds 5
    $sig5 = Get-LoginSignals ([int]$r4.port)
    if ($sig5 -and (Test-LoginSignals $sig5)) {
        W-Warn ('转无头后仍停在登录页（' + [string]$sig5.url + '）：登录态没带过去，退回有头等你登')
        $null = Farm-Stop $name
        $r6 = Farm-Start $name $url $false
        if ($r6.ok) { $null = Show-BrowserWindow ([int]$r6.port) }
        return @{ ok = $false; stage = 'login-lost-after-collect'; url = $url; port = [int]$r6.port; mode = 'headful' }
    }
    $null = Add-Alert $name 'info' '登录成功，已转无头收纳'
    W-Ok ('已收纳：端口 ' + $r4.port + '（无头，登录态已验证）')
    return @{ ok = $true; stage = 'collected'; url = $url; port = [int]$r4.port; mode = 'headless' }
}

function Get-WebAppFile { return (Join-Path $Script:HomeDir 'webapps.json') }

function Get-WebApps {
    $f = Get-WebAppFile
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    try {
        $d = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        return @($d.apps)
    }
    catch { return @() }
}

function Test-UrlSameSite([string]$tabUrl, [string]$wantUrl) {
    # 平台常把深链重定向到首页（如 /a/b/c/detail → /），所以同域 + 路径互为前缀就算同一后台
    if (-not $tabUrl -or -not $wantUrl) { return $false }
    try { $a = [uri]$tabUrl; $b = [uri]$wantUrl } catch { return $false }
    if ($a.Host -ne $b.Host) { return $false }
    $pa = $a.AbsolutePath; $pb = $b.AbsolutePath
    if ($pa -eq $pb) { return $true }
    if ($pa -eq '/' -or $pb -eq '/') { return $true }
    if ($pa.StartsWith($pb) -or $pb.StartsWith($pa)) { return $true }
    return $false
}

function Get-AppsPayload {
    # 后台入口表 + 每个后台当前状态（实例在不在跑 / 页签是不是已经开着）
    $farmRows = @()
    foreach ($i in (Get-FarmInstances)) {
        $port = [int]$i.port
        $live = Test-CdpReady $port
        $tabs = @()
        if ($live) { $tabs = @(Get-FarmTabList $port) }
        $farmRows += [pscustomobject]@{ name = [string]$i.name; port = $port; live = $live; tabs = $tabs }
    }
    $out = @()
    foreach ($a in (Get-WebApps)) {
        $inst = [string]$a.instance
        $url = [string]$a.url
        $row = @($farmRows | Where-Object { $_.name -eq $inst }) | Select-Object -First 1
        $isOpen = $false
        if ($row -and $row.live) {
            foreach ($t in @($row.tabs)) {
                if (Test-UrlSameSite ([string]$t.网址) $url) { $isOpen = $true; break }
            }
        }
        $out += [pscustomobject]@{
            app = [string]$a.app; skill = [string]$a.skill; instance = $inst; url = $url
            port = $(if ($row) { [int]$row.port } else { 0 })
            live = $(if ($row) { [bool]$row.live } else { $false })
            open = $isOpen
            tabs = $(if ($row -and $row.live) { @($row.tabs | ForEach-Object { [string]$_.网址 }) } else { @() })
        }
    }
    return $out
}

function Open-WebApp([string]$appName) {
    $a = @(Get-WebApps | Where-Object { [string]$_.app -eq $appName }) | Select-Object -First 1
    if (-not $a) { return @{ ok = $false; error = ('入口表里没有：' + $appName) } }
    $inst = [string]$a.instance
    $url = [string]$a.url
    $item = Get-FarmItem $inst
    if (-not $item) { return @{ ok = $false; error = ('浏览器实例没登记：' + $inst + '（先 farm open ' + $inst + '）') } }
    if (-not (Test-CdpReady ([int]$item.port))) {
        $st = Farm-Start $inst $url
        if (-not $st.ok) { return @{ ok = $false; error = $st.error } }
        Start-Sleep -Milliseconds 800
        $null = Farm-TabNew $inst $url
        return @{ ok = $true; app = $appName; instance = $inst; port = [int]$st.port; url = $url; started = $true }
    }
    $r = Farm-TabNew $inst $url
    if (-not $r.ok) { return @{ ok = $false; error = $r.error } }
    return @{ ok = $true; app = $appName; instance = $inst; port = [int]$r.port; url = $url; started = $false }
}

function Farm-Stop([string]$name) {
    $item = Get-FarmItem $name
    if (-not $item) { W-Warn ('没有登记过这个实例：' + $name); return 4 }
    $port = [int]$item.port
    # 关之前把页面里攒着的事件冲进日志：浏览器一死这些事件就没了，末段的操作会凭空消失
    try { $null = Drain-FarmActivity -OnlyName $name } catch { }
    $killed = Stop-BrowserByPort $port (Get-FarmId $name)
    # 登记保留（端口不变，下次还用它）：不再把读出来的表原样写回去——
    # 那次重写没改任何字段，只会多一次「读旧表写回」的竞态窗口（独立审查指出）
    if ($killed -gt 0) { W-Ok ('已关 ' + $name + '（端口 ' + $port + '）') } else { W-Info ($name + ' 本来就没在跑（端口 ' + $port + '）') }
    return 0
}

function Farm-Forget([string]$name) {
    # 读改写拿锁，理由同 New-FarmTask
    $lock = Enter-FarmLock 15000
    if (-not $lock) { W-Bad '另一个进程正占用实例表，稍后重试'; return 2 }
    try {
        $list = @(Get-FarmInstances | Where-Object { [string]$_.name -ne $name })
        Update-FarmFile @{} -Instances @($list)
    }
    finally { Exit-FarmLock $lock }
    W-Ok ('已从登记表移除：' + $name + '（profile 目录还留着，登录态不丢）')
    return 0
}

# ---------- 自动收编开关：只对明确列入名单的端口生效（2026-11-20） ----------
function Get-FarmAutoAdoptPorts {
    $d = @()
    $f = Get-FarmFile
    if (Test-Path -LiteralPath $f) {
        try {
            $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j.PSObject.Properties['autoAdoptPorts'] -and $j.autoAdoptPorts) { $d = @($j.autoAdoptPorts | ForEach-Object { [int]$_ }) }
        } catch { }
    }
    return $d
}

function Save-FarmAutoAdoptPorts($ports) {
    Update-FarmFile @{ autoAdoptPorts = @($ports | ForEach-Object { [int]$_ }) }
}

# ---------- 收纳守护：强制开启（watchEnabled），白名单跳过，空闲回收 ----------
function Get-FarmWatchEnabled {
    # 默认 true：Agent 版强制收纳，关掉要显式 farm watch off
    $f = Get-FarmFile
    if (Test-Path -LiteralPath $f) {
        try {
            $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j.PSObject.Properties['watchEnabled'] -and $null -ne $j.watchEnabled) { return [bool]$j.watchEnabled }
        } catch { }
    }
    return $true
}

function Set-FarmWatchEnabled([bool]$on) {
    Update-FarmFile @{ watchEnabled = $on }
}

function Get-WatchProcById([int]$id) {
    # pid 文件里的号可能被系统复用给别的程序。核「这真的是本脚本的守护」：
    # powershell 进程 + 命令行里带本脚本路径 + watch + run 字样才算
    try {
        $pi = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $id) -ErrorAction SilentlyContinue
        if (-not $pi) { return $null }
        $cl = [string]$pi.CommandLine
        if ($cl -and $cl.Contains([string]$PSCommandPath) -and ($cl -match 'watch') -and ($cl -match 'run')) { return $pi }
    } catch { }
    return $null
}

function Test-WatchAlive {
    $pf = Join-Path $Script:HomeDir 'logs\watch.pid'
    if (-not (Test-Path -LiteralPath $pf)) { return 0 }
    $oldPid = 0
    try { $oldPid = [int](([System.IO.File]::ReadAllText($pf)).Trim()) } catch { }
    # 核身份不核存在：pid 被复用时不算守护活着，否则没人再拉新守护，回收/收纳静默停摆
    if ($oldPid -gt 0) {
        if (Get-WatchProcById $oldPid) { return $oldPid }
    }
    return 0
}

function Start-WatchDaemon {
    # 起后台守护（已有一个在跑就不重复起）
    Ensure-Dir (Join-Path $Script:HomeDir 'logs')
    $stopF = Join-Path $Script:HomeDir 'logs\watch.stop'
    # 先撤停止标记再判活：off 刚写下的 stop 文件若不撤，还活着的守护会照着它退出，
    # 随后的 farm 命令再拉一个新的——窗口期内就是两个守护（实测 T15b 数出 2）
    if (Test-Path -LiteralPath $stopF) { Remove-Item -LiteralPath $stopF -Force -ErrorAction SilentlyContinue }
    # ① pid 文件里的号核过身份有效就直接认（多数据目录共用同一份脚本时不乱认领别家的守护）
    $alive = Test-WatchAlive
    if ($alive -gt 0) { return $alive }
    # ② 文件失效（号被顶掉/手改坏）时按命令行找现存守护认领，并把 pid 文件刷新成它的：
    #    只信文件会把活守护当死的又起一个，文件和真守护从此脱钩，按文件杀永远杀错（实测收尾漏守护）
    try {
        $mine = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains([string]$PSCommandPath) -and ($_.CommandLine -match 'watch') -and ($_.CommandLine -match 'run') })
        if ($mine.Count -gt 0) {
            [System.IO.File]::WriteAllText((Join-Path $Script:HomeDir 'logs\watch.pid'), ([string]$mine[0].ProcessId), $Script:Utf8NoBom)
            return [int]$mine[0].ProcessId
        }
    } catch { }
    # 路径内嵌引号，防路径带空格被截断
    $pa = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $Script:DfPath + '"'), 'farm', 'watch', 'run')
    $pr = Start-Process -FilePath 'powershell.exe' -ArgumentList $pa -WindowStyle Hidden -PassThru
    [System.IO.File]::WriteAllText((Join-Path $Script:HomeDir 'logs\watch.pid'), ([string]$pr.Id), $Script:Utf8NoBom)
    return $pr.Id
}

function Ensure-Watch {
    # 强制收纳的入口：任何 farm 操作都确保守护在跑（除非 farm watch off 显式关了总开关）
    # 静默失败：收纳是保障能力，不能因为它起不来挡住业务命令
    try {
        if (-not (Get-FarmWatchEnabled)) { return }
        $null = Start-WatchDaemon
    } catch { }
}

function Get-FarmWatchAdopt {
    # 收纳模式（watchAdopt）三态：
    #   see    = 默认：非白名单的外部浏览器纳管（看得见、不杀、面板能管）
    #   strong = 非白名单的外部浏览器出现就强收编转正（kill 自起 → 池子 profile 同端口重起 → 带回首页）
    #            给 Agent 专机用；共机上会误杀其它工具的长驻浏览器，慎开
    #   off    = 守护只做回收+清理，不收纳（测试环境/纯自用模式）
    # 兼容：老配置里的 true→see、false→off
    $v = 'see'
    $f = Get-FarmFile
    if (Test-Path -LiteralPath $f) {
        try {
            $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j.PSObject.Properties['watchAdopt'] -and $null -ne $j.watchAdopt) {
                $raw = ([string]$j.watchAdopt).ToLower()
                if ($raw -eq 'true') { $v = 'see' }
                elseif ($raw -eq 'false') { $v = 'off' }
                elseif (@('see', 'strong', 'off') -contains $raw) { $v = $raw }
            }
        } catch { }
    }
    return $v
}

function Farm-Watch([string]$mode) {
    $stopF = Join-Path $Script:HomeDir 'logs\watch.stop'
    if ($mode -eq 'off' -or $mode -eq 'stop') {
        Ensure-Dir (Join-Path $Script:HomeDir 'logs')
        Set-FarmWatchEnabled $false
        [System.IO.File]::WriteAllText($stopF, (Get-Date).ToString('o'), $Script:Utf8NoBom)
        W-Ok '收纳守护已关（总开关 watchEnabled=false，之后的 farm 命令不会再拉起）'
        W-Info '重新开：farm watch on'
        return 0
    }
    if ($mode -eq 'on' -or $mode -eq '' -or $mode -eq 'start') {
        Set-FarmWatchEnabled $true
        $pidNew = Start-WatchDaemon
        $ports = @(Get-FarmAutoAdoptPorts)
        W-Ok ('收纳守护已开（PID ' + $pidNew + '），强制纳管名单外的带端口浏览器；强收编名单：' + ($(if ($ports.Count) { $ports -join ',' } else { '空（只纳管不杀）' })))
        W-Info '白名单跳过：farm whitelist 9333,9444    停止：farm watch off'
        return 0
    }
    if ($mode -and $mode -match '^[\d,]+$') {
        Save-FarmAutoAdoptPorts @($mode -split ',' )
        Set-FarmWatchEnabled $true
        $null = Start-WatchDaemon
        W-Ok ('强收编名单已保存并生效：' + $mode + '（名单内的端口出现就整份收编，需重登一次）')
        return 0
    }
    if ($mode -eq 'run') {
        # 守护本体（被后台调起时走这里）：纳管外部浏览器 + 回收空闲实例/标签页
        Ensure-Dir (Join-Path $Script:HomeDir 'logs')
        if (Test-Path -LiteralPath $stopF) { Remove-Item -LiteralPath $stopF -Force -ErrorAction SilentlyContinue }
        $log = Join-Path $Script:HomeDir 'logs\watch.log'
        # 启动/停止两行落盘也要兜底：这里在主循环 try/catch 之外，撞一次日志文件锁守护就秒崩，
        # 之后的 farm 命令又拉一个新的，窗口期内好几个守护并存（实测 T15b 数出 3）
        try { Add-Content -Path $log -Value ('[' + (Get-Date).ToString('s') + '] 守护启动，收纳模式：' + (Get-FarmWatchAdopt) + '，强收编名单：' + ($(if (@(Get-FarmAutoAdoptPorts).Count) { @(Get-FarmAutoAdoptPorts) -join ',' } else { '空' }))) -Encoding UTF8 } catch { }
        while ($true) {
            if (Test-Path -LiteralPath $stopF) { break }
            # 家目录没了（测试清理 / 用户手删数据目录）就退：stop 文件跟着目录一起消失的话，
            # 只认 stop 文件的守护会变成没人管得了的野进程，每跑一轮自检就漏一个（实测连漏三个）
            if (-not (Test-Path -LiteralPath $Script:HomeDir)) { break }
            # 登记表 farm.json 没了也退：目录被删时守护可能正锁着 watch.log 让目录删不净剩个壳，
            # 目录还在但核心数据没了，继续跑就是守着一具空壳（实测漏一个）
            if (-not (Test-Path -LiteralPath (Get-FarmFile))) { break }
            # 每轮兜底：一轮里的任何异常（日志文件被并发写着、WMI 抽风）都不许把守护整个带走——
            # 守护一崩，回收/纳管全停，下一次 farm 命令才重启，中间就是无人区
            # （实测：实例被关了、回收行没落笔，watch.log 里只剩下一轮的「守护启动」）
            try {
                $adoptMode = Get-FarmWatchAdopt
                if ($adoptMode -ne 'off') {
                    $pl = @(Get-FarmAutoAdoptPorts)
                    foreach ($r in @(Get-ExternalBrowsers)) {
                        if ($r.excluded -or $r.managed) { continue }
                        if ($adoptMode -eq 'strong' -or ($pl -contains $r.port)) {
                            # strong 模式或命中强收编名单：整份收编转正（关掉自起 → 池子 profile 同端口重起，要重登一次）
                            Add-Content -Path $log -Value ('[' + (Get-Date).ToString('s') + '] ' + $(if ($adoptMode -eq 'strong') { 'strong 模式' } else { '命中名单' }) + '，收编端口 ' + $r.port) -Encoding UTF8
                            $null = Farm-Adopt ([string]$r.port)
                        } else {
                            # 名单外（see 模式）：直接纳管（不杀、不换 profile，登录态保留，立刻能 park/关）
                            $att = Farm-Attach ([int]$r.port)
                            if ($att) {
                                Add-Content -Path $log -Value ('[' + (Get-Date).ToString('s') + '] 已纳管端口 ' + $r.port + ' → ' + $att.name + '（可 park / 关闭）') -Encoding UTF8
                            }
                        }
                    }
                }
                $null = Farm-DetachStale
                $null = Invoke-FarmRecycleSweep $true
            }
            catch {
                try { Add-Content -Path $log -Value ('[' + (Get-Date).ToString('s') + '] 守护一轮异常（已跳过继续）：' + $_.Exception.Message) -Encoding UTF8 } catch { }
            }
            Start-Sleep -Seconds 3
        }
        try { Add-Content -Path $log -Value ('[' + (Get-Date).ToString('s') + '] 守护停止') -Encoding UTF8 } catch { }
        return 0
    }
    W-Bad ('不认识的 watch 参数：' + $mode + '（on / off / 端口名单）')
    return 4
}

function Farm-Attach([int]$port) {
    # 纳管：把外部浏览器直接登记进池子，不杀进程、不换 profile，登录态原样保留
    $info = @(Get-ExternalBrowsers) | Where-Object { [int]$_.port -eq $port } | Select-Object -First 1
    if (-not $info) { return $null }
    $nm = '外部' + $port
    try {
        $pg = @(Get-CdpPages $port | Where-Object { $_.url -and $_.url -notmatch '^(devtools|chrome|about|edge)' } | Select-Object -First 1)
        if ($pg.Count -gt 0) {
            $t = [string]$pg[0].title
            if ($t) {
                $t = ($t -replace '[\\/:*?"<>|]', ' ').Trim()
                if ($t.Length -gt 16) { $t = $t.Substring(0, 16) }
                $t = $t.Trim()
                if ($t) { $nm = $t }
            }
        }
    } catch { }
    # 读改写整段拿锁：不拿锁时「读到旧表 → 并发的 farm open 刚登记 → 写回旧表+外部行」会把
    # 刚登记的实例行顶掉（实测：close 报「没有登记」，守护再纳管成外部行，端口全乱）
    $lock = Enter-FarmLock 15000
    if (-not $lock) { return $null }
    try {
        $list = @(Get-FarmInstances)
        if (@($list | Where-Object { [int]$_.port -eq $port }).Count -gt 0) { return $null }
        $base = $nm
        $i = 2
        while (@($list | Where-Object { [string]$_.name -eq $nm }).Count -gt 0) { $nm = $base + $i; $i = $i + 1 }
        $item = [pscustomobject]@{ name = $nm; port = $port; headless = $false; lean = $false; external = $true; profile = [string]$info.profile; pid = [int]$info.pid; attachedAt = (Get-Date).ToString('s') }
        $list += $item
        Save-FarmInstances $list
    }
    finally { Exit-FarmLock $lock }
    try {
        $rec = @{ ts = (Get-Date).ToString('s'); name = $nm; task = ('纳管 · ' + $nm); taskId = ($nm + '#attach'); act = 'attach'; text = ('纳管外部实例 端口 ' + $port + '（登录态保留，可 park / 关闭）'); url = '' }
        Add-Content -Path (Join-Path $Script:HomeDir 'logs\activity.jsonl') -Value ($rec | ConvertTo-Json -Compress) -Encoding UTF8
    } catch { }
    return $item
}

function Farm-DetachStale {
    # 外部实例被关掉后自动从登记表移除。迟滞判定：连续 3 轮探测无响应才摘——
    # 只看一轮的话，调试口偶发抖一下的浏览器会被反复「摘了又纳管」（实测一台抖的浏览器 20 秒纳管 3 次，
    # watch.log 刷屏、farm list 里名字漂移）。摘除时写一行 watch.log，别让行消失得无声无息。
    # 读改写拿锁，同 Farm-Attach 的理由
    $lock = Enter-FarmLock 15000
    if (-not $lock) { return 0 }
    try {
        $list = @(Get-FarmInstances)
        $keep = @()
        $dropped = 0
        $changed = $false
        $logLines = @()
        foreach ($it in $list) {
            $isExt = $false
            try { $isExt = [bool]$it.external } catch { }
            if (-not $isExt) { $keep += $it; continue }
            $okD = $false
            try { $okD = [bool](Test-CdpReady ([int]$it.port)) } catch { }
            if ($okD) {
                try { if ([int]$it.missN -gt 0) { $it | Add-Member -NotePropertyName missN -NotePropertyValue 0 -Force; $changed = $true } } catch { }
                $keep += $it
            }
            else {
                $miss = 1
                try { $miss = [int]$it.missN + 1 } catch { }
                if ($miss -ge 3) {
                    $dropped++
                    $logLines += ('[' + (Get-Date).ToString('s') + '] 摘除外部实例 ' + $it.name + '（端口 ' + $it.port + ' 连续 ' + $miss + ' 轮无响应）')
                }
                else {
                    $it | Add-Member -NotePropertyName missN -NotePropertyValue $miss -Force
                    $changed = $true
                    $keep += $it
                }
            }
        }
        if ($changed -or $dropped -gt 0) { Save-FarmInstances $keep }
        foreach ($ln in $logLines) {
            foreach ($tryD in 1..3) { try { Add-Content -Path (Join-Path $Script:LogDir 'watch.log') -Value $ln -Encoding UTF8; break } catch { Start-Sleep -Milliseconds 200 } }
        }
        return $dropped
    }
    finally { Exit-FarmLock $lock }
}

# ---------- 空闲回收：实例超时关（保 profile），死 tab 超时关（保底留 1 页） ----------
function Get-FarmRecycleConfig {
    # idleMin：实例空闲几分钟关（0=关掉这层回收）；tabIdleMin：标签页几分钟没动静关（0=关掉）
    $cfg = @{ idleMin = 30; tabIdleMin = 15 }
    $f = Get-FarmFile
    if (Test-Path -LiteralPath $f) {
        try {
            $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j.PSObject.Properties['idleMin'] -and $null -ne $j.idleMin) { $cfg.idleMin = [int]$j.idleMin }
            if ($j.PSObject.Properties['tabIdleMin'] -and $null -ne $j.tabIdleMin) { $cfg.tabIdleMin = [int]$j.tabIdleMin }
        } catch { }
    }
    return $cfg
}

function Set-FarmRecycleConfig([int]$idleMin, [int]$tabIdleMin) {
    Update-FarmFile @{ idleMin = $idleMin; tabIdleMin = $tabIdleMin }
}

function Get-InstanceIdleMinutes {
    # 每个实例「几分钟没动静」= 距上次 lastUsedAt / 上次页面活动事件 的较大者
    # 活动日志只在面板服务活着时采集；所以 lastUsedAt（每次 open/goto/tabnew/task 都刷新）是兜底信号
    $map = @{}
    foreach ($it in @(Get-FarmInstances)) {
        $nm = [string]$it.name
        # 时间戳按优先级取，不是取最大：lastUsedAt 是「最后使用」信号（open/goto/tabnew/task 都刷新），
        # attachedAt / createdAt 只是它缺失时的兜底。取最大会让 backdate 的 lastUsedAt 被 createdAt 盖掉，
        # idle 永远≈0、回收永远不触发（实测踩过）
        $last = $null
        foreach ($k in @('lastUsedAt', 'attachedAt', 'createdAt')) {
            try {
                $v = [string]$it.$k
                if ($v) { $last = [datetime]::Parse($v); break }
            } catch { }
        }
        if ($last) { $map[$nm] = ((Get-Date) - $last).TotalMinutes } else { $map[$nm] = -1 }   # -1 = 没时间戳可判，保守不回收
    }
    $f = Join-Path $Script:HomeDir 'logs\activity.jsonl'
    if (Test-Path -LiteralPath $f) {
        try {
            foreach ($ln in @(Get-Content -LiteralPath $f -Tail 400 -Encoding UTF8)) {
                if (-not $ln) { continue }
                try {
                    $e = $ln | ConvertFrom-Json
                    $nm = [string]$e.name
                    if (-not $nm) { continue }
                    $t = [datetime]::Parse([string]$e.ts)
                    $idleMin = ((Get-Date) - $t).TotalMinutes
                    if ($idleMin -lt 0) { $idleMin = 0 }
                    if (-not $map.ContainsKey($nm) -or ($map[$nm] -gt $idleMin)) { $map[$nm] = $idleMin }
                } catch { }
            }
        } catch { }
    }
    return $map
}

function Test-PortClients([int]$port) {
    # 这个调试端口上有没有「别的进程」连着（CDP WebSocket / HTTP 客户端）——连着 = 任务正在驱动，绝不回收
    # 必须查 RemotePort 侧（客户端行，OwningProcess=连它的进程）并排除自己：
    # 查 LocalPort 会查到 Chrome 服务端行（无意义）；不排除自己则 sweep 前一步 Test-CdpReady
    # 留下的 HTTP keep-alive 连接会把实例永远误判成「忙碌」（实测踩过：回收从来没生效过）
    try {
        $rows = @(Get-NetTCPConnection -RemotePort $port -State Established -ErrorAction SilentlyContinue |
            Where-Object { [int]$_.OwningProcess -ne $PID })
        return ($rows.Count -gt 0)
    } catch { return $false }
}

function Write-FarmActivity([string]$name, [string]$taskName, [string]$taskId, [string]$act, [string]$text, [string]$url = '') {
    try {
        $dir = Join-Path $Script:HomeDir 'logs'
        Ensure-Dir $dir
        $rec = @{ ts = (Get-Date).ToString('s'); name = $name; task = $taskName; taskId = $taskId; act = $act; text = $text; url = $url }
        [System.IO.File]::AppendAllText((Join-Path $dir 'activity.jsonl'), (($rec | ConvertTo-Json -Compress) + "`n"), $Script:Utf8NoBom)
    } catch { }
}

function Invoke-FarmRecycleSweep([bool]$Quiet = $false) {
    # 回收一轮：先清死 tab（实例还活着），再关空闲实例。两个保底：有客户端连接的不动、没时间戳可判的不动
    $cfg = Get-FarmRecycleConfig
    $r = @{ closedInstances = @(); closedTabs = @(); skippedBusy = @() }
    $log = Join-Path $Script:HomeDir 'logs\watch.log'
    $idleMap = Get-InstanceIdleMinutes

    # ---- 标签页级回收：URL 在近 tabIdleMin 分钟没出现在活动日志里 → 关（about:blank / 内置页不关，保底留 1 页）----
    if ($cfg.tabIdleMin -gt 0) {
        $cut = (Get-Date).AddMinutes(-1 * $cfg.tabIdleMin)
        $recentUrls = @()       # 窗口内出现过的 (name → url集合)
        $recentByInst = @{}
        $f = Join-Path $Script:HomeDir 'logs\activity.jsonl'
        if (Test-Path -LiteralPath $f) {
            try {
                foreach ($ln in @(Get-Content -LiteralPath $f -Tail 400 -Encoding UTF8)) {
                    if (-not $ln) { continue }
                    try {
                        $e = $ln | ConvertFrom-Json
                        $t = [datetime]::Parse([string]$e.ts)
                        if ($t -lt $cut) { continue }
                        $nm = [string]$e.name; $u = [string]$e.url
                        if ($u -and $u -notmatch '^(about:|devtools|chrome|edge:)') {
                            if (-not $recentByInst.ContainsKey($nm)) { $recentByInst[$nm] = New-Object System.Collections.ArrayList }
                            [void]$recentByInst[$nm].Add($u)
                        }
                    } catch { }
                }
            } catch { }
        }
        foreach ($it in @(Get-FarmInstances)) {
            $isExtT = $false
            try { $isExtT = [bool]$it.external } catch { }
            if ($isExtT) { continue }   # 外部纳管的浏览器不是池子起的，自动关它的 tab = 赌它没用；要纳入生命周期先 farm adopt 转正
            # 等登录中的实例豁免：loginPending=true 的窗口正等人扫码/输密码，回收把它关了 = 白等
            try { if ([bool]$it.loginPending) { continue } } catch { }
            $port = [int]$it.port
            if (-not (Test-CdpReady $port)) { continue }
            # 保底一：端口上有客户端连接（任务正纯 CDP 驱动、不碰 farm 命令、页面也无事件）→ 一个 tab 都不动。
            # 没这道闸门时正被驱动的 tab 也会被当死页关掉，任务直接断（独立审查揪出）
            if (Test-PortClients $port) { $r.skippedBusy += [string]$it.name; continue }
            # 保底二（闸门）：实例整体近 tabIdleMin 分钟内被动过（open/goto/tabnew/task 或任何页面事件）就不清 tab
            # 没这个闸门的话，刚开出来还没产生事件的 tab（登录页、慢加载页）会被立刻误收
            $idleInst = -1.0
            if ($idleMap.ContainsKey([string]$it.name)) { $idleInst = [double]$idleMap[[string]$it.name] }
            if ($idleInst -lt $cfg.tabIdleMin) { continue }
            $tabs = @(Get-FarmTabList $port)
            if ($tabs.Count -le 1) { continue }
            $seen = @()
            if ($recentByInst.ContainsKey([string]$it.name)) { $seen = @($recentByInst[[string]$it.name]) }
            $kill = @()
            foreach ($tb in $tabs) {
                if ($tb.网址 -match '^(about:|devtools|chrome://|edge://)') { continue }
                $hot = $false
                foreach ($u in $seen) { if ((Test-UrlSameSite $u $tb.rawUrl) -or ($u -eq $tb.rawUrl)) { $hot = $true; break } }
                if (-not $hot) { $kill += $tb }
            }
            # 保底留 1 页：全都没动静时只关到剩 1 个
            if ((@($tabs).Count - @($kill).Count) -lt 1) { $kill = @($kill | Select-Object -First (@($tabs).Count - 1)) }
            $closedN = 0
            foreach ($tb in $kill) {
                if (Invoke-CdpPing ('http://127.0.0.1:' + $port + '/json/close/' + $tb.id)) { $closedN++ }
            }
            if ($closedN -gt 0) {
                Write-FarmActivity ([string]$it.name) (Get-FarmTaskName $it) (Get-FarmTaskId $it) 'recycle-tab' ('回收 ' + $closedN + ' 个空闲标签页（' + $cfg.tabIdleMin + ' 分钟没动静）') ''
                $r.closedTabs += ('' + $it.name + '×' + $closedN)
                # 日志写入带重试：watch.log 常被守护并发写着，撞一次锁就把整条 sweep 命令带崩（回收做了、行没记上）
                $msgT = '[' + (Get-Date).ToString('s') + '] 回收标签页：' + $it.name + ' 关 ' + $closedN + ' 个（剩 ' + (@(Get-FarmTabList $port).Count) + '）'
                $wroteT = $false
                foreach ($tryT in 1..3) { try { Add-Content -Path $log -Value $msgT -Encoding UTF8; $wroteT = $true; break } catch { Start-Sleep -Milliseconds 200 } }
                if (-not $wroteT) { try { $null = Add-Alert ([string]$it.name) 'warn' ('回收标签页日志写失败：' + $msgT) } catch { } }
            }
        }
    }

    # ---- 实例级回收：池子亲生的实例空闲超 idleMin 分钟且没有客户端连接 → 关进程（登记与 profile 都保留）----
    # 外部纳管的实例不自动回收：它不是池子起的，关了可能砸了别的工具的长驻任务；要纳入生命周期先 farm adopt 转正
    if ($cfg.idleMin -gt 0) {
        foreach ($it in @(Get-FarmInstances)) {
            $isExtI = $false
            try { $isExtI = [bool]$it.external } catch { }
            if ($isExtI) { continue }
            # 等登录中的实例豁免（loginPending=true）：有头窗口在等人登，空闲时长不该算「没人用」
            try { if ([bool]$it.loginPending) { continue } } catch { }
            $nm = [string]$it.name
            $port = [int]$it.port
            if (-not (Test-CdpReady $port)) { continue }
            if (Test-PortClients $port) { $r.skippedBusy += $nm; continue }
            $idle = 0.0
            if ($idleMap.ContainsKey($nm)) { $idle = [double]$idleMap[$nm] } else { continue }
            if ($idle -lt 0) { continue }             # 没时间戳可判，保守不动
            if ($idle -lt $cfg.idleMin) { continue }
            $killed = Stop-BrowserByPort $port (Get-FarmId $nm)
            if ($killed -gt 0) {
                Write-FarmActivity $nm (Get-FarmTaskName $it) (Get-FarmTaskId $it) 'recycle' ('空闲 ' + [int]$idle + ' 分钟，实例已回收（登录态保留在 profile）') ''
                $r.closedInstances += $nm
                # 同上：写日志带重试，别让一次文件锁把「已回收」变成查无此事
                $msgI = '[' + (Get-Date).ToString('s') + '] 回收实例：' + $nm + ' 空闲 ' + [int]$idle + ' 分钟已关（profile 保留）'
                $wroteI = $false
                foreach ($tryI in 1..3) { try { Add-Content -Path $log -Value $msgI -Encoding UTF8; $wroteI = $true; break } catch { Start-Sleep -Milliseconds 200 } }
                if (-not $wroteI) { try { $null = Add-Alert $nm 'warn' ('回收实例日志写失败：' + $msgI) } catch { } }
            }
        }
    }

    if (-not $Quiet) {
        if ($r.closedInstances.Count -gt 0) { W-Ok ('已关空闲实例：' + ($r.closedInstances -join '、')) }
        if ($r.closedTabs.Count -gt 0) { W-Ok ('已关空闲标签页：' + ($r.closedTabs -join '、')) }
        if (($r.closedInstances.Count -eq 0) -and ($r.closedTabs.Count -eq 0)) { W-Info ('这轮没得回收（忙碌跳过 ' + $r.skippedBusy.Count + ' 个）') }
    }
    return $r
}

# ---------- 自动收编：扫本机带调试端口的浏览器，可一键收进池子（2026-11-20 定） ----------
function Get-FarmExcludePorts {
    # 工具浏览器白名单：这些端口属于 agent 自身或其它系统，不收编、不杀
    $d = @(9222, 9223)
    $f = Get-FarmFile
    if (Test-Path -LiteralPath $f) {
        try {
            $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j.PSObject.Properties['excludePorts'] -and $j.excludePorts) { $d = @($j.excludePorts | ForEach-Object { [int]$_ }) }
        } catch { }
    }
    return $d
}

function Get-BrowsersFromProcs($procs, $registeredPorts, $excludePorts) {
    # 纯函数：从 Win32_Process 快照里解析带调试端口的浏览器（拆出来是为了能拿假进程对象做测试）
    # 放宽：没带 --user-data-dir 的也看得见（Agent 技能开法五花八门，profile 记空、纳管不杀不需要它）
    $reg = @{}
    foreach ($k in @($registeredPorts.Keys)) { try { $reg[[int]$k] = $true } catch { } }
    $ex = @($excludePorts)
    $out = @()
    foreach ($p in @($procs)) {
        $cl = [string]$p.CommandLine
        if (-not $cl) { continue }
        if ($cl -notmatch '--remote-debugging-port=(\d+)') { continue }
        if ($cl -match '--type=') { continue }
        $port = [int]$Matches[1]
        $prof = ''
        if ($cl -match '--user-data-dir=(?:"([^"]+)"|(\S+))') { $prof = if ($Matches[1]) { $Matches[1] } else { $Matches[2] } }
        if (@($out | Where-Object { $_.port -eq $port }).Count -gt 0) { continue }
        $isReg = $reg.ContainsKey($port)
        $out += [pscustomobject]@{
            port     = $port
            pid      = [int]$p.ProcessId
            profile  = $prof
            managed  = $isReg
            name     = $(if ($isReg) { [string]$registeredPorts[[int]$port] } else { '' })
            excluded = ($ex -contains $port)
        }
    }
    return $out
}

function Get-ExternalBrowsers {
    $regH = @{}
    foreach ($i in (Get-FarmInstances)) { $regH[[int]$i.port] = [string]$i.name }
    try { $procs = @(Get-ProcSnapshot) } catch { return @() }
    if (@($procs).Count -eq 0) { return @() }
    return (Get-BrowsersFromProcs $procs $regH @(Get-FarmExcludePorts))
}

function Farm-Scan {
    $rows = @(Get-ExternalBrowsers)
    W-Title '扫本机带调试端口的浏览器'
    if ($rows.Count -eq 0) { W-Info '一个也没扫到'; return 0 }
    foreach ($r in $rows) {
        $tag = if ($r.excluded) { '工具·不动' } elseif ($r.managed) { ('已登记:' + $r.name) } else { '未登记·可收编' }
        W-Info (('{0,5}  PID {1,-7} {2,16}  {3}' -f $r.port, $r.pid, $tag, $r.profile))
    }
    W-Info '收编：farm adopt <端口> [新名字]'
    return 0
}

function Farm-Adopt([string]$target, [string]$newName = '') {
    if (-not $target) { W-Bad '用法：farm adopt <端口|PID> [新名字]'; return 4 }
    $rows = @(Get-ExternalBrowsers)
    $hit = @()
    if ($target -match '^\d+$') {
        $n = [int]$target
        $hit = @($rows | Where-Object { $_.port -eq $n })
        if ($hit.Count -eq 0) { $hit = @($rows | Where-Object { $_.pid -eq $n }) }
    } else {
        $hit = @($rows | Where-Object { $_.name -eq $target })
    }
    if ($hit.Count -eq 0) { W-Bad ('没找到这个实例：' + $target + '（先 farm scan 看有哪些）'); return 4 }
    $r = $hit[0]
    if ($r.excluded) { W-Bad ('端口 ' + $r.port + ' 在工具白名单里，不收编也不杀'); return 3 }
    if ($r.managed) { W-Bad ('端口 ' + $r.port + ' 已经登记成 ' + $r.name + '，不用收编'); return 3 }
    $urls = @()
    try { $urls = @(Get-CdpPages $r.port | Where-Object { $_.url -and ($_.url -notmatch '^(devtools|chrome|chrome-extension|about|edge)') } | ForEach-Object { [string]$_.url }) } catch { }
    $page = if ($urls.Count -gt 0) { $urls[0] } else { 'about:blank' }
    if (-not $newName) { $newName = ('收编' + $r.port) }
    W-Info ('收编端口 ' + $r.port + ' → 名字 ' + $newName + '，带过去首页 ' + $page)
    if ($urls.Count -gt 1) { W-Warn ('另有 ' + ($urls.Count - 1) + ' 个标签页不会带过去') }
    W-Warn '这一步会关掉原浏览器；原 profile 的登录态留在原处，池子用新 profile，需要重登一次'
    try { $null = & taskkill /PID $r.pid /T /F 2>&1 } catch { }
    Start-Sleep -Milliseconds 1200
    if (Test-CdpReady $r.port) { W-Bad '原实例还活着，收编中止（没有强杀成功）'; return 5 }
    # 预登记原端口再重起：Farm-Start 对已登记端口不换号——技能侧认的端口不变，收编后无感直连
    # （底版这里实际会换端口，与文档「同一个端口重起」不符，技能侧会断线找不到——2026-11-20 修）
    $listAd = @(Get-FarmInstances)
    if (@($listAd | Where-Object { [string]$_.name -eq $newName }).Count -eq 0) {
        $listAd += [pscustomobject]@{ name = $newName; port = [int]$r.port }
        Update-FarmFile @{} -Instances @($listAd)
    }
    $g = Farm-Start $newName $page
    if (-not $g.ok) { W-Bad ('重起失败：' + $g.error); return 5 }
    W-Ok ('已收编：' + $newName + ' 端口 ' + $g.port + '，profile 归池子，登录一次之后长期有效')
    return 0
}

# ---------- 任务分段：日志按任务分开 ----------
function Get-FarmTaskName($it) {
    $n = ''
    try { if ($it -and $it.PSObject.Properties['task'] -and $it.task) { $n = [string]$it.task.name } } catch { }
    return $n
}
function Get-FarmTaskId($it) {
    $n = ''
    try { if ($it -and $it.PSObject.Properties['task'] -and $it.task) { $n = [string]$it.task.id } } catch { }
    return $n
}

function New-FarmTask([string]$name, [string]$taskName = '') {
    # 开一个新的任务段：之后的浏览器操作全归到这个任务下，直到下次开新段
    # 切段前先把这个实例攒在页面里的事件落盘：事件是 drain 时按「当时的段」盖章的，
    # 不先冲一遍，旧段的动作会全记到新段头上（agent 模拟实测抓到）
    try { $null = Drain-FarmActivity -OnlyName $name } catch { }
    # 读改写整段拿锁：不拿锁时和并发的 farm open 相撞，会把刚登记的实例行顶掉（同 Farm-Attach 踩过的坑）
    $lock = Enter-FarmLock 15000
    if (-not $lock) { return $null }
    try {
        $list = @(Get-FarmInstances)
        $target = $null
        foreach ($it in $list) { if ([string]$it.name -eq $name) { $target = $it; break } }
        if (-not $target) { return $null }
        $now = Get-Date
        $id = ($name + '#' + $now.ToString('yyyyMMddHHmmss'))
        if (-not $taskName) { $taskName = ($name + ' ' + $now.ToString('HH:mm')) }
        $obj = [ordered]@{ id = $id; name = $taskName; startedAt = $now.ToString('s') }
        $target | Add-Member -NotePropertyName task -NotePropertyValue $obj -Force
        Save-FarmInstances $list
        return $id
    }
    finally { Exit-FarmLock $lock }
}

function Ensure-FarmTask([string]$name) {
    # 没有任务段就开一个；已有但超过 30 分钟也换新段（业务脚本可以调 farm task 自己命名）
    $it = Get-FarmItem $name
    if (-not $it) { return }
    $tid = Get-FarmTaskId $it
    if ($tid) {
        $st = ''
        try { $st = [string]$it.task.startedAt } catch { }
        if ($st) {
            $age = 0.0
            try { $age = ((Get-Date) - [datetime]::Parse($st)).TotalMinutes } catch { $age = 0 }
            if ($age -lt 30) { return }
            $null = New-FarmTask $name
            return
        }
        return
    }
    $null = New-FarmTask $name
}

function Invoke-StartGuarded([string]$name, [string]$url, $headless) {
    # 内存护栏的交互层：Farm-Start 报 memShort 时把在跑实例按内存摆出来——
    # 交互终端让人点名停几个腾地方，停完自动重试（至多 3 轮）；
    # 非交互（agent / 重定向输入）不弹问，给「farm close <名字>」指引起，调用方退码 5
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $r = Farm-Start $name $url $headless
        if ($r.ok -or -not $r.memShort) { return $r }
        W-Warn ('内存不够：可用 ' + [int]$r.freeMB + 'MB < 门槛 ' + [int]$r.minMB + 'MB，「' + $name + '」先不起')
        $live = @()
        foreach ($it in @(Get-FarmInstances)) {
            try { if (Test-CdpReady ([int]$it.port)) { $live += $it } } catch { }
        }
        if ($live.Count -eq 0) { W-Info '没有在跑的池子实例可停：关掉别的占内存程序，再重跑本命令'; return $r }
        $rows = @()
        foreach ($it in $live) { $rows += [pscustomobject]@{ pick = 0; name = [string]$it.name; port = [int]$it.port; mem = (Get-FarmMemMB ([int]$it.port)) } }
        $rows = @($rows | Sort-Object -Property mem -Descending)
        $seq = 1
        foreach ($rw in $rows) { $rw.pick = $seq; $seq++ }
        W-Info '在跑实例（按内存从大到小，停谁腾地方你挑）：'
        foreach ($rw in $rows) { Write-Host ('    ' + $rw.pick + '. ' + $rw.name + '   端口 ' + $rw.port + '   内存 ' + $rw.mem + 'MB') }
        $interactive = $false
        try { $interactive = (-not [Console]::IsInputRedirected) } catch { }
        if (-not $interactive) {
            W-Info '当前不是交互终端，没法让你选：停掉上面几个（farm close <名字>）或调低门槛（farm.json 的 minFreeMB）后重跑'
            return $r
        }
        $pick = Read-Host '输入要停掉的序号（逗号分隔，如 1,3；直接回车=一个不停，退出码 5）'
        if (-not $pick) { return $r }
        $stopped = 0
        foreach ($tok in ($pick -split '[,\s]+')) {
            if ($tok -match '^\d+$') {
                $idx = [int]$tok
                if (($idx -ge 1) -and ($idx -le $rows.Count)) {
                    $null = Farm-Stop ([string]$rows[$idx - 1].name)
                    $stopped++
                }
            }
        }
        if ($stopped -eq 0) { return $r }
        W-Info ('已停 ' + $stopped + ' 个，重试起「' + $name + '」…')
    }
    return @{ ok = $false; error = '内存护栏：停完三轮还是不够，先清一清再跑'; memShort = $true }
}

function Farm-Route([string]$taskName, [string]$url = '', [bool]$light = $false) {
    # 任务路由（2026-11-27 用户定）：agent 不挑实例不挑端口，只报任务名——治「九个任务全绑一个实例打架」
    # 重任务（默认）→ 独占实例：任务名=实例名，同名复用（登录态还在），没有就新开端口+独立 profile
    # 轻任务（-Light）→ 共用实例（默认名「共用」，BROWSER_POOL_SHARED 可改）：一个任务一个 tab，低频杂活省机器
    # 多号隔离靠命名：实例名带「平台-账号」（xhs-主号-巡检 / xhs-工作号-取数）= 两台浏览器两个 profile，登录态互不串
    if (-not $taskName) { W-Bad '用法：farm route <任务名> [网址] [-Light]（默认重任务独占；-Light 落共用实例）'; return 4 }
    if ($light) {
        $sharedName = $env:BROWSER_POOL_SHARED
        if (-not $sharedName) { $sharedName = '共用' }
        W-Warn ('共用浏览器不带账号隔离：要登录、多号的活走重任务（farm route <平台-账号-任务>）')
        $r = Invoke-StartGuarded $sharedName '' $null
        if (-not $r.ok) {
            if ($r.memShort) { W-Bad $r.error; return 5 }
            W-Bad ('轻任务的共用实例起不来：' + $r.error + '（也可以先 farm open ' + $sharedName + '）'); return 2
        }
        if ($url) {
            $t = Farm-TabNew $sharedName $url
            if (-not $t.ok) { W-Bad ('开标签页失败：' + $t.error); return 2 }
        }
        $null = New-FarmTask $sharedName $taskName
        $act = if ($r.reused) { '复用共用实例' } else { '新建共用实例' }
        W-Ok ('路由：轻任务「' + $taskName + '」→ ' + $act + '「' + $sharedName + '」端口 ' + $r.port + '（' + $r.mode + '，开自己的 tab，别去动别的任务的 tab）')
        W-Info ('agent 调：http://127.0.0.1:' + $r.port)
        return 0
    }
    # 和 open 分支同口径：-Headful 才切有头（要盯窗口），不传按实例配置走（有头实例不被静默改无头）
    $wantHeadless = $null
    if ($Headful) { $wantHeadless = $false }
    $r = Invoke-StartGuarded $taskName $url $wantHeadless
    if (-not $r.ok) {
        if ($r.memShort) { W-Bad $r.error; return 5 }
        W-Bad ('路由失败：' + $r.error); return 2
    }
    $null = New-FarmTask $taskName $taskName
    # 重任务走和 farm open 同一条登录闸门：判到停在登录页先切有头等人登，登录态正常就不打扰
    if (-not $NoLoginGate) {
        $g = Invoke-FarmLoginGate $taskName $LoginTimeout
        if (-not $g.ok) {
            W-Bad ('登录安检未通过（' + $g.stage + '）：实例保持有头等你登录，登录完再跑一次 farm route')
            W-Info ('登录完再跑一次：farm login ' + $taskName)
            return 3
        }
        if ($g.stage -eq 'collected') { W-Info ('登录后已收纳：http://127.0.0.1:' + $g.port + '（无头，可以交给任务跑了）') }
    }
    $act = if ($r.reused) { '复用已开的独占实例（登录态还在）' } else { '新建独占实例' }
    W-Ok ('路由：重任务「' + $taskName + '」→ ' + $act + ' 端口 ' + $r.port + '（' + $r.mode + '）')
    W-Info ('agent 调：http://127.0.0.1:' + $r.port)
    return 0
}

# ---------- 唯一浏览器：面板自动调起 ----------
function Test-PanelAlive {
    if (-not (Test-Path -LiteralPath $Script:PanelPidFile)) { return $false }
    try {
        $p = [int]((Get-Content -LiteralPath $Script:PanelPidFile -Raw).Trim())
        if ($p -le 0) { return $false }
        # 核身份不核存在：pid 被复用成别的程序时不算面板活着（否则 Ensure-Panel 以为在跑、永远不拉起）
        return [bool](Get-PanelProcById $p)
    } catch { return $false }
}

function Ensure-Panel([bool]$openWindow = $false) {
    # 有浏览器在用，面板就必须在；不在就拉起来（这是"存在感"的来源）
    if (-not (Test-PanelAlive)) {
        try {
            Ensure-Dir (Join-Path $Script:HomeDir 'logs')
            $pa = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $Script:DfPath + '"'), 'panel', '-Bg')
            Start-Process -FilePath 'powershell.exe' -ArgumentList $pa -WindowStyle Hidden | Out-Null
            Add-Content -Path (Join-Path $Script:HomeDir 'logs\panel_auto.log') -Value ('[' + (Get-Date).ToString('s') + '] 面板不在，已自动调起') -Encoding UTF8
            Start-Sleep -Milliseconds 900
        } catch { }
    }
    if (-not $openWindow) { return }
    # 窗口开着就不再开第二个：面板页面每 15 秒写心跳，40 秒内有心跳 = 有人正看着它
    $alive = Join-Path $Script:HomeDir 'logs\panel_alive.txt'
    if (Test-Path -LiteralPath $alive) {
        try {
            $txt = ([System.IO.File]::ReadAllText($alive)).Trim()
            if ($txt) {
                $t = [datetime]::Parse($txt)
                if (((Get-Date) - $t).TotalSeconds -lt 40) {
                    try { Add-Content -Path (Join-Path $Script:HomeDir 'logs\panel_auto.log') -Value ('[' + (Get-Date).ToString('s') + '] 面板窗口开着（心跳 ' + [int](((Get-Date) - $t).TotalSeconds) + 's），不再开新窗') -Encoding UTF8 } catch { }
                    return
                }
            }
        } catch { }
    }
    try {
        Start-Process ('http://127.0.0.1:' + $Script:PanelPort + '/') | Out-Null
        try { Add-Content -Path (Join-Path $Script:HomeDir 'logs\panel_auto.log') -Value ('[' + (Get-Date).ToString('s') + '] 没有开着的面板窗口，已打开') -Encoding UTF8 } catch { }
    } catch { }
}

# ---------- 活动日志：页面内埋点（copy / paste / 日期选择 / 点击 / 跳转） ----------
function Get-ActivityHookJs {
    return @'
(function () {
  if (window.__dfHook) { return 'already'; }
  window.__dfHook = 1;
  window.__dfq = window.__dfq || [];
  function push(k, v) {
    try {
      window.__dfq.push({ t: Date.now(), k: k, v: String(v == null ? '' : v).replace(/\s+/g, ' ').slice(0, 140) });
      if (window.__dfq.length > 400) { window.__dfq.splice(0, 200); }
    } catch (e) { }
  }
  ['copy', 'paste', 'cut'].forEach(function (ev) {
    document.addEventListener(ev, function (e) {
      var v = '';
      try {
        if (ev !== 'paste' && window.getSelection) { v = String(window.getSelection()); }
        if (!v && e.target && e.target.value !== undefined) { v = e.target.value; }
      } catch (_) { }
      push(ev, v);
    }, true);
  });
  document.addEventListener('change', function (e) {
    var el = e.target; if (!el) { return; }
    var ty = String(el.type || '').toLowerCase();
    var tag = String(el.tagName || '').toLowerCase();
    if (ty === 'date' || ty === 'datetime-local' || ty === 'month' || ty === 'week') { push('date', el.value); }
    else if (tag === 'select') { push('select', el.value); }
    else if (tag === 'input' || tag === 'textarea') { push('input', el.value); }
  }, true);
  document.addEventListener('click', function (e) {
    var el = e.target; if (!el) { return; }
    try {
      var path = e.composedPath ? e.composedPath() : [el];
      var pick = el;
      for (var i = 0; i < path.length; i++) {
        var t = String(path[i].tagName || '').toLowerCase();
        if (t === 'button' || t === 'a' || t === 'input') { pick = path[i]; break; }
      }
      var txt = pick.innerText || pick.value || pick.getAttribute('aria-label') || pick.getAttribute('placeholder') || '';
      var ty = String(pick.type || '').toLowerCase();
      if (ty === 'date' || ty === 'datetime-local') { push('open-date', txt || 'date-picker'); return; }
      if (String(pick.tagName || '').toLowerCase() === 'input' && ty === 'checkbox') { push('check', pick.checked); return; }
      push('click', txt || String(pick.tagName || ''));
    } catch (_) { }
  }, true);
  window.addEventListener('pagehide', function () { push('leave', location.href); });
  push('load', location.href);
  return 'installed';
})();
'@
}

function Install-ActivityHook([int]$port) {
    if (-not $Script:ActivityLog) { return $false }
    try {
        $js = Get-ActivityHookJs
        $pages = @(Get-CdpPages $port)
        if ($pages.Count -eq 0) { return $false }
        foreach ($page in $pages) {
            try {
                # 必须先 Page.enable：否则 addScriptToEvaluateOnNewDocument 静默不生效（Chrome 140 实测），
                # 一导航钩子就丢、页面上的点击/复制全记不到
                $null = Invoke-CdpWs $page.webSocketDebuggerUrl 'Page.enable' @{} 8
                $null = Invoke-CdpWs $page.webSocketDebuggerUrl 'Page.addScriptToEvaluateOnNewDocument' @{ source = $js } 8
                $null = Invoke-CdpWs $page.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $js; returnByValue = $true } 8
            } catch { }
        }
        return $true
    } catch { return $false }
}

function Install-ActivityHookStable([int]$port) {
    # 导航后新文档里的 window.__dfHook 会丢（CDP 的 document-start 注册随连接关闭失效），
    # 这里等文档就绪再补装一次，最多试 6 轮
    for ($i = 0; $i -lt 6; $i++) {
        Start-Sleep -Milliseconds 400
        $ok = $false
        try {
            foreach ($page in @(Get-CdpPages $port)) {
                try {
                    $p = Invoke-CdpWs $page.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = 'String(window.__dfHook||0)'; returnByValue = $true } 6
                    if ([string]$p.result.value -eq '1') { $ok = $true }
                } catch { }
            }
        } catch { }
        if ($ok) { return $true }
        $null = Install-ActivityHook $port
    }
    return $false
}

function Rotate-ActivityLog([string]$f) {
    try {
        if (-not (Test-Path -LiteralPath $f)) { return }
        # 保留口径：当天第一次运行到结束的日志全留，跨天不保存（farm log days N 可改）。
        # 旧的「超 3MB 只留 2000 行」会把早上开始的步骤挤掉，已换成按天数。
        $cut = (Get-Date).Date.AddDays(-1 * ([int]$Script:LogDays - 1)).ToString('s')
        $all = @([System.IO.File]::ReadAllLines($f, [System.Text.Encoding]::UTF8) | Where-Object { $_ })
        $kept = New-Object System.Collections.ArrayList
        foreach ($ln in $all) {
            $ts = ''
            try { $o = $ln | ConvertFrom-Json; $ts = [string]$o.ts } catch { }
            if ($ts -and ([string]::CompareOrdinal($ts, $cut) -lt 0)) { continue }
            [void]$kept.Add($ln)
        }
        if ($kept.Count -eq $all.Count) { return }   # 没有跨天的行：不动文件
        [System.IO.File]::WriteAllText($f, (($kept -join "`n") + "`n"), $Script:Utf8NoBom)
    } catch { }
}

function Drain-FarmActivity([string]$OnlyName = '') {
    # 把各实例页面里攒的操作事件取出来，写 logs\activity.jsonl；顺手补埋点
    # -OnlyName 只处理一个实例：面板按请求轮转调用，避免一次遍历全部实例把面板卡住
    # 隐私开关：BROWSER_POOL_ACTIVITY=off / farm log off 时整段不记；mask on 时只记动作不记内容
    $f = Join-Path $Script:HomeDir 'logs\activity.jsonl'
    if (-not $Script:ActivityLog) { Rotate-ActivityLog $f; return 0 }   # 关了也照样按保留期清理旧日志
    Ensure-Dir (Split-Path $f)
    $n = 0
    foreach ($it in @(Get-FarmInstances)) {
        if ($OnlyName -and ([string]$it.name -ne $OnlyName)) { continue }
        $port = [int]$it.port
        if (-not (Test-CdpReady $port)) { continue }
        try {
            $pages = @(Get-CdpPages $port)
            if ($pages.Count -eq 0) { continue }
            $jsHook = $null
            foreach ($page in $pages) {
                try {
                    $probe = Invoke-CdpWs $page.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = 'String(window.__dfHook||0)'; returnByValue = $true } 8
                    if ([string]$probe.result.value -ne '1') {
                        if (-not $jsHook) { $jsHook = Get-ActivityHookJs }
                        # 补装也要先 Page.enable，否则静默不生效（Chrome 140）
                        $null = Invoke-CdpWs $page.webSocketDebuggerUrl 'Page.enable' @{} 8
                        $null = Invoke-CdpWs $page.webSocketDebuggerUrl 'Page.addScriptToEvaluateOnNewDocument' @{ source = $jsHook } 8
                        $null = Invoke-CdpWs $page.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $jsHook; returnByValue = $true } 8
                    }
                    $r = Invoke-CdpWs $page.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = 'JSON.stringify((window.__dfq||[]).splice(0,500))'; returnByValue = $true } 8
                    $txt = [string]$r.result.value
                    if (-not $txt -or $txt -eq '[]') { continue }
                    $parsed = $txt | ConvertFrom-Json
                    $evs = @($parsed)
                    if ($evs.Count -eq 1 -and ($evs[0] -is [System.Array])) { $evs = @($evs[0]) }
                    $lines = @()
                    foreach ($e in $evs) {
                        $t = [long]0
                        try { $t = [long]$e.t } catch { }
                        if ($t -le 0) { continue }
                        if ([string]$e.k -eq 'load' -and -not [string]$e.v) { $e.v = $page.title }
                        $txtEv = [string]$e.v
                        if ($Script:ActivityMask) { $txtEv = ('[已隐藏 ' + $txtEv.Length + ' 字符]') }
                        $dt = [DateTimeOffset]::FromUnixTimeMilliseconds($t).LocalDateTime
                        $uEv = [string]$page.url
                        if ($Script:ActivityMask -and $uEv) { $uEv = Get-MaskedUrl $uEv }
                        $lines += ([ordered]@{ ts = $dt.ToString('s'); name = [string]$it.name; task = (Get-FarmTaskName $it); taskId = (Get-FarmTaskId $it); act = [string]$e.k; text = $txtEv; url = $uEv } | ConvertTo-Json -Compress)
                    }
                    if ($lines.Count -gt 0) {
                        [System.IO.File]::AppendAllText($f, (($lines -join "`n") + "`n"), $Script:Utf8NoBom)
                        $n += $lines.Count
                    }
                } catch { }
            }
        } catch { }
    }
    Rotate-ActivityLog $f
    return $n
}

function Add-Alert([string]$name, [string]$level, [string]$msg) {
    # 告警通道：业务脚本往这里写，外部定时任务扫 logs\alerts.jsonl 里 pushed=false 的发消息
    $dir = Join-Path $Script:HomeDir 'logs'
    Ensure-Dir $dir
    $f = Join-Path $dir 'alerts.jsonl'
    $o = [ordered]@{ ts = (Get-Date).ToString('s'); name = $name; level = $level; msg = $msg; pushed = $false }
    [System.IO.File]::AppendAllText($f, (($o | ConvertTo-Json -Compress) + "`n"), $Script:Utf8NoBom)
    return @{ ok = $true; file = $f }
}

function Convert-JsonArray([string]$text) {
    # PS 5.1 的 ConvertFrom-Json 遇到数组根会把整个数组当成 1 个对象（后续 Where-Object 会误判），这里手动摊平
    $parsed = $text | ConvertFrom-Json
    $list = @()
    foreach ($x in $parsed) { $list += $x }
    return $list
}

function Get-FarmTabList([int]$port) {
    $out = @()
    try {
        $all = @(Get-CdpJson ('http://127.0.0.1:' + $port + '/json/list'))
        $i = 0
        foreach ($t in $all) {
            if ($t.type -ne 'page') { continue }
            $i++
            # 网址列给人看（解码）；rawUrl 给逻辑用（原样）——回收的热页比对要和活动日志里的编码 URL 同口径
            $out += [pscustomobject]@{ 序号 = $i; 标题 = [string]$t.title; 网址 = (Convert-DisplayUrl ([string]$t.url)); rawUrl = [string]$t.url; id = [string]$t.id }
        }
    }
    catch { }
    return $out
}

function Farm-TabClose([string]$name, [string]$which) {
    $item = Get-FarmItem $name
    if (-not $item) { W-Bad ('没有这个实例：' + $name); return 4 }
    $port = [int]$item.port
    if (-not (Test-CdpReady $port)) { W-Bad ($name + ' 没在跑（先 farm open）'); return 4 }
    $tabs = @(Get-FarmTabList $port)
    if ($tabs.Count -eq 0) { W-Info ($name + ' 没有可关的标签页'); return 0 }
    $targets = @()
    if ($which -eq 'all' -or $which -eq '') {
        # 只留一个：优先留「不是 about:blank 的最后那个」（一般是你正在看的那页），否则留第 1 个
        if ($tabs.Count -le 1) { W-Info ($name + ' 只有 1 个标签页，不用关'); return 0 }
        $keep = @($tabs | Where-Object { $_.网址 -ne 'about:blank' }) | Select-Object -Last 1
        if (-not $keep) { $keep = $tabs[0] }
        $targets = @($tabs | Where-Object { $_.id -ne $keep.id })
    }
    elseif ($which -match '^\d+$') {
        $n = [int]$which
        $hit = @($tabs | Where-Object { $_.序号 -eq $n })
        if (-not $hit) { W-Bad ('没有第 ' + $n + ' 个标签页（共 ' + $tabs.Count + ' 个）'); return 4 }
        $targets = @($hit)
    }
    else { W-Bad ('要关哪个？给序号，或 all = 只留第一个'); return 1 }
    $closed = 0
    foreach ($t in $targets) {
        if (Invoke-CdpPing ('http://127.0.0.1:' + $port + '/json/close/' + $t.id)) { $closed++ }
    }
    Farm-Touch $name
    W-Ok ('关了 ' + $closed + ' 个标签页，' + $name + ' 还剩 ' + (@(Get-FarmTabList $port).Count) + ' 个')
    return 0
}

function Get-FarmVisibleTabs([int]$port, $item) {
    # 切换无头↔有头要重启进程，先把标签页按序记全（底版只记一页，其余全丢）
    $urls = @()
    try { $urls = @(Get-FarmTabList $port | ForEach-Object { [string]$_.网址 } | Where-Object { $_ -and ($_ -notmatch '^(about:blank|devtools|chrome://|edge://)$') }) } catch { }
    if ($urls.Count -eq 0) {
        try { $u = [string](Get-CdpPage $port).url; if ($u) { $urls = @($u) } } catch { }
    }
    if ($urls.Count -eq 0) { $urls = @([string]$item.url) }
    return @($urls | Where-Object { $_ })
}

function Restore-FarmTabs([string]$name, [string[]]$urls) {
    # 第 1 个网址是重启时的启动页，其余按序补开回来
    $n = 0
    foreach ($u in @($urls | Select-Object -Skip 1)) {
        try { $null = Farm-TabNew $name ([string]$u); $n++ } catch { }
    }
    return $n
}

function Set-FarmVisible([string]$name, [bool]$visible) {
    $item = Get-FarmItem $name
    if (-not $item) { return @{ ok = $false; error = ('没有这个实例：' + $name + '（先 farm open）') } }
    $port = [int]$item.port
    $running = Test-CdpReady $port
    $mode = $(if ($running) { Get-BrowserMode $port } else { '' })
    $tabUrls = @(Get-FarmVisibleTabs $port $item)
    $url = [string]$tabUrls[0]
    if (-not $url) { $url = [string]$item.url }
    if ($visible) {
        if ($running -and $mode -eq 'headful') {
            $okShow = Show-BrowserWindow $port
            if ($okShow) { Farm-Touch $name; return @{ ok = $true; name = $name; port = $port; mode = 'headful'; switched = $false } }
            return @{ ok = $false; error = '有头窗口没响应，试试 farm close 再 open' }
        }
        if ($running) { $null = Stop-BrowserByPort $port (Get-FarmId $name) }
        $st = Farm-Start $name $url $false
        if (-not $st.ok) { return @{ ok = $false; error = $st.error } }
        $restored = Restore-FarmTabs $name $tabUrls
        $null = Show-BrowserWindow $port
        return @{ ok = $true; name = $name; port = $port; mode = 'headful'; switched = $true; url = $url; tabsRestored = $restored }
    }
    else {
        if (-not $running) { return @{ ok = $true; name = $name; port = $port; mode = ''; switched = $false; msg = '本来就没开着' } }
        if ($mode -eq 'headless') { Farm-Touch $name; return @{ ok = $true; name = $name; port = $port; mode = 'headless'; switched = $false; msg = '本来就是无头在后台' } }
        $null = Stop-BrowserByPort $port (Get-FarmId $name)
        $st = Farm-Start $name $url $true
        if (-not $st.ok) { return @{ ok = $false; error = $st.error } }
        $restored = Restore-FarmTabs $name $tabUrls
        return @{ ok = $true; name = $name; port = $port; mode = 'headless'; switched = $true; url = $url; tabsRestored = $restored }
    }
}

function Invoke-Farm([string]$act, [string]$name, [string]$url) {
    Initialize-Store
    if (-not $act) { $act = 'list' }
    # 强制收纳：任何 farm 操作都确保守护在跑（watch 自身除外——off/run 不能被自己拉起）
    if ($act -ne 'watch') { Ensure-Watch }
    switch ($act) {
        'list' {
            $rows = @(Get-FarmRows)
            W-Title ('BrowserPool 浏览器池（' + $rows.Count + ' 个实例 · 上限 ' + (Get-FarmLimits).maxInstances + '）')
            if ($rows.Count -eq 0) { W-Info '还没登记任何实例：farm open <名字> [网址]'; return 0 }
            $rows | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
            return 0
        }
        { $_ -in @('open', 'start') } {
            $wantHeadless = $null
            if ($Headful) { $wantHeadless = $false }
            $r = Invoke-StartGuarded $name $url $wantHeadless
            if (-not $r.ok) {
                if ($r.memShort) { W-Bad $r.error; return 5 }
                W-Bad $r.error; return 2
            }
            if ($r.reused) { W-Ok ($name + ' 已经在跑，端口 ' + $r.port + '（' + $r.mode + '）') }
            else { W-Ok ($name + ' 已启动，端口 ' + $r.port + '（' + $r.mode + '，profile ' + $r.profile + '）') }
            W-Info ('agent 调：http://127.0.0.1:' + $r.port + '   下载目录：' + $r.downloads)
            # 登录闸门：判到停在登录页就先切有头给你登，登录成功后才转无头收纳。
            # 已有登录态（cookie 还有效）不打扰，直接无头跑，所以这步对大多数任务只是一次网址判断。
            if (-not $NoLoginGate) {
                $g = Invoke-FarmLoginGate $name $LoginTimeout
                if (-not $g.ok) {
                    W-Bad ('登录安检未通过（' + $g.stage + '）：这个实例没进收纳流程，窗口保持有头等你登录')
                    W-Info ('登录完再跑一次：farm login ' + $name)
                    return 3
                }
                if ($g.stage -eq 'collected') { W-Info ('登录后已收纳：http://127.0.0.1:' + $g.port + '（无头，可以交给任务跑了）') }
            }
            # 面板不自动弹窗：地址打在这里，想看就点，不想看就不点（登录窗口要前台，面板别跟它抢焦点）
            W-Info ('想盯进度就打开这个：http://127.0.0.1:' + $Script:PanelPort + '/   （不自动弹窗，随时可关）')
            return 0
        }
        'route' {
            # farm route <任务名> [网址] [-Light]：任务路由。第二位置参数写「轻/重」也认（farm route X 轻 = -Light）
            $ru = [string]$url
            $isLight = [bool]$Light
            if ($ru -match '^(轻|light|l)$') { $isLight = $true; $ru = '' }
            elseif ($ru -match '^(重|heavy|h)$') { $ru = '' }
            return (Farm-Route $name $ru $isLight)
        }
        'login' {
            # 手动跑一次登录安检（给已经开着的实例用，也可单独验登录态）
            if (-not $name) { W-Bad '用法：farm login <实例名> [-LoginTimeout 600]（0 = 一直等）'; return 4 }
            $it = Get-FarmItem $name
            if (-not $it) { W-Bad ('没有这个实例：' + $name + '（先 farm open 建一个）'); return 4 }
            $g = Invoke-FarmLoginGate $name $LoginTimeout
            if ($g.ok) {
                if ($g.stage -eq 'collected') { W-Ok ('登录成功，已转无头收纳：http://127.0.0.1:' + $g.port) }
                elseif ($g.stage -eq 'logged-in') { W-Ok ('登录态正常（当前页 ' + $g.url + '）') }
                else { W-Ok ('不需要安检：' + $g.stage) }
                return 0
            }
            W-Bad ('登录未完成：' + $g.stage)
            return 3
        }
        'show' {
            $r = Set-FarmVisible $name $true
            if (-not $r.ok) { W-Bad $r.error; return 2 }
            W-Ok ($name + ' 已挪到前台（端口 ' + $r.port + '，' + $r.mode + '）')
            return 0
        }
        'hide' {
            $r = Set-FarmVisible $name $false
            if (-not $r.ok) { W-Bad $r.error; return 2 }
            W-Ok ($name + ' 已收回后台（端口 ' + $r.port + '，' + $r.mode + '）')
            return 0
        }
        'park' {
            # 有头窗口挪到屏幕外：进程和页面都留着，只是不占屏幕（一次性任务预热用）
            $item = Get-FarmItem $name
            if (-not $item) { W-Bad ('没有这个实例：' + $name); return 4 }
            $port = [int]$item.port
            if (-not (Test-CdpReady $port)) { W-Warn ($name + ' 没在跑（先 farm open）'); return 0 }
            if ((Get-BrowserMode $port) -ne 'headful') { W-Info ($name + ' 本来就没窗口（无头），不用 park'); return 0 }
            if (Hide-BrowserWindow $port) { Farm-Touch $name; W-Ok ($name + ' 窗口已挪到屏幕外（端口 ' + $port + '，仍在后台跑）'); return 0 }
            W-Bad ($name + ' 挪窗口失败'); return 2
        }
        { $_ -in @('close', 'stop') } { return (Farm-Stop $name) }
        'tabs' {
            $item = Get-FarmItem $name
            if (-not $item) { W-Bad ('没有这个实例：' + $name); return 4 }
            $tabs = @(Get-FarmTabList ([int]$item.port))
            W-Title ($name + ' 的标签页（' + $tabs.Count + ' 个）')
            if ($tabs.Count -eq 0) { W-Info '实例没在跑，或没有网页标签'; return 0 }
            $tabs | Select-Object 序号, 标题, 网址 | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
            return 0
        }
        'tabclose' { return (Farm-TabClose $name $url) }
        'task' {
            if (-not $name) { W-Bad '用法：farm task <实例> [任务名]'; return 4 }
            $tid = New-FarmTask $name $url
            if (-not $tid) { W-Bad ('没有这个实例：' + $name); return 4 }
            W-Ok ('已开新任务段：' + $(if ($url) { $url } else { '默认名' }) + '  (' + $tid + ')')
            return 0
        }
        'alert' {
            # farm alert <名字> <级别>|<消息>  —— 级别 info / warn / error，缺省 info
            $raw = [string]$url
            $level = 'info'
            $msg = $raw
            # 两种写法都支持：farm alert <名字> 'warn|消息'   或   farm alert <名字> warn 消息
            if ($Rest -and @($Rest).Count -gt 0) {
                $level = ([string]$raw).ToLower()
                $msg = (@($Rest) -join ' ')
            } elseif ($raw -match '^([a-zA-Z]+)[\|:](.+)$') { $level = $Matches[1].ToLower(); $msg = $Matches[2] }
            if (@('info','warn','error') -notcontains $level) { $level = 'info' }
            if (-not $name -or -not $msg) { W-Bad '用法：farm alert <名字> <info|warn|error> 消息   （或 <名字> ''warn|消息''）'; return 4 }
            $null = Add-Alert $name $level $msg
            W-Ok ('已记录告警：' + $name + ' [' + $level + '] ' + $msg)
            return 0
        }
        'apps' {
            $rows = @(Get-AppsPayload)
            if ($rows.Count -eq 0) { W-Warn 'webapps.json 里还没有后台'; return 0 }
            foreach ($r in $rows) {
                $st = '实例没起'
                if ($r.open) { $st = '已打开' } elseif ($r.live) { $st = '实例在跑·页面没开' }
                W-Ok ('{0}  [:{1}]  {2}  实例={3}  {4}' -f $r.app, $r.port, $st, $r.instance, $r.url)
            }
            return 0
        }
        'tabnew' {
            $r = Farm-TabNew $name $url
            if (-not $r.ok) { W-Bad $r.error; return 2 }
            W-Ok ($name + ' 新标签页 → ' + $r.url + '（端口 ' + $r.port + '）')
            return 0
        }
        'forget' { return (Farm-Forget $name) }
        'scan' { return (Farm-Scan) }
        'port' {
            # 端口唯一映射查询：实例名 ↔ 端口（派生规则：MD5 前四字节 mod 40 → 9360-9399）
            if (-not $name) { W-Bad '用法：farm port <名字>（查这个实例的端口）'; return 4 }
            $itP = Get-FarmItem $name
            $derP = Get-DerivedPort $name
            if ($itP -and [int]$itP.port -gt 0) {
                $tagP = $(if ([int]$itP.port -eq $derP) { '（=派生值，同名跨机器一致）' } else { '（派生值 ' + $derP + ' 被占/撞车后探过，以这个为准）' })
                W-Ok ($name + ' 端口 ' + [int]$itP.port + $tagP)
            }
            else {
                W-Info ($name + ' 还没登记；派生端口 ' + $derP + '（farm open 后以输出为准）')
            }
            W-Info 'agent 拿端口请以 farm open 输出 / farm port 查询为准，别自己算'
            return 0
        }
        'watch' {
            if ($name -eq 'adopt') {
                # farm watch adopt see|strong|off：收纳模式三态（on 是 see 的别名，兼容老写法）
                $md = ([string]$url).ToLower()
                if ($md -eq 'off') { Update-FarmFile @{ watchAdopt = 'off' }; W-Ok '收纳模式=off：守护只回收+清理，不碰外部浏览器'; return 0 }
                if ($md -eq 'see' -or $md -eq 'on') { Update-FarmFile @{ watchAdopt = 'see' }; W-Ok '收纳模式=see：非白名单的外部浏览器纳管（看得见、不杀）'; return 0 }
                if ($md -eq 'strong') {
                    Update-FarmFile @{ watchAdopt = 'strong' }
                    W-Ok '收纳模式=strong：非白名单的外部浏览器出现就强收编转正（kill 自起 → 池子 profile 同端口重起）'
                    W-Warn 'strong 适合 Agent 专机；本机若有其它工具的长驻浏览器（带调试端口），先 farm whitelist 加白，否则会被收编（要重登）'
                    return 0
                }
                $curAd = Get-FarmWatchAdopt
                $curTxt = $(if ($curAd -eq 'strong') { 'strong（非白名单一律强收编转正）' } elseif ($curAd -eq 'off') { 'off（只回收不收纳）' } else { 'see（纳管：看得见、不杀）' })
                W-Info ('当前收纳模式：' + $curTxt + '。改：farm watch adopt see|strong|off')
                return 0
            }
            return (Farm-Watch $name)
        }
        'adopt' { return (Farm-Adopt $name $url) }
        'openapp' {
            if (-not $name) { W-Bad '用法：farm openapp <入口名>'; return 4 }
            $r = Open-WebApp $name
            if (-not $r.ok) { W-Bad $r.error; return 2 }
            W-Ok ('已打开：' + $name + ' → 端口 ' + $r.port + ($(if ($r.started) { '（实例是刚起的）' } else { '' })))
            return 0
        }
        'goto' {
            $r = Farm-Goto $name $url
            if (-not $r.ok) { W-Bad $r.error; return 2 }
            W-Ok ($name + ' → ' + $url)
            return 0
        }
        'status' {
            $r = @(Get-FarmRows) | Where-Object { $_.名称 -eq $name }
            if (-not $r) { W-Bad ('没有登记：' + $name); return 4 }
            $r | Format-List | Out-String -Width 200 | Write-Host
            return 0
        }
        'limits' {
            $lim = Get-FarmLimits
            if ($name -and [int]$name -gt 0) { $lim.maxInstances = [int]$name }
            Save-FarmLimits $lim.maxInstances
            W-Ok ('上限 ' + $lim.maxInstances + ' 个实例')
            return 0
        }
        'whitelist' {
            # 白名单：这些端口的浏览器不收纳、不收编（自己日常用的调试浏览器放这里）
            if ($name -eq 'reset') {
                Update-FarmFile @{ excludePorts = @(9222, 9223) }
                W-Ok '白名单已重置为默认：9222、9223'
                return 0
            }
            if ($name -and $name -match '^[\d,]+$') {
                $ports = @($name -split ',' | Where-Object { $_ } | ForEach-Object { [int]$_ })
                Update-FarmFile @{ excludePorts = $ports }
                W-Ok ('白名单已保存：' + ($ports -join '、') + '（这些端口不收纳不收编，正在跑的守护 3 秒内自动认）')
                return 0
            }
            $cur = @(Get-FarmExcludePorts)
            W-Title ('收纳白名单（' + $cur.Count + ' 个端口，命中即跳过）')
            if ($cur.Count -eq 0) { W-Info '（空——所有带调试端口的浏览器都会被纳管）' }
            else { foreach ($p in $cur) { W-Info ('端口 ' + $p) } }
            W-Info '改：farm whitelist 9333,9444    重置：farm whitelist reset'
            return 0
        }
        'recycle' {
            # 空闲回收配置 / 手动扫一轮
            $cfg = Get-FarmRecycleConfig
            if ($name -eq 'sweep') {
                $null = Invoke-FarmRecycleSweep $false
                return 0
            }
            if ($name -eq 'off') {
                Set-FarmRecycleConfig 0 0
                W-Ok '空闲回收已关（实例和标签页都不再自动关）'
                return 0
            }
            if ($name -and $name -match '^\d+$') {
                $inst = [int]$name
                $tab = $cfg.tabIdleMin
                if ($url -and $url -match '^\d+$') { $tab = [int]$url }
                Set-FarmRecycleConfig $inst $tab
                W-Ok ('回收参数已保存：实例空闲 ' + $inst + ' 分钟关、标签页空闲 ' + $tab + ' 分钟关（0=这层关掉）')
                return 0
            }
            W-Title '空闲回收'
            W-Info ('实例空闲 ' + $cfg.idleMin + ' 分钟关进程（profile 和登录态保留）' + $(if ($cfg.idleMin -eq 0) { '【已关】' } else { '' }))
            W-Info ('标签页空闲 ' + $cfg.tabIdleMin + ' 分钟关（保底留 1 页）' + $(if ($cfg.tabIdleMin -eq 0) { '【已关】' } else { '' }))
            W-Info '保底：有客户端连接（任务正在驱动）的不动；没时间戳可判的不动'
            W-Info '改：farm recycle 30 15    关：farm recycle off    立即扫一轮：farm recycle sweep'
            return 0
        }
        'log' {
            # 操作日志隐私开关：farm log on|off|mask [on|off]|days <N>|purge|status
            $what = ([string]$name).ToLower()
            Import-LogSettings
            # 看状态时顺手按保留口径清一次，避免「设置改了但旧行还躺着」
            if (-not $what -or $what -eq 'status' -or $what -eq 'purge') { try { Rotate-ActivityLog (Join-Path $Script:LogDir 'activity.jsonl') } catch { } }
            if (-not $what -or $what -eq 'status') {
                W-Title '操作日志设置'
                W-Ok ('记录：' + $(if ($Script:ActivityLog) { '开（复制/粘贴/输入内容会写操作日志）' } else { '关（不记录任何操作）' }))
                W-Ok ('保留：' + $(if ([int]$Script:LogDays -le 1) { '只留当天（跨天的自动删），当天跑多久记多久，不按行数截断' } else { $Script:LogDays.ToString() + ' 天（跨天的自动删），不按行数截断' }))
                W-Ok ('文本：' + $(if ($Script:ActivityMask) { '已遮罩（只记动作类型 + 字符数，不记内容）' } else { '原样记录' }))
                W-Info ('设置文件：' + $Script:LogSettingsFile)
                W-Info ('等价环境变量：BROWSER_POOL_ACTIVITY=on|off / BROWSER_POOL_ACTIVITY_MASK=on / BROWSER_POOL_LOG_DAYS=N')
                return 0
            }
            switch ($what) {
                'on' { $Script:ActivityLog = $true; Save-LogSettings; W-Ok '操作日志已开'; return 0 }
                'off' { $Script:ActivityLog = $false; Save-LogSettings; W-Ok '操作日志已关：之后不再记录任何操作（已有日志用 farm log purge 删）'; return 0 }
                'mask' {
                    if (([string]$url).ToLower() -eq 'off') {
                        # 关遮罩属高危——之后输入文本、网址 query 会原样落盘，必须显式 -Yes
                        if (-not $Script:YesFlag) {
                            W-Warn '关掉遮罩后，输入文本与网址 query 会原文写进 activity.jsonl（可能含账号名、金额、订单号）'
                            W-Info '确实要关，再执行一次并加 -Yes：farm log mask off -Yes'
                            return 4
                        }
                        $Script:ActivityMask = $false
                        Save-LogSettings
                        W-Warn '文本记录：原样（已关遮罩）。用完记得 farm log mask on 关回去'
                        return 0
                    }
                    $Script:ActivityMask = $true
                    Save-LogSettings
                    W-Ok '文本记录：已遮罩（只记动作类型 + 字符数）'
                    return 0
                }
                'days' {
                    if (-not ([string]$url -match '^\d+$') -or [int]$url -lt 1) { W-Bad '用法：farm log days <正整数>'; return 4 }
                    $Script:LogDays = [int]$url; Save-LogSettings
                    W-Ok ('保留期改成 ' + $Script:LogDays + ' 天（超期行下次记录时自动清理）')
                    return 0
                }
                'purge' {
                    $pf = Join-Path $Script:LogDir 'activity.jsonl'
                    if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Force; W-Ok '已删除 activity.jsonl' } else { W-Info '没有日志文件' }
                    return 0
                }
                default { W-Bad '用法：farm log on|off|mask [on|off]|days <N>|purge|status'; return 4 }
            }
        }
        default { W-Bad ('farm 不认识这个动作：' + $act + '（可用 list/open/route/login/close/show/hide/goto/tabs/tabnew/tabclose/status/forget/scan/adopt/port/watch/whitelist/recycle/limits/log/alert/park/task/apps/openapp）'); return 1 }
    }
}

function Show-Help {
    Write-Host ''
    Write-Host 'BrowserPool 浏览器池· Agent 的唯一浏览器入口' -ForegroundColor Cyan
    Write-Host '  全部网页任务在这里起浏览器：一任务一端口一 profile；强制收纳外部浏览器；空闲自动回收。' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '用法：powershell -File browser-pool.ps1 <命令> [参数]'
    Write-Host ''
    Write-Host '  panel [-Port 9410] [-Bg]    起网页控制台（-Bg 后台跑）'
    Write-Host '  stop                        停后台面板'
    Write-Host ''
    Write-Host '  farm list                   列全部实例（端口 / 页数 / 内存 / 状态）'
    Write-Host '  farm open <名字> [网址]      起实例；已经在跑就直接用（默认无头）'
    Write-Host '  farm route <任务名> [网址]   任务路由（agent 用这个）：重任务默认独占实例，'
    Write-Host '                                  任务名=实例名，同名复用登录态，带登录闸门'
    Write-Host '  farm route <任务名> [网址] -Light  轻任务：落共用实例开自己的 tab（低频杂活省机器）'
    Write-Host '                                  共用不带账号隔离，要登录的活别放这'
    Write-Host '  多号隔离：实例名带「平台-账号」（farm route xhs-主号-巡检 / xhs-工作号-取数）' -ForegroundColor DarkGray
    Write-Host '            = 一号一浏览器一 profile，登录态互不串；同号任务自动落同一台' -ForegroundColor DarkGray
    Write-Host '  内存护栏：新实例起前查可用内存，不够先拦下不硬塞（门槛默认 1200MB，farm.json 的 minFreeMB 改）；' -ForegroundColor DarkGray
    Write-Host '            交互终端会让你点名停几个在跑实例腾地方再自动重试；agent 非交互环境退码 5' -ForegroundColor DarkGray
    Write-Host '  farm login <名字>            登录安检：未登录先切有头等你登，登完自动转无头收纳'
    Write-Host '  farm close <名字>            关实例（profile 和登录态保留）'
    Write-Host '  farm show <名字>             挪到前台（要扫码时用；无头切有头，标签页会还原）'
    Write-Host '  farm hide <名字>             收回无头后台（标签页会还原）'
    Write-Host '  farm goto <名字> <网址>      在实例里跳转'
    Write-Host '  farm status <名字>           看这个实例的详情（端口/模式/空闲）'
    Write-Host '  farm tabs <名字>             列这个实例的标签页'
    Write-Host '  farm tabnew <名字> <网址>    同实例新开标签页（不重登）'
    Write-Host '  farm tabclose <名字> <序号|all>  关标签页'
    Write-Host '  farm apps                   后台入口清单 + 打开状态'
    Write-Host '  farm openapp <后台名>        打开后台入口（实例没起会自动起）'
    Write-Host '  farm park <名字>             有头窗口挪到屏幕外（不抢焦点，仍在跑）'
    Write-Host '  farm task <名字> [任务名]     开一个新任务段（之后的浏览器操作归它）'
    Write-Host '  farm alert <名字> <级别>|<消息>  写告警（info/warn/error）'
    Write-Host '  farm forget <名字>           移除登记（不删 profile 和登录态）'
    Write-Host '  farm scan                   扫本机带调试端口的浏览器'
    Write-Host '  farm adopt <端口> [名字]     收编：关掉外部实例，用池子 profile 重起（需重登一次）'
    Write-Host '  farm port <名字>             查实例端口（派生规则：同名跨机器同端口，9360-9399 段）'
    Write-Host '  farm limits [上限]           改实例数上限'
    Write-Host ''
    Write-Host '收纳与回收（池子版核心）：' -ForegroundColor Yellow
    Write-Host '  farm watch on/off             收纳守护总开关（默认开：任何 farm 命令自动拉起守护）'
    Write-Host '  farm watch adopt see|strong|off  收纳模式：纳管不杀(see,默认)/非白名单一律强收编转正(strong)/不收纳(off)'
    Write-Host '  farm whitelist [端口,...]     白名单：这些端口不收纳不收编；reset 回默认 9222,9223'
    Write-Host '  farm recycle [实例分] [tab分]  空闲回收参数（默认 30/15；off 关掉；sweep 立即扫一轮）'
    Write-Host ''
    Write-Host '操作日志隐私：' -ForegroundColor Yellow
    Write-Host '  farm log [status]            看设置（默认：开·只留当天·文本遮罩）'
    Write-Host '  farm log on | off            记录总开关（off = 完全不记录任何操作）'
    Write-Host '  farm log mask [on|off]       只记动作不记内容；关遮罩属高危，必须 farm log mask off -Yes'
    Write-Host '  farm log days <N> | purge    保留 N 天（默认 1=只留当天）/ 立刻删掉已有日志'
    Write-Host ''
    Write-Host '运行日志面板：面板默认自动挑一个空闲端口（-Port 可指定），farm open 只保证服务在跑、不弹窗（地址打在输出里）' -ForegroundColor DarkGray
    Write-Host ('数据目录：' + $Script:HomeDir) -ForegroundColor DarkGray
    Write-Host ''
}


# ---------- 主入口 ----------
# 位置参数归一化：& 调用时 9555,9666 会绑成数组（-File 调用是字符串），统一摊平成 "9555,9666"
function Convert-ArgToText($v) {
    if ($null -eq $v) { return '' }
    if ($v -is [System.Array]) { return (@($v) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ }) -join ',' }
    return ([string]$v)
}
$Arg1 = Convert-ArgToText $Arg1
$Arg2 = Convert-ArgToText $Arg2
$Arg3 = Convert-ArgToText $Arg3
$code = 0
try {
    switch ($Cmd.ToLower()) {
        'help' { Show-Help }
        '' { Show-Help }
        'panel' {
            $panelPort = if ($Port -gt 0) { $Port } else { $Script:PanelPort }
            if ($Bg) { $code = Start-PanelBackground $panelPort }
            else { $code = Start-Panel $panelPort }
        }
        'stop' { $code = Stop-Panel }
        'farm' { $code = Invoke-Farm $Arg1 $Arg2 $Arg3 }
        default {
            W-Bad ('不认识的命令：' + $Cmd)
            Show-Help
            $code = 1
        }
    }
}
catch {
    W-Bad ('出错：' + $_.Exception.Message)
    W-Info $_.ScriptStackTrace
    $code = 2
}
exit $code
