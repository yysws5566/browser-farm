<#
  test.ps1 — BrowserPool 浏览器池自检（离线、真跑、不碰用户真实目录）
  覆盖：命令面 / 实例池 / 端口隔离 / 标签页 / 面板接口 / 任务分段 / 告警 /
        有头无头切换保页 / 强制收纳（Ensure-Watch）/ 白名单 / 空闲回收（含「有连接不杀」反例）/
        并发 open 跨进程锁（T23）/ 操作日志隐私开关与保留期（T24）/ 网址 query 遮罩（T25）/
        登录闸门（T26）/ 埋点导航回归（T27）/ 含空格路径起面板（T28）/ 面板防 CSRF（T29）/
        回收豁免等登录实例（T30）
  用法：powershell -NoProfile -ExecutionPolicy Bypass -File test.ps1
  全部通过 → exit 0，否则 exit 1
#>
[CmdletBinding()]
param([switch]$Keep)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

$Script:Root = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$Script:Df = Join-Path $Root 'browser-pool.ps1'
$Script:Pass = 0
$Script:Fail = 0
$Script:Port = 9433

function Test-Ok([string]$label, [bool]$cond, [string]$detail = '') {
    if ($cond) {
        $Script:Pass++
        Write-Host ('  PASS  ' + $label) -ForegroundColor Green
    }
    else {
        $Script:Fail++
        Write-Host ('  FAIL  ' + $label + $(if ($detail) { '  <- ' + $detail } else { '' })) -ForegroundColor Red
    }
}

function Invoke-Df([string[]]$a) {
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script:Df @a 2>&1 | Out-String
    return @{ code = $LASTEXITCODE; out = $out }
}

function Get-Http([string]$url) {
    try {
        $wc = New-Object System.Net.WebClient
        $wc.Encoding = [System.Text.Encoding]::UTF8
        return @{ ok = $true; body = $wc.DownloadString($url) }
    }
    catch { return @{ ok = $false; body = $_.Exception.Message } }
}

function Get-HttpEx([string]$url, [hashtable]$headers) {
    # 带自定义请求头的 GET，返回状态码（403/404 以 WebException 抛出，从 Response 里取码）
    try {
        $rq = [System.Net.HttpWebRequest]::Create($url)
        $rq.Method = 'GET'
        $rq.Timeout = 6000
        $rq.KeepAlive = $false
        $rq.AllowAutoRedirect = $false
        if ($headers) {
            foreach ($k in @($headers.Keys)) {
                if ($k -eq 'Referer') { $rq.Referer = [string]$headers[$k] }
                else { $rq.Headers.Add($k, [string]$headers[$k]) }
            }
        }
        $c = -1
        try {
            $rs = $rq.GetResponse()
            $c = [int]$rs.StatusCode
            try { $rs.Close() } catch { }
        }
        catch [System.Net.WebException] {
            if ($_.Exception.Response) { $c = [int]$_.Exception.Response.StatusCode }
        }
        return @{ code = $c }
    }
    catch { return @{ code = -1 } }
}

Write-Host ''
Write-Host 'BrowserPool 浏览器池 · 自检（浏览器池 + 收纳 + 回收）' -ForegroundColor Cyan
Write-Host ('  脚本：' + $Script:Df) -ForegroundColor DarkGray

if (-not (Test-Path -LiteralPath $Script:Df)) {
    Write-Host '  FAIL  找不到 browser-pool.ps1' -ForegroundColor Red
    exit 1
}

# 隔离数据目录（用新变量名 BROWSER_POOL_HOME，与用户真实目录彻底分家）
$tmpHome = Join-Path ([System.IO.Path]::GetTempPath()) ('browser-pool-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $tmpHome -Force | Out-Null
$env:BROWSER_POOL_HOME = $tmpHome
$env:AGENTBROWSER_HOME = $null
Write-Host ('  隔离数据目录：' + $tmpHome) -ForegroundColor DarkGray
Write-Host ''

$panelStarted = $false
try {
    # ---- T1 命令面：只剩 farm / panel / stop ----
    $rh = Invoke-Df @('help')
    Test-Ok 'T1 help 退出码 0' ($rh.code -eq 0) ('code=' + $rh.code)
    Test-Ok 'T1 help 写明定位「浏览器池」' ($rh.out -match '浏览器池') $rh.out
    Test-Ok 'T1 help 有 farm list' ($rh.out -match 'farm list')
    Test-Ok 'T1 help 不再提场景' (-not ($rh.out -match '场景')) $rh.out

    # 测试环境关掉守护的「收纳」：测试机上有真实浏览器在跑（带调试端口），纳管会污染登记表、
    # 挤占上限、并发重写 farm.json 打架。守护的回收语义照常测。
    $wao = Invoke-Df @('farm', 'watch', 'adopt', 'off')
    Test-Ok 'T1 测试环境关收纳（watchAdopt=off）' (($wao.code -eq 0) -and ($wao.out -match '收纳模式=off')) $wao.out

    $rr = Invoke-Df @('run', 'x')
    Test-Ok 'T1 老命令 run 已删除（exit 1）' ($rr.code -eq 1) ('code=' + $rr.code + ' ' + $rr.out)
    $rn = Invoke-Df @('new', 'x')
    Test-Ok 'T1 老命令 new 已删除（exit 1）' ($rn.code -eq 1) ('code=' + $rn.code)
    $rs = Invoke-Df @('schedule', 'x')
    Test-Ok 'T1 老命令 schedule（建计划任务）已删除（exit 1）' ($rs.code -eq 1) ('code=' + $rs.code)

    # ---- T2 浏览器池：开 / 列 / 状态 / 复用 / 关 ----
    $fo = Invoke-Df @('farm', 'open', 't2-farm', 'about:blank')
    Test-Ok 'T2 能按名字开一个实例' (($fo.code -eq 0) -and ($fo.out -match '端口')) $fo.out
    $fl = Invoke-Df @('farm', 'list')
    Test-Ok 'T2 list 里有这个实例' ($fl.out -match 't2-farm') $fl.out
    $fs = Invoke-Df @('farm', 'status', 't2-farm')
    Test-Ok 'T2 status 报出端口和模式' (($fs.out -match '端口') -and ($fs.out -match 'headless')) $fs.out
    $f2 = Invoke-Df @('farm', 'open', 't2-farm')
    Test-Ok 'T2 同名再开是复用不重开' ($f2.out -match '已经在跑') $f2.out
    $fg = Invoke-Df @('farm', 'close', 't2-farm')
    Test-Ok 'T2 close 能关掉实例' (($fg.code -eq 0) -and ($fg.out -match '已关')) $fg.out
    $fo2 = Invoke-Df @('farm', 'open', 't2-farm2', 'about:blank')
    $null = Invoke-Df @('farm', 'close', 't2-farm2')
    Test-Ok 'T2 关掉再开能再起（端口以输出为准）' (($fo2.code -eq 0) -and ($fo2.out -match '端口')) $fo2.out

    # ---- T2b alert 两种写法 + openapp（文档写法必须真能跑）----
    $al1 = Invoke-Df @('farm', 'alert', 't2-farm', 'warn', '登录失效需要人工扫码')
    Test-Ok 'T2b alert 三参数写法可用' (($al1.code -eq 0) -and ($al1.out -match 'warn')) $al1.out
    $al2 = Invoke-Df @('farm', 'alert', 't2-farm', 'error|接口超时')
    Test-Ok 'T2b alert 管道写法可用' (($al2.code -eq 0) -and ($al2.out -match 'error')) $al2.out
    $oa = Invoke-Df @('farm', 'openapp', '__no_such_app__')
    Test-Ok 'T2b openapp 未知入口给明确报错' (($oa.code -eq 2) -or ($oa.code -eq 4)) $oa.out

    # ---- T3 两实例互不干扰 + 标签页 ----
    $a = Invoke-Df @('farm', 'open', 't3A', 'http://127.0.0.1:1/')
    $b = Invoke-Df @('farm', 'open', 't3B', 'http://127.0.0.1:1/')
    $pa = [regex]::Match($a.out, '端口 (\d+)').Groups[1].Value
    $pb = [regex]::Match($b.out, '端口 (\d+)').Groups[1].Value
    Test-Ok 'T3 两个实例拿到不同端口' (($pa -ne '') -and ($pb -ne '') -and ($pa -ne $pb)) ('A=' + $pa + ' B=' + $pb)
    $la = Invoke-Df @('farm', 'list')
    Test-Ok 'T3 两个实例各占一行（不串）' (($la.out -match 't3A') -and ($la.out -match 't3B')) $la.out
    $dt = Invoke-Df @('farm', 'tabs', 't3A')
    Test-Ok 'T3 能列出某实例的标签页' (($dt.code -eq 0) -and ($dt.out -match '标签页')) $dt.out

    # ---- T4 同实例新开标签页（不重登、不新增实例）----
    $tn = Invoke-Df @('farm', 'tabnew', 't3A', 'http://127.0.0.1:2/')
    Test-Ok 'T4 tabnew 能在同实例开新标签页' (($tn.code -eq 0) -and ($tn.out -match '(已开|标签页)')) $tn.out
    $dt2 = Invoke-Df @('farm', 'tabs', 't3A')
    Test-Ok 'T4 开完能读到这个标签页' ($dt2.out -match '127\.0\.0\.1:2') $dt2.out
    $null = Invoke-Df @('farm', 'close', 't3A')
    $null = Invoke-Df @('farm', 'close', 't3B')

    # ---- T5 后台入口表：webapps.json → CLI 能列出来（app/端口/状态/实例/网址）----
    $appFile = Join-Path $tmpHome 'webapps.json'
    [System.IO.File]::WriteAllText($appFile, '{"apps":[{"app":"Demo App","skill":"x","instance":"没有这个实例","url":"https://example.com/"}]}', (New-Object System.Text.UTF8Encoding($false)))
    $ap = Invoke-Df @('farm', 'apps')
    Test-Ok 'T5 apps 能列后台入口表' (($ap.code -eq 0) -and ($ap.out -match 'Demo App') -and ($ap.out -match ':\d+')) $ap.out
    Test-Ok 'T5 每行带实例名与状态' (($ap.out -match '实例=') -and ($ap.out -match '(已打开|实例在跑|实例没起)')) $ap.out

    # ---- T9 告警通道：farm alert 写 logs\alerts.jsonl ----
    $al = Invoke-Df @('farm', 'alert', 't9-alert', 'warn|测试告警-告警通道')
    Test-Ok 'T9 farm alert 能写告警（exit 0）' (($al.code -eq 0) -and ($al.out -match '已记录告警')) $al.out
    $af = Join-Path $tmpHome 'logs\alerts.jsonl'
    $ac = $(if (Test-Path $af) { Get-Content $af -Raw -Encoding UTF8 } else { '' })
    Test-Ok 'T9 alerts.jsonl 落了记录且 pushed=false' (($ac -match '测试告警-告警通道') -and ($ac -match '"pushed":false')) ''
    $al2 = Invoke-Df @('farm', 'alert', 't7-tidy')
    Test-Ok 'T9 farm alert 缺消息时报错（exit 4）' ($al2.code -eq 4) $al2.out

    # ---- T10 实例级 extraArgs + 模式按 farm.json 配置（open 不传第三参数时） ----
    $fj = Join-Path $tmpHome 'farm.json'
    $j = Get-Content $fj -Raw -Encoding UTF8 | ConvertFrom-Json
    $j.instances += [pscustomobject]@{ name = 't10-args'; headless = $false; lean = $false; extraArgs = @('--window-size=1111,777') }
    ($j | ConvertTo-Json -Depth 8) | Set-Content -Path $fj -Encoding UTF8
    $null = Invoke-Df @('farm', 'open', 't10-args')
    $j2 = Get-Content $fj -Raw -Encoding UTF8 | ConvertFrom-Json
    $p10 = [int](($j2.instances | Where-Object { $_.name -eq 't10-args' } | Select-Object -First 1).port)
    $cmd10 = ''
    for ($i = 0; $i -lt 12; $i++) {
        $cmd10 = (Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" | Where-Object { $_.CommandLine -match ('remote-debugging-port=' + $p10) -and $_.CommandLine -notmatch '--type=' } | Select-Object -First 1).CommandLine
        if ($cmd10) { break }
        Start-Sleep -Milliseconds 400
    }
    Test-Ok 'T10 extraArgs 进了 Chrome 命令行' ($cmd10 -match '1111,777') ''
    Test-Ok 'T10 配置 headless:false 时 open 起有头' (($cmd10 -ne '') -and (-not ($cmd10 -match '--headless'))) ''
    $null = Invoke-Df @('farm', 'close', 't10-args')

    # ---- T8 park：有头窗口挪屏幕外 / 无头直接跳过 ----
    $null = Invoke-Df @('farm', 'open', 't8-park', 'about:blank')
    $pk = Invoke-Df @('farm', 'park', 't8-park')
    Test-Ok 'T8 无头实例 park 直接跳过（exit 0）' (($pk.code -eq 0) -and ($pk.out -match '不用 park|本来就没窗口')) $pk.out
    $pkx = Invoke-Df @('farm', 'park', 'no-such-instance')
    Test-Ok 'T8 park 不存在的实例报错（exit 4）' ($pkx.code -eq 4) ('code=' + $pkx.code + ' ' + $pkx.out)
    $null = Invoke-Df @('farm', 'close', 't8-park')

    # ---- T6 面板：起 → 首页 / api/health / api/apps / api/activity → 停 ----
    $null = Invoke-Df @('stop')
    Start-Sleep -Milliseconds 700
    $rp = Invoke-Df @('panel', '-Port', ([string]$Script:Port), '-Bg')
    Test-Ok 'T6 面板能后台起' (($rp.code -eq 0) -and ($rp.out -match '已启动|已在后台启动')) $rp.out
    $panelStarted = $true
    $ok = $false
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 400
        $h = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')
        if ($h.ok) { $ok = $true; break }
    }
    Test-Ok 'T6 /api/health 能通' $ok $h.body
    $idx = Get-Http ('http://127.0.0.1:' + $Script:Port + '/')
    Test-Ok 'T6 首页标题是「浏览器池」' (($idx.ok) -and ($idx.body -match '浏览器池')) $idx.body.Substring(0, [Math]::Min(120, $idx.body.Length))
    Test-Ok 'T6 首页已无场景卡片' (-not ($idx.body -match '新建场景|试跑')) ''
    $ia = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/apps')
    Test-Ok 'T6 /api/apps 返回后台入口' (($ia.ok) -and ($ia.body -match '"app":"Demo App"')) $ia.body
    $is = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/schedule')
    Test-Ok 'T6 /api/schedule 死接口已删（不该再返回 200）' (-not $is.ok) ('ok=' + $is.ok)
    $iact = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/activity?limit=5')
    Test-Ok 'T6 /api/activity 返回任务分组与实例状态' (($iact.ok) -and ($iact.body -match '"running"') -and ($iact.body -match '"tasks"')) $iact.body.Substring(0, [Math]::Min(160, $iact.body.Length))
    $iact2 = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/activity?act=drain')
    Test-Ok 'T6 /api/activity drain 能跑' (($iact2.ok) -and ($iact2.body -match 'drained')) $iact2.body
    $ir = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/old-route')
    Test-Ok 'T6 旧路由已删（404）' (-not $ir.ok) $ir.body
    $st = Invoke-Df @('stop')
    Test-Ok 'T6 stop 能停面板' ($st.code -eq 0) $st.out
    $panelStarted = $false

    # ---- T13 任务分段：farm task 开新段，日志按任务分开 ----
    $null = Invoke-Df @('farm', 'open', 't13-task', 'about:blank')
    $tk1 = Invoke-Df @('farm', 'task', 't13-task', 'T13 任务甲')
    Test-Ok 'T13 farm task 能开新任务段' (($tk1.code -eq 0) -and ($tk1.out -match '已开新任务段')) $tk1.out
    Start-Sleep -Milliseconds 800
    $tk2 = Invoke-Df @('farm', 'task', 't13-task', 'T13 任务乙')
    Test-Ok 'T13 再开一个任务段 id 不同' (($tk2.code -eq 0) -and ($tk2.out -match '任务乙')) $tk2.out
    $raw13 = ''
    try { $raw13 = [System.IO.File]::ReadAllText((Join-Path $tmpHome 'farm.json')) } catch { }
    Test-Ok 'T13 farm.json 里记了任务名' ($raw13 -match 'T13 任务乙') ('len=' + $raw13.Length)
    $null = Invoke-Df @('farm', 'close', 't13-task')

    # ---- T14 扫端口与收编防护 ----
    $sc = Invoke-Df @('farm', 'scan')
    Test-Ok 'T14 farm scan 能跑' (($sc.code -eq 0) -and ($sc.out -match '带调试端口')) $sc.out
    $a0 = Invoke-Df @('farm', 'adopt')
    Test-Ok 'T14 adopt 不带参数被拒（exit 4）' ($a0.code -eq 4) ('exit=' + $a0.code + ' ' + $a0.out)
    $a1 = Invoke-Df @('farm', 'adopt', '99999')
    Test-Ok 'T14 adopt 端口不存在被拒（exit 4）' ($a1.code -eq 4) ('exit=' + $a1.code + ' ' + $a1.out)

    # ---- T15 收纳守护：开 / 不重复起 / 关总开关 ----
    $w1 = Invoke-Df @('farm', 'watch', 'on')
    $pid1 = [regex]::Match($w1.out, 'PID (\d+)').Groups[1].Value
    Test-Ok 'T15 farm watch on 能起守护' (($w1.code -eq 0) -and ($w1.out -match '收纳守护已开') -and ($pid1 -ne '')) $w1.out
    Start-Sleep -Milliseconds 800
    $w2 = Invoke-Df @('farm', 'watch', 'on')
    $pid2 = [regex]::Match($w2.out, 'PID (\d+)').Groups[1].Value
    Test-Ok 'T15 已在跑时不重复起（PID 不变）' (($w2.code -eq 0) -and ($pid2 -eq $pid1)) ($w2.out)
    $w3 = Invoke-Df @('farm', 'watch', 'off')
    Test-Ok 'T15 farm watch off 关总开关' (($w3.code -eq 0) -and ($w3.out -match '收纳守护已关') -and ($w3.out -match 'watchEnabled')) $w3.out

    # ---- T15b 强制收纳：off 之后 farm 命令不得再拉起；on 之后自动在 ----
    # 轮询等守护退出（一轮 = 3 秒 sleep + sweep 时长，实例多时退出要 10 秒+，固定 sleep 会抖）
    $aliveAfterOff = $true
    for ($i15 = 0; $i15 -lt 10; $i15++) {
        Start-Sleep -Seconds 2
        $aliveAfterOff = $false
        try { if ($pid1 -and (Get-Process -Id ([int]$pid1) -ErrorAction Stop)) { $aliveAfterOff = $true } } catch { }
        if (-not $aliveAfterOff) { break }
    }
    Test-Ok 'T15b off 后守护进程真退了（20 秒内）' (-not $aliveAfterOff) ('pid=' + $pid1)
    $null = Invoke-Df @('farm', 'list')
    Start-Sleep -Seconds 2
    $aliveAfterList = $false
    try { if ($pid1 -and (Get-Process -Id ([int]$pid1) -ErrorAction Stop)) { $aliveAfterList = $true } } catch { }
    Test-Ok 'T15b off 后 farm list 不再拉起守护（总开关生效）' (-not $aliveAfterList) ''
    $wOn = Invoke-Df @('farm', 'watch', 'on')
    $pidOn = [regex]::Match($wOn.out, 'PID (\d+)').Groups[1].Value
    $null = Invoke-Df @('farm', 'list')   # 有总开关时这条不该再起第二个
    Start-Sleep -Milliseconds 900
    $daemonProcs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match ('watch.*run') -and $_.CommandLine -match [regex]::Escape($Script:Df) })
    Test-Ok 'T15b on 后守护在跑且只有一个' (($pidOn -ne '') -and ($daemonProcs.Count -eq 1)) ('procs=' + $daemonProcs.Count)

    # ---- T16 白名单：设 / 读回 / 重置 + 不被 routine 操作洗掉 ----
    $ws = Invoke-Df @('farm', 'whitelist', '9551,9552')
    $fj16 = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Test-Ok 'T16 whitelist 能保存' (($ws.code -eq 0) -and (@($fj16.excludePorts) -contains 9551) -and (@($fj16.excludePorts) -contains 9552)) $ws.out
    $wv = Invoke-Df @('farm', 'whitelist')
    Test-Ok 'T16 whitelist 能查看' (($wv.code -eq 0) -and ($wv.out -match '9551') -and ($wv.out -match '9552')) $wv.out
    $wr = Invoke-Df @('farm', 'whitelist', 'reset')
    $fj16b = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Test-Ok 'T16 whitelist reset 回默认' (($wr.code -eq 0) -and (@($fj16b.excludePorts) -contains 9222) -and (@($fj16b.excludePorts) -contains 9223)) $wr.out
    # 配置不被 routine 操作洗掉（底版 bug 的回归测试）
    $null = Invoke-Df @('farm', 'whitelist', '9551')
    $null = Invoke-Df @('farm', 'open', 't16-keep', 'about:blank')
    $null = Invoke-Df @('farm', 'goto', 't16-keep', 'about:blank')
    $null = Invoke-Df @('farm', 'close', 't16-keep')
    $fj16c = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Test-Ok 'T16 open/goto/close 之后白名单还在（不被洗掉）' (@($fj16c.excludePorts) -contains 9551) ($fj16c | ConvertTo-Json -Compress -Depth 3)

    # ---- T17 回收参数：设 / 读回 ----
    $rc = Invoke-Df @('farm', 'recycle', '25', '12')
    Test-Ok 'T17 recycle 能设参数' (($rc.code -eq 0) -and ($rc.out -match '25')) $rc.out
    $fj17 = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Test-Ok 'T17 参数落盘（idleMin/tabIdleMin）' (($fj17.idleMin -eq 25) -and ($fj17.tabIdleMin -eq 12)) ($fj17 | ConvertTo-Json -Compress -Depth 3)
    $rv = Invoke-Df @('farm', 'recycle')
    Test-Ok 'T17 recycle 能查看' (($rv.code -eq 0) -and ($rv.out -match '25')) $rv.out

    # ---- T18 空闲回收真跑一轮：连着不杀 → 断开就收 → profile 还在 ----
    $fo18 = Invoke-Df @('farm', 'open', 't18-idle', 'about:blank')
    $p18 = [int][regex]::Match($fo18.out, '端口 (\d+)').Groups[1].Value
    Test-Ok 'T18 起一个实例准备回收' (($fo18.code -eq 0) -and ($p18 -gt 0)) $fo18.out
    # 反例准备先做：占住一个到调试端口的 TCP 连接（模拟任务正在 CDP 驱动），
    # 占稳了再把 lastUsedAt 改成 5 分钟前、阈值压到 1 分钟——防守护在窗口期抢先回收
    $cli18 = New-Object System.Net.Sockets.TcpClient
    $cli18.Connect('127.0.0.1', $p18)
    Start-Sleep -Milliseconds 500
    $fj18 = Join-Path $tmpHome 'farm.json'
    $j18 = Get-Content $fj18 -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($it18 in $j18.instances) { if ($it18.name -eq 't18-idle') { $it18.lastUsedAt = (Get-Date).AddMinutes(-5).ToString('s') } }
    # 空闲判定取「lastUsedAt 与最近活动事件」较新者：open 时切段冲日志会写一条 fresh 的 load 事件，
    # 光倒填 lastUsedAt 压不过它，得把该实例的活动行 ts 一起倒填（产品行为没错，是测试的加速能力要同步）
    $actF18 = Join-Path $tmpHome 'logs\activity.jsonl'
    if (Test-Path -LiteralPath $actF18) {
        $old18 = (Get-Date).AddMinutes(-5).ToString('s')
        $lns18 = @([System.IO.File]::ReadAllLines($actF18, [System.Text.Encoding]::UTF8) | ForEach-Object { if ($_ -match '"name":"t18-idle"') { $_ -replace '"ts":"[^"]*"', ('"ts":"' + $old18 + '"') } else { $_ } })
        [System.IO.File]::WriteAllText($actF18, (($lns18 -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    }
    ($j18 | ConvertTo-Json -Depth 8) | Set-Content -Path $fj18 -Encoding UTF8
    $null = Invoke-Df @('farm', 'recycle', '1', '0')
    $sw1 = Invoke-Df @('farm', 'recycle', 'sweep')
    $live18a = $false
    try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $p18); $c.Close(); $live18a = $true } catch { }
    Test-Ok 'T18 有客户端连接时空闲也不杀（不误杀保底）' ($live18a) ($sw1.out)
    $cli18.Close(); $cli18.Dispose()
    Start-Sleep -Seconds 2   # 给 TCP 关闭握手留窗口，防 Established 残影误判忙碌
    # 断开后应该被收掉：手动 sweep 或守护（每 3 秒也在扫）谁先干都算——只认结果
    $sw2 = Invoke-Df @('farm', 'recycle', 'sweep')
    $deadBy = 0
    for ($i18 = 0; $i18 -lt 5; $i18++) {
        $liveX = $false
        try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $p18); $c.Close(); $liveX = $true } catch { }
        if (-not $liveX) { $deadBy = $i18; break }
        Start-Sleep -Seconds 2
    }
    Test-Ok 'T18 断开后空闲实例被回收（手动或守护，10 秒内）' ($deadBy -ge 0 -and -not $liveX) ($sw2.out)
    $prof18 = Join-Path $tmpHome ('browser\farm_t18-idle')
    Test-Ok 'T18 实例关了但 profile 还在（登录态不丢）' (Test-Path -LiteralPath $prof18) $prof18
    # 日志行在端口死之后最多几秒才落笔（Stop 的确认循环），轮询等它出现而不是读一次就判
    $wl18 = ''
    $gotLine18 = $false
    for ($i18 = 0; $i18 -lt 6; $i18++) {
        try { $wl18 = Get-Content (Join-Path $tmpHome 'logs\watch.log') -Raw -Encoding UTF8 } catch { }
        if ($wl18 -match '回收实例.*t18-idle') { $gotLine18 = $true; break }
        Start-Sleep -Seconds 2
    }
    Test-Ok 'T18 watch.log 记了回收行' $gotLine18 ($wl18)
    $null = Invoke-Df @('farm', 'recycle', '30', '15')   # 参数还原，别影响后面

    # ---- T18b tab 级回收：有连接一个不收；断开后死 tab 收到剩 1（独立审查揪出的缺口补测）----
    $fb18b = Invoke-Df @('farm', 'open', 't18b-tabs', 'http://127.0.0.1:1/')
    $p18b = [int][regex]::Match($fb18b.out, '端口 (\d+)').Groups[1].Value
    $null = Invoke-Df @('farm', 'tabnew', 't18b-tabs', 'http://127.0.0.1:2/')
    $t18b0 = Invoke-Df @('farm', 'tabs', 't18b-tabs')
    Test-Ok 'T18b 起实例带 2 个非空 tab' (($p18b -gt 0) -and (([regex]::Matches($t18b0.out, '127\.0\.0\.1:[12]/')).Count -ge 2)) $t18b0.out
    $fjb = Join-Path $tmpHome 'farm.json'
    $jb = Get-Content $fjb -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($itb in $jb.instances) { if ($itb.name -eq 't18b-tabs') { $itb.lastUsedAt = (Get-Date).AddMinutes(-5).ToString('s') } }
    # 同 T18：活动行 ts 一起倒填
    if (Test-Path -LiteralPath $actF18) {
        $old18b = (Get-Date).AddMinutes(-5).ToString('s')
        $lns18b = @([System.IO.File]::ReadAllLines($actF18, [System.Text.Encoding]::UTF8) | ForEach-Object { if ($_ -match '"name":"t18b-tabs"') { $_ -replace '"ts":"[^"]*"', ('"ts":"' + $old18b + '"') } else { $_ } })
        [System.IO.File]::WriteAllText($actF18, (($lns18b -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    }
    ($jb | ConvertTo-Json -Depth 8) | Set-Content -Path $fjb -Encoding UTF8
    $null = Invoke-Df @('farm', 'recycle', '0', '1')   # 实例层关掉，只测 tab 层
    # 占住到调试端口的连接（任务正纯 CDP 驱动、不碰 farm 命令）→ 一个 tab 都不许收
    $clib = New-Object System.Net.Sockets.TcpClient
    $clib.Connect('127.0.0.1', $p18b)
    Start-Sleep -Milliseconds 500
    $swb1 = Invoke-Df @('farm', 'recycle', 'sweep')
    $t18b1 = Invoke-Df @('farm', 'tabs', 't18b-tabs')
    Test-Ok 'T18b 有客户端连接时 tab 一个不收' (([regex]::Matches($t18b1.out, '127\.0\.0\.1:[12]/')).Count -ge 2) ($swb1.out + ' | ' + $t18b1.out)
    $clib.Close(); $clib.Dispose()
    Start-Sleep -Seconds 3
    # 轮询等「收到剩 1」：手动 sweep 可能撞上守护的瞬态探活连接被误判忙碌，单次断言会抖
    $t18b2 = @{ out = '' }
    $tabsLeft = -1
    for ($i18b = 0; $i18b -lt 5; $i18b++) {
        $null = Invoke-Df @('farm', 'recycle', 'sweep')
        $t18b2 = Invoke-Df @('farm', 'tabs', 't18b-tabs')
        $tabsLeft = ([regex]::Matches($t18b2.out, '127\.0\.0\.1:[12]/')).Count
        if ($tabsLeft -eq 1) { break }
        Start-Sleep -Seconds 2
    }
    Test-Ok 'T18b 断开后死 tab 收到剩 1' ($tabsLeft -eq 1) $t18b2.out
    $null = Invoke-Df @('farm', 'close', 't18b-tabs')
    $null = Invoke-Df @('farm', 'recycle', '30', '15')   # 参数还原

    # ---- T19 无头→有头→无头：标签页还原 ----
    $null = Invoke-Df @('farm', 'open', 't19-vis', 'http://127.0.0.1:1/')
    $null = Invoke-Df @('farm', 'tabnew', 't19-vis', 'http://127.0.0.1:2/')
    $null = Invoke-Df @('farm', 'tabnew', 't19-vis', 'http://127.0.0.1:3/')
    $t19a = Invoke-Df @('farm', 'tabs', 't19-vis')
    Test-Ok 'T19 切换前有 3 个标签页' (([regex]::Matches($t19a.out, '127\.0\.0\.1:[123]')).Count -ge 3) $t19a.out
    $sh = Invoke-Df @('farm', 'show', 't19-vis')
    Test-Ok 'T19 show 切有头成功' (($sh.code -eq 0) -and ($sh.out -match 'headful')) $sh.out
    $t19b = Invoke-Df @('farm', 'tabs', 't19-vis')
    Test-Ok 'T19 切有头后标签页还原（3 个都在）' (([regex]::Matches($t19b.out, '127\.0\.0\.1:[123]')).Count -ge 3) $t19b.out
    $hd = Invoke-Df @('farm', 'hide', 't19-vis')
    Test-Ok 'T19 hide 收回无头成功' (($hd.code -eq 0) -and ($hd.out -match 'headless')) $hd.out
    $t19c = Invoke-Df @('farm', 'tabs', 't19-vis')
    Test-Ok 'T19 收回无头后标签页还在' (([regex]::Matches($t19c.out, '127\.0\.0\.1:[123]')).Count -ge 3) $t19c.out
    $null = Invoke-Df @('farm', 'close', 't19-vis')

    # ---- T20 外部浏览器解析（纯函数，拿假进程对象测真代码）----
    # 从真文件里按 AST 抠出函数定义文本，先定义再调用——防「测的是拷贝」假绿
    $ast20 = [System.Management.Automation.Language.Parser]::ParseFile($Script:Df, [ref]$null, [ref]$null)
    $fn20 = @($ast20.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Get-BrowsersFromProcs' }, $true))
    Test-Ok 'T20 找到 Get-BrowsersFromProcs 函数' ($fn20.Count -eq 1) ('found=' + $fn20.Count)
    if ($fn20.Count -eq 1) {
        $null = Invoke-Expression $fn20[0].Extent.Text
        $fake20 = @(
            [pscustomobject]@{ ProcessId = 101; CommandLine = 'chrome.exe --remote-debugging-port=9701 --user-data-dir="C:\tmp\a"' }
            [pscustomobject]@{ ProcessId = 102; CommandLine = 'chrome.exe --remote-debugging-port=9702' }
            [pscustomobject]@{ ProcessId = 103; CommandLine = 'chrome.exe --type=renderer --remote-debugging-port=9703' }
            [pscustomobject]@{ ProcessId = 104; CommandLine = 'chrome.exe --no-debug' }
        )
        $reg20 = @{}
        $out20 = Get-BrowsersFromProcs $fake20 $reg20 @(9701)
        Test-Ok 'T20 带端口+带 profile 的能解析' (@($out20 | Where-Object { $_.port -eq 9701 }).Count -eq 1) ''
        Test-Ok 'T20 白名单端口标 excluded' ((@($out20 | Where-Object { $_.port -eq 9701 })[0]).excluded -eq $true) ''
        Test-Ok 'T20 没带 user-data-dir 的也看得见（Agent 放宽）' (@($out20 | Where-Object { $_.port -eq 9702 -and $_.profile -eq '' }).Count -eq 1) ''
        Test-Ok 'T20 子进程（--type=）不算' (@($out20 | Where-Object { $_.port -eq 9703 }).Count -eq 0) ''
        Test-Ok 'T20 没端口的看不见' (@($out20 | Where-Object { $_.pid -eq 104 }).Count -eq 0) ''
        $reg20b = @{ 9701 = '已登记的' }
        $out20b = Get-BrowsersFromProcs $fake20 $reg20b @(9222)
        $hit20b = @($out20b | Where-Object { $_.port -eq 9701 })[0]
        Test-Ok 'T20 已登记端口标 managed 且带名字' (($hit20b.managed -eq $true) -and ($hit20b.name -eq '已登记的')) ''
    }

    # ---- T21 端口唯一映射：同名派生同端口（9360-9399 段），forget 重开不变 ----
    # 先挑一个派生值不撞已登记端口的实例名：套件前面已登记十来个实例，撞上会触发后探、断言就抖了
    $fj21 = Join-Path $tmpHome 'farm.json'
    $used21 = @()
    if (Test-Path -LiteralPath $fj21) {
        try { foreach ($u21 in @(Get-Content $fj21 -Raw -Encoding UTF8 | ConvertFrom-Json).instances) { if ($u21 -and $u21.port) { $used21 += [int]$u21.port } } } catch { }
    }
    $name21 = ''
    $der21 = 0
    foreach ($try21 in @('t21-map', 't21-mapB', 't21-mapC', 't21-mapD', 't21-mapE')) {
        $pn21 = Invoke-Df @('farm', 'port', $try21)
        $d21 = [int][regex]::Match($pn21.out, '派生端口 (\d+)').Groups[1].Value
        if (($d21 -ge 9360) -and ($d21 -le 9399) -and ($used21 -notcontains $d21)) { $name21 = $try21; $der21 = $d21; break }
    }
    Test-Ok 'T21 farm port 能查派生端口且落在 9360-9399 段' (($name21 -ne '') -and ($der21 -ge 9360)) ('name=' + $name21 + ' der=' + $der21)
    $fo21 = Invoke-Df @('farm', 'open', $name21, 'about:blank')
    $p21 = [int][regex]::Match($fo21.out, '端口 (\d+)').Groups[1].Value
    Test-Ok 'T21 open 直接拿到派生端口（同名跨机器一致）' ($p21 -eq $der21) ('open=' + $p21 + ' der=' + $der21)
    $pn22 = Invoke-Df @('farm', 'port', $name21)
    Test-Ok 'T21 登记后 farm port 报同端口（=派生值）' (([int][regex]::Match($pn22.out, '端口 (\d+)').Groups[1].Value) -eq $p21) $pn22.out
    $null = Invoke-Df @('farm', 'close', $name21)
    $null = Invoke-Df @('farm', 'forget', $name21)   # 删登记模拟重装：派生值必须不变
    $fo21b = Invoke-Df @('farm', 'open', $name21, 'about:blank')
    $p21b = [int][regex]::Match($fo21b.out, '端口 (\d+)').Groups[1].Value
    Test-Ok 'T21 forget 后重开仍是同派生端口（跨重装一致）' ($p21b -eq $der21) ('re=' + $p21b + ' der=' + $der21)
    $null = Invoke-Df @('farm', 'close', $name21)
    $null = Invoke-Df @('farm', 'forget', $name21)

    # ---- T22 收纳模式三态：set/get/落盘 + 老布尔值归一 ----
    # 先把本机当前可见的带端口浏览器全部加白再开 strong：守护在 strong 下的几秒里也不许碰真实浏览器
    $extPorts22 = @()
    try {
        $extPorts22 = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match '--remote-debugging-port=(\d+)' } |
            ForEach-Object { [int]$Matches[1] } | Sort-Object -Unique)
    } catch { }
    if ($extPorts22.Count -gt 0) { $null = Invoke-Df @('farm', 'whitelist', (($extPorts22 -join ','))) }
    $s22 = Invoke-Df @('farm', 'watch', 'adopt', 'strong')
    $fj22 = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Test-Ok 'T22 strong 能设置并落盘' (($s22.code -eq 0) -and ([string]$fj22.watchAdopt -eq 'strong')) ($s22.out)
    $v22 = Invoke-Df @('farm', 'watch', 'adopt')
    Test-Ok 'T22 查询显示 strong 含说明' (($v22.out -match 'strong') -and ($v22.out -match '强收编')) $v22.out
    $null = Invoke-Df @('farm', 'watch', 'adopt', 'on')   # on=see 别名
    $fj22b = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Test-Ok 'T22 on 归一为 see（别名兼容）' ([string]$fj22b.watchAdopt -eq 'see') ('val=' + $fj22b.watchAdopt)
    # 老布尔值兼容：手改回 true/false，读取层必须归一
    $fj22b.watchAdopt = $true
    ($fj22b | ConvertTo-Json -Depth 8) | Set-Content -Path (Join-Path $tmpHome 'farm.json') -Encoding UTF8
    $v22b = Invoke-Df @('farm', 'watch', 'adopt')
    Test-Ok 'T22 老值 true 归一为 see' ($v22b.out -match '当前收纳模式：see') $v22b.out
    $null = Invoke-Df @('farm', 'watch', 'adopt', 'off')   # 还原成测试环境的安全模式
    $fj22c = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Test-Ok 'T22 off 落盘（测试环境安全态）' ([string]$fj22c.watchAdopt -eq 'off') ''

    # ---- T12 有浏览器在用时面板必须在（farm open 会确保面板存活）----
    $null = Invoke-Df @('farm', 'open', 't12-auto', 'about:blank')
    $ok12 = $false
    for ($i12 = 0; $i12 -lt 24; $i12++) {
        Start-Sleep -Milliseconds 500
        $h12 = Get-Http ('http://127.0.0.1:9410/api/health')
        if ($h12.ok) { $ok12 = $true; break }
    }
    Test-Ok 'T12 有实例在跑时面板（9410）活着' $ok12 $h12.body
    $act12 = Invoke-Df @('farm', 'close', 't12-auto')
    Test-Ok 'T12 测试实例能关掉' ($act12.code -eq 0) $act12.out

    # ---- T23 并发 farm open 同名只许起一个实例（跨进程锁；旧版实测 3 并发起 6 个 Chrome 抢同一 profile）----
    $p23 = @()
    foreach ($i23 in 1..3) {
        $p23 += Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $Script:Df + '" farm open t23-lock about:blank') -WindowStyle Hidden -PassThru
        Start-Sleep -Milliseconds 80
    }
    foreach ($x23 in $p23) { if (-not $x23.WaitForExit(180000)) { try { Stop-Process -Id $x23.Id -Force -ErrorAction SilentlyContinue } catch { } } }
    Start-Sleep -Seconds 2
    # 只数「主进程」：renderer/gpu/crashpad 子进程命令行里也带 profile 和端口，会把数量算多
    $m23 = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" | Where-Object { $_.CommandLine -match 'farm_t23-lock' -and $_.CommandLine -match '--remote-debugging-port=' -and $_.CommandLine -notmatch '--type=' })
    Test-Ok 'T23 3 个并发 open 同名只起一个浏览器主进程' ($m23.Count -eq 1) ('mains=' + $m23.Count)
    $fjN = Join-Path $tmpHome 'farm.json'
    $rows23 = @()
    if (Test-Path -LiteralPath $fjN) {
        try { $j23 = [System.IO.File]::ReadAllText($fjN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json; $rows23 = @($j23.instances | Where-Object { [string]$_.name -eq 't23-lock' }) } catch { }
    }
    Test-Ok 'T23 并发后登记仍只有一行' ($rows23.Count -eq 1) ('rows=' + $rows23.Count)
    $null = Invoke-Df @('farm', 'close', 't23-lock')
    $null = Invoke-Df @('farm', 'forget', 't23-lock')

    # ---- T24 操作日志隐私：开关 / 遮罩高危确认 / 保留期 / 清空 ----
    $set24 = Join-Path $tmpHome 'logs\settings.json'
    $actF = Join-Path $tmpHome 'logs\activity.jsonl'
    $l0 = Invoke-Df @('farm', 'log', 'status')
    Test-Ok 'T24 status 默认：开·只留当天·已遮罩' (($l0.code -eq 0) -and ($l0.out -match '只留当天') -and ($l0.out -match '已遮罩') -and ($l0.out -match '不按行数截断')) $l0.out
    $null = Invoke-Df @('farm', 'log', 'off')
    $s1 = if (Test-Path -LiteralPath $set24) { [System.IO.File]::ReadAllText($set24, [System.Text.Encoding]::UTF8) } else { '' }
    Test-Ok 'T24 log off 落盘 activityLog=false' ($s1 -match '"activityLog":\s*false') $s1
    $null = Invoke-Df @('farm', 'log', 'on')
    $s1b = if (Test-Path -LiteralPath $set24) { [System.IO.File]::ReadAllText($set24, [System.Text.Encoding]::UTF8) } else { '' }
    Test-Ok 'T24 log on 恢复 true' ($s1b -match '"activityLog":\s*true') $s1b
    $m0 = Invoke-Df @('farm', 'log', 'mask', 'off')
    Test-Ok 'T24 mask off 不带 -Yes 被拒（exit 4）' ($m0.code -eq 4) ('exit=' + $m0.code)
    $m0b = if (Test-Path -LiteralPath $set24) { [System.IO.File]::ReadAllText($set24, [System.Text.Encoding]::UTF8) } else { '' }
    Test-Ok 'T24 被拒时 mask 仍是 true' ($m0b -match '"mask":\s*true') $m0b
    $m1 = Invoke-Df @('farm', 'log', 'mask', 'off', '-Yes')
    $m1b = if (Test-Path -LiteralPath $set24) { [System.IO.File]::ReadAllText($set24, [System.Text.Encoding]::UTF8) } else { '' }
    Test-Ok 'T24 mask off -Yes 生效（落盘 false）' (($m1.code -eq 0) -and ($m1b -match '"mask":\s*false')) ('exit=' + $m1.code + ' ' + $m1b)
    $null = Invoke-Df @('farm', 'log', 'mask', 'on')
    $d0 = Invoke-Df @('farm', 'log', 'days', '0')
    Test-Ok 'T24 days 0 被拒（exit 4）' ($d0.code -eq 4) ('exit=' + $d0.code)
    $d1 = Invoke-Df @('farm', 'log', 'days', '3')
    Test-Ok 'T24 days 3 能改保留期' (($d1.code -eq 0) -and ($d1.out -match '3 天')) $d1.out
    $null = Invoke-Df @('farm', 'log', 'days', '1')
    # 保留口径：当天 2500 行全留、跨天 5 行清掉（farm log status 顺手触发轮转）
    $today24 = (Get-Date).ToString('yyyy-MM-dd')
    $yest24 = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
    $sb24 = New-Object System.Text.StringBuilder
    for ($k24 = 0; $k24 -lt 2500; $k24++) { [void]$sb24.AppendLine('{"ts":"' + $today24 + 'T09:00:00","name":"t24","act":"click","text":"s' + $k24 + '"}') }
    for ($k24 = 0; $k24 -lt 5; $k24++) { [void]$sb24.AppendLine('{"ts":"' + $yest24 + 'T23:00:00","name":"t24","act":"click","text":"old' + $k24 + '"}') }
    New-Item -ItemType Directory -Path (Join-Path $tmpHome 'logs') -Force | Out-Null
    [System.IO.File]::WriteAllText($actF, $sb24.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    $null = Invoke-Df @('farm', 'log', 'status')
    $lines24 = @([System.IO.File]::ReadAllLines($actF, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() })
    Test-Ok 'T24 当天日志不按行数截断（2500 行全留）' ($lines24.Count -eq 2500) ('lines=' + $lines24.Count)
    $old24 = @($lines24 | Where-Object { $_ -match $yest24 }).Count
    Test-Ok 'T24 跨天的行自动清掉' ($old24 -eq 0) ('old=' + $old24)
    $p24 = Invoke-Df @('farm', 'log', 'purge')
    Test-Ok 'T24 purge 删掉日志文件' (($p24.code -eq 0) -and (-not (Test-Path -LiteralPath $actF))) $p24.out

    # ---- T25 遮罩连网址 query 一起遮（token/订单号不明文落盘；file:// 的 query Chrome 会保留）----
    # 先停掉 T12 自动调起的 9410 面板：它占着 pid 文件会让「panel -Port 9433 -Bg」被判成「已在跑」拒起
    $null = Invoke-Df @('stop')
    Start-Sleep -Milliseconds 600
    $null = Invoke-Df @('panel', '-Port', ([string]$Script:Port), '-Bg')
    for ($i25a = 0; $i25a -lt 25; $i25a++) { Start-Sleep -Milliseconds 400; if ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok) { break } }
    Test-Ok 'T25 测试端口面板在跑' ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok) ('port=' + $Script:Port)
    $web25 = Join-Path $tmpHome 'web25'
    New-Item -ItemType Directory -Force -Path $web25 | Out-Null
    Set-Content -Path (Join-Path $web25 'q.html') -Value '<html><body><button id="b">AUTOQ</button><script>setTimeout(function(){document.getElementById("b").dispatchEvent(new MouseEvent("click",{bubbles:true}))},500)</script></body></html>' -Encoding ASCII
    $u25 = 'file:///' + ((Join-Path $web25 'q.html') -replace '\\', '/') + '?token=SECRET123&orderId=98765'
    $null = Invoke-Df @('farm', 'open', 't25-mask', $u25)
    $got25 = $false
    $body25 = ''
    for ($i25 = 0; $i25 -lt 12; $i25++) {
        Start-Sleep -Seconds 2
        $null = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/activity?act=drain&name=t25-mask')
        if (Test-Path -LiteralPath $actF) {
            $body25 = [System.IO.File]::ReadAllText($actF, [System.Text.Encoding]::UTF8)
            if (($body25 -match '"act":"load"') -and ($body25 -match 'q\.html')) { $got25 = $true; break }
        }
    }
    Test-Ok 'T25 带查询串页面的事件能落盘（埋点活着）' $got25 ('len=' + $body25.Length)
    # 断言用带前缀的整词：裸数字会被临时目录 GUID 里的随机串误伤
    $leak25 = @()
    if ($body25) { $leak25 = @($body25 -split "`n" | Where-Object { $_ -match 'SECRET123|orderId=|token=' } | Select-Object -First 3) }
    Test-Ok 'T25 遮罩时 token 不明文落盘' (($body25 -notmatch 'SECRET123') -and ($body25 -notmatch 'orderId=') -and ($body25 -notmatch 'token=')) ($leak25 -join ' ;; ')
    Test-Ok 'T25 网址保留路径、query 标注已隐藏' (($body25 -match 'q\.html') -and ($body25 -match '已隐藏')) ''
    $null = Invoke-Df @('farm', 'close', 't25-mask')
    $null = Invoke-Df @('farm', 'forget', 't25-mask')

    # ---- T26 登录闸门：未登录先切有头，登录成功才转无头收纳 ----
    $web26 = Join-Path $tmpHome 'web26'
    New-Item -ItemType Directory -Force -Path (Join-Path $web26 'login'), (Join-Path $web26 'home'), (Join-Path $web26 'portal') | Out-Null
    Set-Content -Path (Join-Path $web26 'login\index.html') -Value '<html><body>LOGIN</body></html>' -Encoding ASCII
    Set-Content -Path (Join-Path $web26 'home\index.html') -Value '<html><body>HOME</body></html>' -Encoding ASCII
    $pb26 = '<p>' + ('Enterprise portal content line for layout test. ' * 60) + '</p><input type="password" id="pw"><button>Enter</button>'
    Set-Content -Path (Join-Path $web26 'portal\index.html') -Value ('<html><head><title>Enterprise Portal</title></head><body>' + $pb26 + '</body></html>') -Encoding ASCII
    $login26 = 'file:///' + ((Join-Path $web26 'login\index.html') -replace '\\', '/')
    $home26 = 'file:///' + ((Join-Path $web26 'home\index.html') -replace '\\', '/')
    $portal26 = 'file:///' + ((Join-Path $web26 'portal\index.html') -replace '\\', '/')
    $o26a = Invoke-Df @('farm', 'open', 't26', $login26, '-LoginTimeout', '4')
    $j26a = [System.IO.File]::ReadAllText($fjN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $i26a = @($j26a.instances | Where-Object { [string]$_.name -eq 't26' })
    Test-Ok 'T26 停在登录页 → 退出码 3' ($o26a.code -eq 3) ('code=' + $o26a.code + ' ' + $o26a.out.Trim())
    Test-Ok 'T26 登录页 → 自动切有头（登记 headless=false）' (($i26a.Count -eq 1) -and (-not [bool]$i26a[0].headless)) ('headless=' + $i26a[0].headless)
    Test-Ok 'T26 等登录标记 loginPending=true、期望模式另存' (($i26a.Count -eq 1) -and [bool]$i26a[0].loginPending -and [bool]$i26a[0].loginDesiredHeadless) ('pending=' + $i26a[0].loginPending)
    $null = Invoke-Df @('farm', 'goto', 't26', $home26)
    Start-Sleep -Seconds 2
    $l26b = Invoke-Df @('farm', 'login', 't26', '-LoginTimeout', '6')
    $j26b = [System.IO.File]::ReadAllText($fjN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $i26b = @($j26b.instances | Where-Object { [string]$_.name -eq 't26' })
    Test-Ok 'T26 登录成功 → 自动收纳（退出码 0、输出已收纳）' (($l26b.code -eq 0) -and ($l26b.out -match '已收纳')) $l26b.out.Trim()
    Test-Ok 'T26 收纳后 headless=true、等登录标记已清' (($i26b.Count -eq 1) -and [bool]$i26b[0].headless -and (-not [bool]$i26b[0].loginPending)) ('headless=' + $i26b[0].headless)
    $l26c = Invoke-Df @('farm', 'login', 't26', '-LoginTimeout', '6')
    Test-Ok 'T26 已登录再安检 → 不重启实例' (($l26c.code -eq 0) -and ($l26c.out -match '登录态正常') -and ($l26c.out -notmatch '已关')) $l26c.out.Trim()
    $o26d = Invoke-Df @('farm', 'open', 't26')
    Test-Ok 'T26 已登录实例 open 不触发登录安检' (($o26d.code -eq 0) -and ($o26d.out -notmatch '登录安检') -and ($o26d.out -notmatch '未登录')) $o26d.out.Trim()
    $o26e = Invoke-Df @('farm', 'open', 't26', '-NoLoginGate')
    Test-Ok 'T26 -NoLoginGate 跳过闸门' (($o26e.code -eq 0) -and ($o26e.out -notmatch '登录安检')) $o26e.out.Trim()
    $o26f = Invoke-Df @('farm', 'open', 't26p', $portal26, '-LoginTimeout', '5')
    Test-Ok 'T26 判据不靠网址：长正文+无登录字样但有可见密码框也判登录页' (($o26f.code -eq 3) -and ($o26f.out -match '未登录')) ('code=' + $o26f.code)
    $null = Invoke-Df @('farm', 'close', 't26p')
    $null = Invoke-Df @('farm', 'forget', 't26p')
    $null = Invoke-Df @('farm', 'close', 't26')
    $null = Invoke-Df @('farm', 'forget', 't26')

    # ---- T27 埋点导航回归：Page.enable 先行，导航换页后操作仍落盘（不再 0 条）----
    $web27 = Join-Path $tmpHome 'web27'
    New-Item -ItemType Directory -Force -Path $web27 | Out-Null
    Set-Content -Path (Join-Path $web27 'p1.html') -Value '<html><body><button id="b">P1BTN</button></body></html>' -Encoding ASCII
    Set-Content -Path (Join-Path $web27 'p2.html') -Value '<html><body><button id="b">AUTO2</button><script>setTimeout(function(){document.getElementById("b").dispatchEvent(new MouseEvent("click",{bubbles:true}))},900)</script></body></html>' -Encoding ASCII
    $u27a = 'file:///' + ((Join-Path $web27 'p1.html') -replace '\\', '/')
    $u27b = 'file:///' + ((Join-Path $web27 'p2.html') -replace '\\', '/')
    $null = Invoke-Df @('farm', 'open', 't27-hook', $u27a)
    Start-Sleep -Seconds 2
    $g27 = Invoke-Df @('farm', 'goto', 't27-hook', $u27b)
    Test-Ok 'T27 goto 正常返回' ($g27.code -eq 0) $g27.out
    $got27 = $false
    $body27 = ''
    for ($i27 = 0; $i27 -lt 12; $i27++) {
        Start-Sleep -Seconds 2
        $null = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/activity?act=drain&name=t27-hook')
        if (Test-Path -LiteralPath $actF) {
            $body27 = [System.IO.File]::ReadAllText($actF, [System.Text.Encoding]::UTF8)
            # load 事件只可能由「装进了新文档的埋点」发出：它就是导航后埋点仍活着的直接证据
            if (($body27 -match '"act":"load"') -and ($body27 -match 'p2\.html')) { $got27 = $true; break }
        }
    }
    Test-Ok 'T27 导航后新页面的埋点仍活着（load 落盘）' $got27 ('len=' + $body27.Length)
    $null = Invoke-Df @('farm', 'close', 't27-hook')
    $null = Invoke-Df @('farm', 'forget', 't27-hook')

    # ---- T28 含空格/中文路径下面板能起（引号安全；旧版路径带空格子进程秒退）----
    $dir28 = Join-Path $tmpHome '我的 工具 池'
    New-Item -ItemType Directory -Force -Path $dir28 | Out-Null
    Copy-Item -LiteralPath $Script:Df -Destination (Join-Path $dir28 'browser-pool.ps1') -Force
    Copy-Item -LiteralPath (Join-Path $Script:Root 'panel.html') -Destination (Join-Path $dir28 'panel.html') -Force
    $df28 = Join-Path $dir28 'browser-pool.ps1'
    $out28 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $df28 panel -Port 9434 -Bg 2>&1 | Out-String)
    $code28 = $LASTEXITCODE
    Test-Ok 'T28 空格中文路径起面板 exit 0' ($code28 -eq 0) ('exit=' + $code28 + ' ' + $out28.Trim())
    $ok28 = $false
    for ($i28 = 0; $i28 -lt 25; $i28++) { Start-Sleep -Milliseconds 400; if ((Get-Http 'http://127.0.0.1:9434/api/health').ok) { $ok28 = $true; break } }
    Test-Ok 'T28 面板接口活着（9434）' $ok28 ''
    $st28 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $df28 stop 2>&1 | Out-String)
    Test-Ok 'T28 空格路径 stop 也干净（exit 0）' ($LASTEXITCODE -eq 0) $st28.Trim()

    # ---- T29 面板接口防 CSRF：非本机来源的 /api 一律 403，首页不受限 ----
    # T28 的副本面板会覆盖共享 pid 文件，这里把 9433 面板停干净重起一遍，别拿死面板测
    if (-not ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok)) {
        $null = Invoke-Df @('stop')
        Start-Sleep -Milliseconds 600
        $null = Invoke-Df @('panel', '-Port', ([string]$Script:Port), '-Bg')
        for ($i29w = 0; $i29w -lt 25; $i29w++) { Start-Sleep -Milliseconds 400; if ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok) { break } }
    }
    $h29a = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/health') $null
    Test-Ok 'T29 无来源头（脚本/curl 形态）放行 200' ($h29a.code -eq 200) ('code=' + $h29a.code)
    $h29b = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/health') @{ Origin = 'http://evil.example' }
    Test-Ok 'T29 伪造 Origin 的 /api 请求被 403' ($h29b.code -eq 403) ('code=' + $h29b.code)
    $h29c = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/health') @{ Referer = 'http://evil.example/x' }
    Test-Ok 'T29 伪造 Referer 的 /api 请求被 403' ($h29c.code -eq 403) ('code=' + $h29c.code)
    $h29d = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/health') @{ 'Sec-Fetch-Site' = 'cross-site' }
    Test-Ok 'T29 Sec-Fetch-Site=cross-site 被拒 403' ($h29d.code -eq 403) ('code=' + $h29d.code)
    $h29e = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/') @{ Origin = 'http://evil.example' }
    Test-Ok 'T29 面板首页不受来源校验（仍 200）' ($h29e.code -eq 200) ('code=' + $h29e.code)

    # ---- T30 回收豁免：等登录中（loginPending）的实例不被空闲回收 ----
    $o30 = Invoke-Df @('farm', 'open', 't30-wait', 'about:blank')
    Test-Ok 'T30 实例先起起来' ($o30.code -eq 0) $o30.out.Trim()
    $j30 = [System.IO.File]::ReadAllText($fjN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $it30 = @($j30.instances | Where-Object { [string]$_.name -eq 't30-wait' })
    $port30 = 0
    if ($it30.Count -eq 1) { $port30 = [int]$it30[0].port }
    foreach ($x30 in @($j30.instances)) {
        if ([string]$x30.name -eq 't30-wait') {
            # 伪装成「等登录中 + 已空闲 3 小时」：没有豁免的话，默认 30 分钟回收必杀它
            $x30 | Add-Member -NotePropertyName loginPending -NotePropertyValue $true -Force
            $x30 | Add-Member -NotePropertyName lastUsedAt -NotePropertyValue (Get-Date).AddHours(-3).ToString('s') -Force
        }
    }
    ($j30 | ConvertTo-Json -Depth 8) | Set-Content -Path $fjN -Encoding UTF8
    $sw30 = Invoke-Df @('farm', 'recycle', 'sweep')
    Test-Ok 'T30 sweep 跑完退出码 0' ($sw30.code -eq 0) $sw30.out.Trim()
    $alive30 = ($port30 -gt 0) -and ((Get-Http ('http://127.0.0.1:' + $port30 + '/json/version')).ok)
    Test-Ok 'T30 等登录中的实例没被回收（端口还活着）' $alive30 ('port=' + $port30)
    $null = Invoke-Df @('farm', 'close', 't30-wait')
    $null = Invoke-Df @('farm', 'forget', 't30-wait')

    # ---- T31 面板轮转 drain：不带 name 的轮询也要真能落盘（游标不初始化时这条链路整个死掉，独立审查揪出）----
    if (-not ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok)) {
        $null = Invoke-Df @('stop')
        Start-Sleep -Milliseconds 600
        $null = Invoke-Df @('panel', '-Port', ([string]$Script:Port), '-Bg')
        for ($i31w = 0; $i31w -lt 25; $i31w++) { Start-Sleep -Milliseconds 400; if ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok) { break } }
    }
    $web31 = Join-Path $tmpHome 'web31'
    New-Item -ItemType Directory -Force -Path $web31 | Out-Null
    Set-Content -Path (Join-Path $web31 'r.html') -Value '<html><body><button id="b">ROT</button></body></html>' -Encoding ASCII
    $u31 = 'file:///' + ((Join-Path $web31 'r.html') -replace '\\', '/')
    # 先清日志再验：套件跑到这里登记表里有一串已关的老实例，轮转游标要转完一圈才轮到新实例；
    # 断言锚在「清空后出现任意 load 事件」——只要无 name 轮询真在干活，活实例的 load 一定会落盘
    $null = Invoke-Df @('farm', 'log', 'purge')
    $null = Invoke-Df @('farm', 'open', 't31-rot', $u31)
    $got31 = $false
    $body31 = ''
    for ($i31 = 0; $i31 -lt 20; $i31++) {
        Start-Sleep -Seconds 2
        $null = Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/activity?limit=5')
        if (Test-Path -LiteralPath $actF) {
            $body31 = [System.IO.File]::ReadAllText($actF, [System.Text.Encoding]::UTF8)
            if ($body31 -match '"act":"load"') { $got31 = $true; break }
        }
    }
    Test-Ok 'T31 面板不带 name 的轮转 drain 也能落盘' $got31 ('len=' + $body31.Length)
    $null = Invoke-Df @('farm', 'close', 't31-rot')
    $null = Invoke-Df @('farm', 'forget', 't31-rot')

    # ---- T32 守护 pid 核身：watch.pid 指着一个活着的非守护进程时必须判死并重拉 ----
    $bogusPid = $PID   # 测试进程自己是 powershell，但命令行不是「本脚本 farm watch run」
    [System.IO.File]::WriteAllText((Join-Path $tmpHome 'logs\watch.pid'), ([string]$bogusPid), (New-Object System.Text.UTF8Encoding($false)))
    $null = Invoke-Df @('farm', 'list')   # Ensure-Watch 应识破假 pid 并拉新守护
    Start-Sleep -Milliseconds 900
    $newPid32 = 0
    try { $newPid32 = [int](([System.IO.File]::ReadAllText((Join-Path $tmpHome 'logs\watch.pid'))).Trim()) } catch { }
    $isWatch32 = $false
    if ($newPid32 -gt 0 -and $newPid32 -ne $bogusPid) {
        try {
            $cl32 = (Get-CimInstance Win32_Process -Filter ('ProcessId=' + $newPid32)).CommandLine
            if ($cl32 -and $cl32 -match 'watch' -and $cl32 -match 'run') { $isWatch32 = $true }
        } catch { }
    }
    Test-Ok 'T32 假 pid（活着的非守护进程）被识破，新守护已重拉' $isWatch32 ('bogus=' + $bogusPid + ' new=' + $newPid32)

    # ---- T33 面板拒长阻塞 act：open/login/watch 一律 400（单线程面板不能被冻住），list 照常 ----
    if (-not ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok)) {
        $null = Invoke-Df @('stop')
        Start-Sleep -Milliseconds 600
        $null = Invoke-Df @('panel', '-Port', ([string]$Script:Port), '-Bg')
        for ($i33w = 0; $i33w -lt 25; $i33w++) { Start-Sleep -Milliseconds 400; if ((Get-Http ('http://127.0.0.1:' + $Script:Port + '/api/health')).ok) { break } }
    }
    $h33a = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/farm?act=list') $null
    Test-Ok 'T33 act=list 照常 200' ($h33a.code -eq 200) ('code=' + $h33a.code)
    $h33b = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/farm?act=open&name=x') $null
    Test-Ok 'T33 act=open 被拒 400（不冻面板）' ($h33b.code -eq 400) ('code=' + $h33b.code)
    $h33c = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/farm?act=watch') $null
    Test-Ok 'T33 act=watch 被拒 400' ($h33c.code -eq 400) ('code=' + $h33c.code)
    $h33d = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/farm?act=login&name=x') $null
    Test-Ok 'T33 act=login 被拒 400' ($h33d.code -eq 400) ('code=' + $h33d.code)
    $h33e = Get-HttpEx ('http://127.0.0.1:' + $Script:Port + '/api/farm?act=route&name=x') $null
    Test-Ok 'T33 act=route 被拒 400' ($h33e.code -eq 400) ('code=' + $h33e.code)

    # ---- T34 切任务段前先冲日志：旧段的事件不许记到新段头上（agent 模拟抓到的归因 bug）----
    $web34 = Join-Path $tmpHome 'web34'
    New-Item -ItemType Directory -Force -Path $web34 | Out-Null
    Set-Content -Path (Join-Path $web34 'a.html') -Value '<html><body><button id="b">OLDSEG</button><script>setTimeout(function(){document.getElementById("b").dispatchEvent(new MouseEvent("click",{bubbles:true}))},600)</script></body></html>' -Encoding ASCII
    $u34 = 'file:///' + ((Join-Path $web34 'a.html') -replace '\\', '/')
    $null = Invoke-Df @('farm', 'open', 't34-seg', $u34)
    Start-Sleep -Seconds 3
    $null = Invoke-Df @('farm', 'task', 't34-seg', '段B')   # 切段：切前必须把旧段事件落盘
    $body34 = ''
    if (Test-Path -LiteralPath $actF) { $body34 = [System.IO.File]::ReadAllText($actF, [System.Text.Encoding]::UTF8) }
    $click34 = @($body34 -split "`n" | Where-Object { $_ -match '"name":"t34-seg"' -and $_ -match '"act":"click"' })
    $oldSeg34 = @($click34 | Where-Object { $_ -notmatch '段B' })
    Test-Ok 'T34 旧段的点击记在旧段名下（不串段）' ($oldSeg34.Count -ge 1) ('clicks=' + $click34.Count + ' oldSeg=' + $oldSeg34.Count)
    $null = Invoke-Df @('farm', 'close', 't34-seg')
    $null = Invoke-Df @('farm', 'forget', 't34-seg')

    # ---- T35 关实例前先冲日志：末段的操作不随浏览器陪葬 ----
    Set-Content -Path (Join-Path $web34 'b.html') -Value '<html><body><button id="c">LASTACT</button><script>setTimeout(function(){document.getElementById("c").dispatchEvent(new MouseEvent("click",{bubbles:true}))},600)</script></body></html>' -Encoding ASCII
    $u35 = 'file:///' + ((Join-Path $web34 'b.html') -replace '\\', '/')
    $null = Invoke-Df @('farm', 'open', 't35-close', $u35)
    Start-Sleep -Seconds 3
    $null = Invoke-Df @('farm', 'close', 't35-close')       # 关闭：关前必须把页面里的事件落盘
    $body35 = ''
    if (Test-Path -LiteralPath $actF) { $body35 = [System.IO.File]::ReadAllText($actF, [System.Text.Encoding]::UTF8) }
    Test-Ok 'T35 关闭前最后的事件已落盘' (($body35 -match '"name":"t35-close"') -and ($body35 -match '"act":"click"')) ''
    $null = Invoke-Df @('farm', 'forget', 't35-close')

    # ---- T36 farm route 重任务（默认）：任务名=实例名独占，同名复用同端口，任务段=任务名 ----
    $web36 = Join-Path $tmpHome 'web36'
    New-Item -ItemType Directory -Path $web36 -Force | Out-Null
    Set-Content -Path (Join-Path $web36 'a.html') -Value '<html><body><h1>RT36 plain page</h1></body></html>' -Encoding ASCII
    $u36 = 'file:///' + ((Join-Path $web36 'a.html') -replace '\\', '/')
    $rt1 = Invoke-Df @('farm', 'route', 't36-heavy', $u36)
    Test-Ok 'T36 route 重任务 exit 0 且报独占' (($rt1.code -eq 0) -and ($rt1.out -match '独占')) $rt1.out
    $p36a = if ($rt1.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    Test-Ok 'T36 输出解析到端口' ($p36a -ne '') $rt1.out
    $j36 = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $i36 = @($j36.instances | Where-Object { [string]$_.name -eq 't36-heavy' })
    Test-Ok 'T36 farm.json 登记 t36-heavy 且端口一致' (($i36.Count -eq 1) -and ([int]$i36[0].port -eq [int]$p36a)) ''
    Test-Ok 'T36 任务段名=任务名' ((@($i36)[0].task) -and ([string]$i36[0].task.name -eq 't36-heavy')) ([string]$i36[0].task.name)
    $rt2 = Invoke-Df @('farm', 'route', 't36-heavy', $u36)
    $p36b = if ($rt2.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    Test-Ok 'T36 同名再路由=复用同端口' (($rt2.code -eq 0) -and ($rt2.out -match '复用') -and ($p36b -eq $p36a)) ($rt2.out + ' p=' + $p36b + '/' + $p36a)
    $null = Invoke-Df @('farm', 'close', 't36-heavy')

    # ---- T37 farm route 轻任务（-Light）：不同任务名落同一共用实例，各开各的 tab，带账号隔离提醒 ----
    $web37 = Join-Path $tmpHome 'web37'
    New-Item -ItemType Directory -Path $web37 -Force | Out-Null
    Set-Content -Path (Join-Path $web37 'a.html') -Value '<html><body><h1>LIGHTA</h1></body></html>' -Encoding ASCII
    Set-Content -Path (Join-Path $web37 'b.html') -Value '<html><body><h1>LIGHTB</h1></body></html>' -Encoding ASCII
    $u37a = 'file:///' + ((Join-Path $web37 'a.html') -replace '\\', '/')
    $u37b = 'file:///' + ((Join-Path $web37 'b.html') -replace '\\', '/')
    $rl1 = Invoke-Df @('farm', 'route', 't37-job-a', $u37a, '-Light')
    Test-Ok 'T37 轻任务 exit 0 且报共用实例' (($rl1.code -eq 0) -and ($rl1.out -match '共用')) $rl1.out
    Test-Ok 'T37 轻任务提醒不带账号隔离' ($rl1.out -match '不带账号隔离') $rl1.out
    $p37a = if ($rl1.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    $rl2 = Invoke-Df @('farm', 'route', 't37-job-b', $u37b, '-Light')
    $p37b = if ($rl2.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    Test-Ok 'T37 两个轻任务同一共用实例同端口' (($rl2.code -eq 0) -and ($p37a -ne '') -and ($p37b -eq $p37a)) ('p=' + $p37a + '/' + $p37b)
    $tb37 = Invoke-Df @('farm', 'tabs', '共用')
    Test-Ok 'T37 共用实例里两个任务各开各的 tab' (($tb37.out -match 'a\.html') -and ($tb37.out -match 'b\.html')) $tb37.out
    $j37 = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $i37 = @($j37.instances | Where-Object { $_.name -eq '共用' })
    Test-Ok 'T37 farm.json 登记共用实例（端口一致）' (($i37.Count -eq 1) -and ([int]$i37[0].port -eq [int]$p37a)) ''
    Test-Ok 'T37 共用实例任务段=最后路由的任务名' ((@($i37)[0].task) -and ([string]$i37[0].task.name -eq 't37-job-b')) ([string]$i37[0].task.name)
    $rl3 = Invoke-Df @('farm', 'route', 't37-job-c', '轻')
    Test-Ok 'T37 位置参数写「轻」也认（落共用实例）' (($rl3.code -eq 0) -and ($rl3.out -match '共用')) $rl3.out
    $null = Invoke-Df @('farm', 'close', '共用')

    # ---- T38 重任务互斥：两个不同任务名=两台实例两个端口（治「全绑一个实例打架」） ----
    $r38a = Invoke-Df @('farm', 'route', 't38-click')
    $r38b = Invoke-Df @('farm', 'route', 't38-shot')
    $p38a = if ($r38a.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    $p38b = if ($r38b.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    Test-Ok 'T38 两个重任务都路由成功' (($r38a.code -eq 0) -and ($r38b.code -eq 0)) ($r38a.out + $r38b.out)
    Test-Ok 'T38 两个重任务拿到不同端口（各一台浏览器）' (($p38a -ne '') -and ($p38b -ne '') -and ($p38a -ne $p38b)) ('p=' + $p38a + '/' + $p38b)
    $null = Invoke-Df @('farm', 'close', 't38-click')
    $null = Invoke-Df @('farm', 'close', 't38-shot')

    # ---- T39 多号隔离：两个账号名两实例两端口两 profile，互不相干 ----
    $r39a = Invoke-Df @('farm', 'route', 't39-xhs-da')
    $r39b = Invoke-Df @('farm', 'route', 't39-xhs-xiao')
    $p39a = if ($r39a.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    $p39b = if ($r39b.out -match '端口 (\d+)') { $Matches[1] } else { '' }
    Test-Ok 'T39 两个账号名都路由成功' (($r39a.code -eq 0) -and ($r39b.code -eq 0)) ($r39a.out + $r39b.out)
    Test-Ok 'T39 两个账号名不同端口' (($p39a -ne '') -and ($p39b -ne '') -and ($p39a -ne $p39b)) ('p=' + $p39a + '/' + $p39b)
    $j39 = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $d39a = [string](@($j39.instances | Where-Object { $_.name -eq 't39-xhs-da' } | Select-Object -First 1).dir)
    $d39b = [string](@($j39.instances | Where-Object { $_.name -eq 't39-xhs-xiao' } | Select-Object -First 1).dir)
    Test-Ok 'T39 两个账号 profile 目录不同（登录态天然隔离）' (($d39a -ne '') -and ($d39b -ne '') -and ($d39a -ne $d39b)) ($d39a + ' | ' + $d39b)
    $null = Invoke-Df @('farm', 'close', 't39-xhs-da')
    $null = Invoke-Df @('farm', 'close', 't39-xhs-xiao')

    # ---- T40 内存护栏：不够先不加任务退 5 给停实例指引；已登记实例复活不被拦；复位后恢复 ----
    $null = Invoke-Df @('farm', 'route', 't40-keeper')        # 保活：让护栏的实例列表/指引分支必命中
    $null = Invoke-Df @('farm', 'route', 't40-revive')
    $null = Invoke-Df @('farm', 'close', 't40-revive')        # 登记在、进程停 → 留给「复活不拦」用
    $fj40 = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $fj40 | Add-Member -NotePropertyName minFreeMB -NotePropertyValue 999999 -Force
    ($fj40 | ConvertTo-Json -Depth 8) | Set-Content -Path (Join-Path $tmpHome 'farm.json') -Encoding UTF8
    $g40a = Invoke-Df @('farm', 'route', 't40-new')
    Test-Ok 'T40 内存不够 route 新任务退 5' (($g40a.code -eq 5) -and ($g40a.out -match '内存不够')) $g40a.out
    $g40b = Invoke-Df @('farm', 'open', 't40-new2')
    Test-Ok 'T40 内存不够 open 新实例退 5' (($g40b.code -eq 5) -and ($g40b.out -match '内存不够')) $g40b.out
    Test-Ok 'T40 非交互给停实例指引（farm close）' ($g40a.out -match 'farm close') $g40a.out
    $g40c = Invoke-Df @('farm', 'open', 't40-revive')
    Test-Ok 'T40 已登记实例复活不被拦（退 0）' ($g40c.code -eq 0) $g40c.out
    $fj40b = Get-Content (Join-Path $tmpHome 'farm.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $fj40b | Add-Member -NotePropertyName minFreeMB -NotePropertyValue 1200 -Force
    ($fj40b | ConvertTo-Json -Depth 8) | Set-Content -Path (Join-Path $tmpHome 'farm.json') -Encoding UTF8
    $g40d = Invoke-Df @('farm', 'route', 't40-after')
    Test-Ok 'T40 门槛复位后新任务正常起' ($g40d.code -eq 0) $g40d.out
    $null = Invoke-Df @('farm', 'close', 't40-keeper')
    $null = Invoke-Df @('farm', 'close', 't40-revive')
    $null = Invoke-Df @('farm', 'close', 't40-after')
}
finally {
    # 先关收纳守护再停面板（守护持有测试目录里的文件，不关的话删目录会留尾巴）
    try { $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script:Df farm watch off 2>&1 } catch { }
    # 守护限时等退 + 按命令行兜底强杀：pid 文件可能被用例改成假号与真守护脱钩（T32 就这么干），
    # 按 pid 杀会杀错对象、真守护赖到「家没了」慢退（几分钟）。测试环境就一个家，按脚本路径清才确定
    for ($iw = 0; $iw -lt 8; $iw++) {
        $left = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains($Script:Df) -and ($_.CommandLine -match 'watch') -and ($_.CommandLine -match 'run') })
        if ($left.Count -eq 0) { break }
        Start-Sleep -Milliseconds 700
    }
    try {
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains($Script:Df) -and ($_.CommandLine -match 'watch') -and ($_.CommandLine -match 'run') } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    } catch { }
    # 无条件停面板：T12 是 farm open 自动调起的面板（不走 panel -Bg，panelStarted 不会置 true），
    # 条件停会把它漏成孤儿——占着 9410 带着旧代码活着，坑下一轮验证（实测踩过）
    try { $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script:Df stop 2>&1 } catch { }
    Start-Sleep -Milliseconds 800
    # 兜底杀漏网 Chrome：测试中失败路径起的实例（没登记的）不会走 farm close，
    # 留下僵尸会占端口+锁 profile，下一轮测试同 profile 再起会单例转交秒退（实测 72 个僵尸）
    try {
        Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and ($_.CommandLine -match [regex]::Escape($tmpHome)) } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    } catch { }
    $env:BROWSER_POOL_HOME = $null
    $env:AGENTBROWSER_HOME = $null
    if (-not $Keep) {
        try { Remove-Item -LiteralPath $tmpHome -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
    else { Write-Host ('  测试目录保留：' + $tmpHome) -ForegroundColor DarkGray }
}

$total = $Script:Pass + $Script:Fail
Write-Host ''
if ($Script:Fail -eq 0) {
    Write-Host ('  全部通过 ' + $Script:Pass + '/' + $total) -ForegroundColor Green
    exit 0
}
else {
    Write-Host ('  通过 ' + $Script:Pass + '/' + $total + '，失败 ' + $Script:Fail) -ForegroundColor Red
    exit 1
}
