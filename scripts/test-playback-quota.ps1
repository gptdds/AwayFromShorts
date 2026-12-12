$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\game-quota.ps1" -LibraryOnly

function Assert($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

$now = [datetime]'2026-11-25T12:00:00'
$tmp = Join-Path $env:TEMP ('afs-playback-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    $client = 'desktop-browser'
    Save-AfsPlaybackHeartbeat -DataDir $tmp -ClientId $client -Now $now -Reports @(
        @{tabId=0; host='www.youtube.com'; title='Background video'; playing=$true; background=$true; source='tab'; browser='Chrome'; profile='Default'}
        @{tabId=0; host='www.bilibili.com'; title='Foreground video'; playing=$true; background=$false; source='window'; browser='Chrome'; profile='Default'}
        @{tabId=13; host='not a host'; title='Ignored'; playing=$true; background=$true}
    ) -Meta @{
        source='chrome-edge'
        browserRunning=$true
        browserAudible=$true
        browsers=@(@{browser='Chrome';profile='Default';processId=1234;audible=$true;resolved=$true})
        unresolved=@()
    } | Out-Null

    $snapshot = Get-AfsPlaybackSnapshot $tmp $now
    Assert ($snapshot.connected) 'A fresh browser heartbeat must be connected'
    Assert ($snapshot.source -eq 'chrome-edge') 'Browser playback source must be preserved'
    Assert ($snapshot.browserRunning -and $snapshot.browserAudible) 'Browser running/audible metadata must be preserved'
    Assert (@($snapshot.browsers).Count -eq 1 -and $snapshot.browsers[0].browser -eq 'Chrome') 'Browser profile metadata missing'
    Assert (@($snapshot.active).Count -eq 2) 'Invalid hosts must be dropped'
    Assert (@($snapshot.backgroundHosts) -contains 'www.youtube.com') 'Background playback host missing'
    Assert (@($snapshot.backgroundHosts) -notcontains 'www.bilibili.com') 'Foreground playback must not be reported as background'
    $youtubeActive = @($snapshot.active | Where-Object { $_.host -eq 'www.youtube.com' })[0]
    Assert (@($youtubeActive.sources) -contains 'tab' -and @($youtubeActive.browsers) -contains 'Chrome') 'Aggregated playback must retain its detection source'
    $convertedReports = @(ConvertTo-AfsPlaybackReports @(
        @{host='youtube.com';playing=$true;background=$true;source='history';browser='Edge';profile='Profile 1'}
    ))
    Assert ($convertedReports[0].source -eq 'history' -and $convertedReports[0].browser -eq 'Edge') 'Per-tab browser metadata must be preserved'
    Assert (@((Get-AfsPlaybackSnapshot $tmp $now).active).Count -eq 2) 'Repeated snapshots must remain stable'
    Assert (Test-AfsBrowserDomainMatch 'm.youtube.com' 'youtube.com') 'Subdomain playback must match the configured domain'
    Assert (Test-AfsBrowserDomainMatch 'youtube.com' 'www.youtube.com') 'Optional www domain must match the bare host'
    Assert (-not (Test-AfsBrowserDomainMatch 'notyoutube.com' 'youtube.com')) 'Suffix tricks must not match a configured domain'

    $cfg = ConvertTo-AfsAppQuotaConfig @{enabled=$true; rules=@(
        @{type='website';name='youtube.com';dailyMinutes=10;days=@(1..7)}
        @{type='website';name='bilibili.com';dailyMinutes=10;days=@(1..7)}
    )}
    Assert ([bool]$cfg.playback.enabled) 'Background playback must count toward website quotas by default'
    $ids = @(Get-AfsPlaybackTargetIds $snapshot $cfg.rules)
    Assert ($ids.Count -eq 1 -and $ids[0] -eq 'website:youtube.com') 'Only the background website may be charged'
    $hostMap = Get-AfsPlaybackRuleHostMap $snapshot $cfg.rules
    Assert ($hostMap['website:youtube.com'] -eq 'www.youtube.com') 'Playback history must keep the reporting host'

    $state = Update-AfsAppQuotaState $null $cfg $now
    $state = Update-AfsAppQuotaState $state $cfg $now 5 @() 0 0 $null -BackgroundPlaybackIds $ids
    Assert ($state.targets['website:youtube.com'] -eq 5) 'Background media must consume the website allowance'
    Assert ($state.apps['website:youtube.com'].playbackSeconds -eq 5) 'Playback seconds must be attributed to the rule'
    Assert ($state.apps['website:bilibili.com'].usedSeconds -eq 0) 'Unrelated rules must stay untouched'

    $state = Update-AfsAppQuotaState $state $cfg $now 1 @('website:youtube.com') 0 0 $null -BackgroundPlaybackIds $ids
    Assert ($state.targets['website:youtube.com'] -eq 6) 'Foreground and background overlap must count once'
    Assert ($state.apps['website:youtube.com'].playbackSeconds -eq 5) 'Foreground overlap must not inflate background statistics'

    $offCfg = ConvertTo-AfsAppQuotaConfig @{enabled=$true; playback=@{enabled=$false}; rules=@(
        @{type='website';name='youtube.com';dailyMinutes=10;days=@(1..7)}
    )}
    $offState = Update-AfsAppQuotaState $null $offCfg $now
    $offState = Update-AfsAppQuotaState $offState $offCfg $now 5 @() 0 0 $null -BackgroundPlaybackIds $ids
    Assert ($offState.targets['website:youtube.com'] -eq 0) 'Switch off must stop background playback from consuming website quota'
    Assert ($offState.apps['website:youtube.com'].playbackSeconds -eq 0) 'Switch off must not record background playback seconds'
    $offState = Update-AfsAppQuotaState $offState $offCfg $now 2 @('website:youtube.com') 0 0 $null -BackgroundPlaybackIds $ids
    Assert ($offState.targets['website:youtube.com'] -eq 2) 'Foreground website time must still count when background playback is off'

    $sharedCfg = ConvertTo-AfsAppQuotaConfig @{enabled=$true; rules=@(
        @{type='shared';id='shared:play0001';name='Video';dailyMinutes=10;websites=@('youtube.com','bilibili.com')}
    )}
    $sharedState = Update-AfsAppQuotaState $null $sharedCfg $now
    $sharedState = Update-AfsAppQuotaState $sharedState $sharedCfg $now 5 @() 0 0 $null -BackgroundPlaybackIds @('website:youtube.com','website:bilibili.com')
    Assert ($sharedState.apps['shared:play0001'].usedSeconds -eq 5) 'Two background websites in one shared cell must count wall time once'

    $history = @{version=1;days=@{}}
    $history = Add-AfsPlaybackHistory $history $now 12.5 'www.youtube.com'
    Save-AfsPlaybackHistory $tmp $history
    $view = Get-AfsPlaybackView $tmp $now
    Assert ($view.todaySeconds -eq 12.5) 'Today playback total must be persisted'
    Assert (@($view.hosts).Count -eq 1 -and $view.hosts[0].host -eq 'www.youtube.com') 'Host totals must be persisted'
    Assert (@($view.days).Count -eq 7) 'Trend must expose seven quota days'
    Assert ($view.source -eq 'chrome-edge') 'Playback view must expose the browser source'

    Save-AfsPlaybackHeartbeat -DataDir $tmp -ClientId $client -Now $now.AddSeconds(-60) -Reports @(
        @{tabId=21; host='youtube.com'; title='Stale'; playing=$true; background=$true}
    ) | Out-Null
    $stale = Get-AfsPlaybackSnapshot $tmp $now
    Assert (-not $stale.connected) 'A stale browser heartbeat must not stay connected'
    Assert (@($stale.active).Count -eq 0) 'Stale playback must not be charged'

    Save-AfsPlaybackHeartbeat -DataDir $tmp -ClientId $client -Now $now -Reports @() -Meta @{
        source='chrome-edge'
        browserRunning=$true
        browserAudible=$true
        browsers=@(@{browser='Edge';profile='Default';processId=4321;audible=$true;resolved=$false})
        unresolved=@(@{browser='Edge';profile='Default';processId=4321})
    } | Out-Null
    $unresolvedView = Get-AfsPlaybackView $tmp $now
    Assert ($unresolvedView.browserAudible) 'Audible browser without a mapped tab must stay visible'
    Assert (@($unresolvedView.unresolved).Count -eq 1) 'Unresolved browser audio must be exposed to the UI'
    Assert (@($unresolvedView.active).Count -eq 0) 'Unresolved browser audio must not be charged to a website'

    $workerDir = Join-Path $env:TEMP ('afs-playback-worker-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $workerDir -Force | Out-Null
    $worker = $null
    try {
        Write-AfsJson (Join-Path $workerDir 'game-quota-config.json') @{enabled=$false; rules=@()}
        $mutexName = 'Local\AwayFromShorts-GameQuotaTest-' + [guid]::NewGuid().ToString('N')
        $worker = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + (Join-Path $PSScriptRoot '..\src\game-quota.ps1') + '"'),
            '-DataDir', ('"' + $workerDir + '"'), '-MutexName', ('"' + $mutexName + '"')
        )
        $statePath = Join-Path $workerDir 'game-quota-state.json'
        $deadline = (Get-Date).AddSeconds(8)
        while (-not (Test-Path -LiteralPath $statePath) -and -not $worker.HasExited -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 200
        }
        Assert (-not $worker.HasExited) 'The quota worker must stay running after startup'
        Assert (Test-Path -LiteralPath $statePath) 'The quota worker must write its initial state'
        Assert (-not (Test-Path -LiteralPath (Join-Path $workerDir 'game-quota-error.log'))) 'The quota worker must start without an exception'
    } finally {
        if ($worker -and -not $worker.HasExited) {
            $worker.Kill()
            $worker.WaitForExit(3000) | Out-Null
        }
        if ($worker) { $worker.Dispose() }
        Remove-Item -LiteralPath $workerDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    'PASS: browser playback detection metadata, quota de-duplication and history'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
