$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'src\core.ps1')
. (Join-Path $root 'src\quota-ledger.ps1')

function Assert($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

foreach ($name in @('core.ps1', 'quota-lan.ps1', 'quota-ledger.ps1', 'game-quota.ps1', 'webui.ps1')) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $root ('src\' + $name)), [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        throw ($name + ': ' + (($errors | ForEach-Object { $_.Message }) -join '; '))
    }
}

$dir = Join-Path $env:TEMP ('afs-phone-pardon-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    $now = Get-Date
    Set-AfsConfigPath (Join-Path $dir 'config.json')
    $cfg = Get-AfsDefaultConfig
    $cfg.enabled = $true
    $cfg.schedule.days = @(1, 2, 3, 4, 5, 6, 7)
    $cfg.schedule.windows = @(@{ start = '00:00'; end = '00:00' })
    $cfg.freeze = @{ enabled = $true }
    $cfg.force = @{ enabled = $false; until = $null; weekdays = @() }
    $cfg.override = @{ mode = 'none'; until = $null }
    $cfg.studyHold = @{ enabled = $false }
    Write-AfsJson -Path (Get-AfsConfigPath) -Object $cfg

    $baseline = Get-AfsActiveState -Config $cfg -Now $now
    Assert ($baseline.active -and $baseline.reason -eq 'schedule') 'baseline schedule block must be active'

    $startAt = ([DateTimeOffset]$now.ToUniversalTime()).ToUnixTimeMilliseconds()
    $untilAt = $startAt + (24L * 60L * 60L * 1000L)
    Save-AfsPhonePardonState -DataDir $dir -Active $true -Kind day -StartAt $startAt -Until $untilAt -Now $now | Out-Null
    $state = Get-AfsPhonePardonState -DataDir $dir -Now $now
    Assert ($state.active -and $state.kind -eq 'day') 'phone pardon state must be active'

    $pardoned = Get-AfsActiveState -Config $cfg -Now $now
    Assert (-not $pardoned.active -and $pardoned.reason -eq 'phone-pardon') 'pardon card must waive the schedule block'

    $cfg.force.enabled = $true
    $forced = Get-AfsActiveState -Config $cfg -Now $now
    Assert ($forced.active -and $forced.reason -eq 'force') 'force mode must outrank the day card'
    $cfg.force.enabled = $false

    $flagPath = Join-Path $dir 'study.flag'
    $flag = @{
        date = $now.ToString('yyyy-MM-dd')
        allDone = $false
        pending = 1
        pendingNames = @('test')
        active = 1
        checkedAt = $now.ToString('o')
        lastHitAt = ''
    } | ConvertTo-Json
    [IO.File]::WriteAllText($flagPath, $flag, (New-Object System.Text.UTF8Encoding($false)))
    (Get-Item -LiteralPath $flagPath).LastWriteTime = $now
    $cfg.studyHold.enabled = $true
    $heldPardoned = Get-AfsActiveState -Config $cfg -Now $now
    Assert (-not $heldPardoned.active -and $heldPardoned.reason -eq 'phone-pardon') 'pardon card must waive study linkage'
    $cfg.studyHold.enabled = $false

    $next = Get-AfsNextActiveTime -Config $cfg -Now $now
    $expectedNext = ([DateTimeOffset]::FromUnixTimeMilliseconds($untilAt)).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
    Assert ($next -eq $expectedNext) 'next block must resume at the day-card expiry'

    Write-AfsJson -Path (Join-Path $dir 'game-quota-config.json') -Object @{
        version = 4
        enabled = $true
        rules = @(
            @{ id = 'shared:pardon-test'; type = 'shared'; name = 'Pardon test'; dailyMinutes = 60; processes = @('chrome'); shared = $true }
        )
    }
    Write-AfsJson -Path (Join-Path $dir 'quota-lan-config.json') -Object @{
        enabled = $true
        port = 8738
        token = 'afs-test-token'
        poolMinutes = 60
    }
    Write-AfsJson -Path (Join-Path $dir 'quota-lan-state.json') -Object @{
        date = (Get-AfsQuotaDayKey $now)
        pools = @{
            'shared:pardon-test' = @{
                phoneUsedSeconds = 3600.0
                phoneGroup = 'phone-pardon'
                phoneApps = @()
                updatedAt = $now.ToString('o')
            }
        }
        cells = @(
            @{ id = 'phone-pardon'; title = 'Pardon test'; minutes = 60; usedSeconds = 3600.0; frozen = $true; frozenReason = '额度已用尽'; apps = @() }
        )
    }
    $rules = (Read-AfsJson -Path (Join-Path $dir 'game-quota-config.json')).rules
    $usage = Get-AfsQuotaSharedUsage -DataDir $dir -Now $now -Rules $rules
    Assert ($usage['shared:pardon-test'].frozen -eq $false) 'day card must suspend a shared-cell quota freeze'
    $view = Get-AfsQuotaPoolView -DataDir $dir -Now $now
    Assert ($view.phonePardon.active -and -not $view.pools[0].frozen) 'quota view must expose the active phone pardon'

    Save-AfsPhonePardonState -DataDir $dir -Active $true -Kind day -StartAt $startAt -Until ($startAt + 2000L) -Now $now | Out-Null
    $expired = Get-AfsActiveState -Config $cfg -Now $now.AddSeconds(3)
    Assert ($expired.active -and $expired.reason -eq 'schedule') 'expired day card must restore the schedule block'

    Save-AfsPhonePardonState -DataDir $dir -Active $false -Kind day -StartAt 0L -Until 0L -Now $now | Out-Null
    $cleared = Get-AfsPhonePardonState -DataDir $dir -Now $now
    Assert (-not $cleared.active) 'phone can explicitly clear the pardon state'

    'PASS: phone pardon links to PC schedule, study and quota enforcement'
}
finally {
    Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
}
