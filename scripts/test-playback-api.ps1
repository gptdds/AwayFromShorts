$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\game-quota.ps1" -LibraryOnly

function Assert($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

$root = Split-Path $PSScriptRoot -Parent
$tmp = Join-Path $env:TEMP ('afs-playback-api-' + [guid]::NewGuid().ToString('N'))
$proc = $null
try {
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    Copy-Item (Join-Path $root 'src') $tmp -Recurse -Force
    foreach ($runtimeName in @(
        'game-quota-config.json', 'game-quota-state.json',
        'playback-heartbeat.json', 'playback-history.json',
        'quota-lan-config.json', 'quota-lan-state.json'
    )) {
        Remove-Item -LiteralPath (Join-Path $tmp ('src\' + $runtimeName)) -Force -ErrorAction SilentlyContinue
    }
    $webuiPath = Join-Path $tmp 'src\webui.ps1'
    $text = [IO.File]::ReadAllText($webuiPath, [Text.Encoding]::UTF8)
    $needle = '$isAdmin = $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)'
    Assert ($text.Contains($needle)) 'Test copy elevation marker missing'
    $text = $text.Replace($needle, '$isAdmin = $true')
    [IO.File]::WriteAllText($webuiPath, $text, [Text.UTF8Encoding]::new($true))

    $now = Get-Date
    $cfg = ConvertTo-AfsAppQuotaConfig @{enabled=$true; rules=@(
        @{type='website';name='youtube.com';dailyMinutes=10;days=@(1..7)}
    )}
    Write-AfsJson (Join-Path $tmp 'src\game-quota-config.json') $cfg
    Save-AfsPlaybackHeartbeat -DataDir (Join-Path $tmp 'src') -ClientId 'desktop-browser' -Now $now -Reports @(
        @{host='www.youtube.com';title='Background video';playing=$true;background=$true;source='tab';browser='Chrome';profile='Default'}
    ) -Meta @{
        source='chrome-edge'
        browserRunning=$true
        browserAudible=$true
        browsers=@(@{browser='Chrome';profile='Default';processId=1234;audible=$true;resolved=$true})
        unresolved=@()
    } | Out-Null

    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = ([Net.IPEndPoint]$probe.LocalEndpoint).Port
    $probe.Stop()
    $stdout = Join-Path $tmp 'webui.stdout.log'
    $stderr = Join-Path $tmp 'webui.stderr.log'
    $proc = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $webuiPath + '"'), '-Port', [string]$port
    )
    $base = 'http://127.0.0.1:' + $port
    $ready = $false
    for ($i = 0; $i -lt 50; $i++) {
        try {
            $null = Invoke-RestMethod -Uri ($base + '/api/contract') -TimeoutSec 1
            $ready = $true
            break
        } catch { Start-Sleep -Milliseconds 200 }
    }
    if (-not $ready) {
        $detail = ''
        if (Test-Path $stdout) { $detail += "`nSTDOUT:`n" + (Get-Content $stdout -Raw -ErrorAction SilentlyContinue) }
        if (Test-Path $stderr) { $detail += "`nSTDERR:`n" + (Get-Content $stderr -Raw -ErrorAction SilentlyContinue) }
        throw ('Temporary WebUI did not start' + $detail)
    }

    $quota = Invoke-RestMethod -Uri ($base + '/api/game-quota')
    Assert ($quota.playback.connected) 'WebUI must expose a connected browser heartbeat'
    Assert ($quota.config.playback.enabled) 'Background playback must count toward website quotas by default'
    Assert ($quota.playback.source -eq 'chrome-edge') 'WebUI must expose the browser playback source'
    Assert ($quota.playback.browserRunning -and $quota.playback.browserAudible) 'WebUI must expose browser running/audible state'
    Assert (@($quota.playback.backgroundHosts) -contains 'www.youtube.com') 'WebUI must expose the background host'
    Assert (@($quota.playback.days).Count -eq 7) 'WebUI must expose the 7-day series'
    Assert ($null -eq $quota.playback.monitor) 'WebUI must not expose the removed monitor configuration'

    $oldMonitorStatus = 0
    try {
        $null = Invoke-WebRequest -Uri ($base + '/api/playback/monitor') -Method Post `
            -ContentType 'application/json' -Body '{}' -UseBasicParsing
    } catch {
        $oldMonitorStatus = [int]$_.Exception.Response.StatusCode
    }
    Assert ($oldMonitorStatus -eq 404) 'The removed single-site monitor API must stay gone'

    $oldHeartbeatStatus = 0
    try {
        $null = Invoke-WebRequest -Uri ($base + '/api/playback/embedded') -Method Post `
            -ContentType 'text/plain; charset=utf-8' -Body '{}' -UseBasicParsing
    } catch {
        $oldHeartbeatStatus = [int]$_.Exception.Response.StatusCode
    }
    Assert ($oldHeartbeatStatus -eq 404) 'The removed embedded-monitor heartbeat API must stay gone'

    Save-AfsPlaybackHeartbeat -DataDir (Join-Path $tmp 'src') -ClientId 'desktop-browser' -Now (Get-Date) -Reports @() -Meta @{
        source='chrome-edge'
        browserRunning=$true
        browserAudible=$true
        browsers=@(@{browser='Edge';profile='Default';processId=5678;audible=$true;resolved=$false})
        unresolved=@(@{browser='Edge';profile='Default';processId=5678})
    } | Out-Null
    $unresolved = Invoke-RestMethod -Uri ($base + '/api/game-quota')
    Assert ($unresolved.playback.browserAudible) 'Audible browser state must survive the WebUI view'
    Assert (@($unresolved.playback.unresolved).Count -eq 1) 'Unresolved browser audio must reach the WebUI'
    Assert (@($unresolved.playback.active).Count -eq 0) 'Unresolved audio must not be attributed to a website'

    'PASS: browser playback WebUI view and removed monitor API'
} finally {
    if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    if ($proc) { $proc.Dispose() }
    if (Test-Path -LiteralPath $tmp) {
        $resolved = [IO.Path]::GetFullPath($tmp)
        $tempRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
        if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
