$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'src\core.ps1')
. (Join-Path $root 'src\quota-ledger.ps1')

function Assert($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

$dir = Join-Path $env:TEMP ('afs-shared-pool-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    $now = Get-Date
    $today = Get-AfsQuotaDayKey $now
    Write-AfsJson (Join-Path $dir 'game-quota-config.json') @{
        version = 4
        enabled = $true
        rules = @(
            @{
                id = 'shared:test1111'
                type = 'shared'
                name = '共享格子 A · chrome + code'
                dailyMinutes = 60
                processes = @('chrome', 'code')
                websites = @('example.com')
                shared = $true
            },
            @{id='process:unshared'; type='process'; name='Between shared cells'; dailyMinutes=30},
            @{
                id = 'shared:test2222'
                type = 'shared'
                name = '共享格子 B · spotify'
                dailyMinutes = 30
                processes = @('spotify')
                shared = $true
            }
        )
    }
    Write-AfsJson (Join-Path $dir 'game-quota-state.json') @{
        version = 4
        date = $today
        targets = @{
            'process:chrome' = 120.0
            'process:code' = 150.0
            'website:example.com' = 30.0
            'process:spotify' = 240.0
        }
    }
    Write-AfsJson (Join-Path $dir 'quota-lan-config.json') @{
        enabled = $true
        port = 8738
        poolMinutes = 60
    }
    Write-AfsJson (Join-Path $dir 'quota-lan-state.json') @{
        date = $today
        pools = @{
            'shared:test1111' = @{
                phoneUsedSeconds = 60.0
                phoneGroup = 'phone-a'
                phoneApps = @(@{ name = 'Phone App A'; seconds = 60.0 })
                updatedAt = $now.ToString('o')
            }
            'shared:test2222' = @{
                phoneUsedSeconds = 30.0
                phoneGroup = 'phone-b'
                phoneApps = @(@{ name = 'Phone App B'; seconds = 30.0 })
                updatedAt = $now.ToString('o')
            }
        }
    }

    $byRule = Get-AfsQuotaPcSharedByRule $dir $now
    Assert ($byRule['shared:test1111'].used -eq 300) 'Pool A must only sum its own PC members'
    Assert ($byRule['shared:test2222'].used -eq 240) 'Pool B must only sum its own PC members'
    Assert ($byRule['shared:test1111'].minutes -eq 60 -and @($byRule['shared:test1111'].apps).Count -eq 3) 'Pool A includes its website usage and detail'
    Assert ($byRule['shared:test2222'].minutes -eq 30 -and @($byRule['shared:test2222'].apps).Count -eq 1) 'Pool B keeps its own budget and detail'

    $view = Get-AfsQuotaPoolView $dir $now
    $quotaConfig = Read-AfsJson -Path (Join-Path $dir 'game-quota-config.json')
    $sharedUsage = Get-AfsQuotaSharedUsage $dir $now $quotaConfig.rules
    Assert ($sharedUsage['shared:test1111'].usedSeconds -eq 60 -and $sharedUsage['shared:test2222'].usedSeconds -eq 30) 'Quota endpoint and engine read each phone slice independently'
    Assert (@($view.pools).Count -eq 2) 'View must expose both shared pools'
    Assert ($view.sharedRules.Count -eq 2) 'View must list every shared rule id'
    $poolA = @($view.pools | Where-Object { $_.id -eq 'shared:test1111' })[0]
    $poolB = @($view.pools | Where-Object { $_.id -eq 'shared:test2222' })[0]
    Assert ($view.pools[0].id -eq $poolA.id -and $view.pools[1].id -eq $poolB.id) 'Pool order follows saved shared cells and keeps stable ids'
    Assert ($poolA.name -eq '跨设备格子 1' -and $poolB.name -eq '跨设备格子 2') 'Pool names use consecutive numbers across unshared cells'
    Assert ($poolA.total -eq 360 -and $poolA.remaining -eq 3240) 'Pool A must combine PC + its own phone slice'
    Assert ($poolB.total -eq 270 -and $poolB.remaining -eq 1530) 'Pool B must combine PC + its own phone slice'
    Assert ($poolA.phoneGroup -eq 'phone-a' -and $poolB.phoneGroup -eq 'phone-b') 'Each pool keeps its own phone binding'
    Assert (-not $poolA.exhausted -and -not $poolB.exhausted) 'Independent pools must not exhaust each other'

    # 手机格子上报：id 对上 phoneGroup 后必须带出冻结状态；用尽也要推导成冻结。
    $freezeDir = Join-Path $env:TEMP ('afs-shared-freeze-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $freezeDir | Out-Null
    try {
        Write-AfsJson (Join-Path $freezeDir 'game-quota-config.json') @{
            version = 4
            enabled = $true
            rules = @(
                @{id='shared:unbound1'; type='shared'; name='未绑定格子'; dailyMinutes=60; processes=@('chrome'); shared=$true},
                @{id='shared:bound222'; type='shared'; name='手机绑定格子'; dailyMinutes=60; processes=@('code'); shared=$true}
            )
        }
        Write-AfsJson (Join-Path $freezeDir 'quota-lan-config.json') @{ enabled = $true; port = 8738; poolMinutes = 60 }
        Write-AfsJson (Join-Path $freezeDir 'quota-lan-state.json') @{
            date = $today
            pools = @{
                'shared:bound222' = @{
                    phoneUsedSeconds = 120.0
                    phoneGroup = 'phone-freeze'
                    phoneApps = @(@{ name = 'Phone App F'; seconds = 120.0 })
                    updatedAt = $now.ToString('o')
                }
            }
            cells = @(
                @{ id='phone-freeze'; title='手机格子 F'; minutes=60; usedSeconds=120.0; frozen=$true; frozenReason='按星期冻结'; apps=@(@{name='Phone App F'; seconds=120.0}) },
                @{ id='phone-usedup'; title='手机格子 U'; minutes=60; usedSeconds=3600.0; apps=@() }
            )
        }
        $freezeView = Get-AfsQuotaPoolView $freezeDir $now
        $freezeQuota = Read-AfsJson -Path (Join-Path $freezeDir 'game-quota-config.json')
        $freezeUsage = Get-AfsQuotaSharedUsage $freezeDir $now $freezeQuota.rules
        Assert ($freezeView.pools[0].id -eq 'shared:bound222' -and $freezeView.pools[1].id -eq 'shared:unbound1') 'Bound phone cell is numbered before unbound rules'
        Assert ($freezeView.pools[0].name -eq '跨设备格子 1' -and $freezeView.pools[1].name -eq '跨设备格子 2') 'Pool numbering follows the phone binding, not local rule order'
        $frozenPool = @($freezeView.pools | Where-Object { $_.id -eq 'shared:bound222' })[0]
        $unboundPool = @($freezeView.pools | Where-Object { $_.id -eq 'shared:unbound1' })[0]
        Assert ($frozenPool.phoneCellFrozen -and $frozenPool.frozen -and $frozenPool.exhausted) 'Phone cell freeze must make the pool exhausted'
        Assert ($frozenPool.phoneCellReason -eq '按星期冻结') 'Pool keeps the phone cell freeze reason'
        Assert (-not $unboundPool.phoneCellFrozen -and -not $unboundPool.exhausted) 'Freeze must not leak into another pool'
        Assert ($freezeUsage['shared:bound222'].frozen -eq $true -and $freezeUsage['shared:unbound1'].frozen -eq $false) 'Engine usage reports each pool freeze independently'
        Assert ($freezeView.phoneCells[1].frozen -and $freezeView.phoneCells[1].frozenReason -eq '额度已用尽' -and $freezeView.phoneCells[1].exhausted) 'Exhausted phone cell derives a freeze with a reason'
    }
    finally {
        Get-ChildItem -LiteralPath $freezeDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $freezeDir -Force -ErrorAction SilentlyContinue
    }

    # Writing one pool must not erase the other.
    Write-AfsQuotaLanState -DataDir $dir -Now $now -PhoneUsedSeconds 90 -PhoneGroup 'phone-b2' -PoolId 'shared:test2222'
    $afterWrite = Read-AfsQuotaLanState $dir $now
    Assert ($afterWrite.pools['shared:test1111'].phoneUsedSeconds -eq 60) 'Writing pool B must keep pool A intact'
    Assert ($afterWrite.pools['shared:test2222'].phoneUsedSeconds -eq 90) 'Writing pool B must update only pool B'

    # Legacy single-pool file: only the first shared rule claims it.
    Write-AfsJson (Join-Path $dir 'quota-lan-state.json') @{
        date = $today
        phoneUsedSeconds = 45.0
        phoneGroup = 'legacy-phone'
        phoneApps = @(@{ name = 'Legacy App'; seconds = 45.0 })
        updatedAt = $now.ToString('o')
    }
    $legacy = Get-AfsQuotaPoolView $dir $now
    $legacyA = @($legacy.pools | Where-Object { $_.id -eq 'shared:test1111' })[0]
    $legacyB = @($legacy.pools | Where-Object { $_.id -eq 'shared:test2222' })[0]
    Assert ($legacyA.phoneUsed -eq 45 -and $legacyA.phoneGroup -eq 'legacy-phone') 'Legacy phone slice belongs to the first shared rule'
    Assert ($legacyB.phoneUsed -eq 0 -and -not $legacyB.phoneGroup) 'Legacy phone slice must not leak into the second rule'
    'PASS: multiple shared cells keep independent PC and phone slices'
}
finally {
    Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
}
