# 手机禁忌卡规则（hub-config.json -> phone.config.taboo）
#
# 四个字段就是手机端的全部禁忌配置：
#   items          禁忌项名称数组
#   penalty_min    每次认领的惩罚分钟数
#   penalty_freeze 是否延长冻结
#   penalty_quota  是否扣减时间限额
#
# 这里只处理配置，不复制手机的认领流水、罚时计划或运行状态。

function Get-AfsPhoneTabooCachePath {
    Join-Path $PSScriptRoot 'phone-taboo.cache.json'
}

function ConvertTo-AfsPhoneTaboo {
    param($InputObject)

    $rawItems = @()
    $minutes = 30
    $freeze = $true
    $quota = $true
    if ($null -ne $InputObject) {
        $p = $InputObject.PSObject.Properties['items']
        if ($p) {
            if ($p.Value -is [string]) {
                $rawItems = @(([string]$p.Value) -split "`r?`n")
            } elseif ($null -ne $p.Value) {
                $rawItems = @($p.Value)
            }
        }
        $p = $InputObject.PSObject.Properties['penalty_min']
        if ($p) {
            $parsed = 0
            if ([int]::TryParse([string]$p.Value, [ref]$parsed)) {
                if ($parsed -le 0) { $minutes = 30 }
                elseif ($parsed -gt 1440) { $minutes = 1440 }
                else { $minutes = $parsed }
            }
        }
        $p = $InputObject.PSObject.Properties['penalty_freeze']
        if ($p) { $freeze = [bool]$p.Value }
        $p = $InputObject.PSObject.Properties['penalty_quota']
        if ($p) { $quota = [bool]$p.Value }
    }

    $items = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($item in @($rawItems)) {
        if ($null -eq $item) { continue }
        $name = ([string]$item).Trim()
        if (-not $name -or $seen.ContainsKey($name)) { continue }
        $seen[$name] = $true
        $items.Add($name)
    }
    return [pscustomobject][ordered]@{
        items          = @($items.ToArray())
        penalty_min    = [int]$minutes
        penalty_freeze = [bool]$freeze
        penalty_quota  = [bool]$quota
    }
}

function Get-AfsPhoneTabooHash {
    param($Config)
    $normal = ConvertTo-AfsPhoneTaboo $Config
    return ($normal | ConvertTo-Json -Compress -Depth 6)
}

function Read-AfsPhoneTabooCache {
    $path = Get-AfsPhoneTabooCachePath
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $o = ConvertFrom-Json ([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8))
        return [pscustomobject]@{
            available = [bool]$o.available
            config    = ConvertTo-AfsPhoneTaboo $o.config
            updated   = [string]$o.updated
            writtenBy = [string]$o.writtenBy
            hubRev    = [int]$o.hubRev
            lastFetch = [string]$o.lastFetch
            pending   = [bool]$o.pending
        }
    } catch {
        return $null
    }
}

function Write-AfsPhoneTabooCache {
    param($Config, [bool]$Available, [string]$Updated, [string]$WrittenBy,
          [int]$HubRev, [bool]$Pending = $false)
    $path = Get-AfsPhoneTabooCachePath
    $data = [ordered]@{
        available = [bool]$Available
        config    = ConvertTo-AfsPhoneTaboo $Config
        updated   = [string]$Updated
        writtenBy = [string]$WrittenBy
        hubRev    = [int]$HubRev
        lastFetch = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        pending   = [bool]$Pending
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json $data -Depth 8), $utf8)
}

function Update-AfsPhoneTabooCacheFromHub {
    param($Hub)
    if ($null -eq $Hub) { return $null }
    $phone = $null
    if ($Hub.PSObject.Properties['phone']) { $phone = $Hub.phone }
    $config = $null
    $available = $false
    if ($null -ne $phone -and $null -ne $phone.config) {
        if ($phone.config.PSObject.Properties['taboo']) {
            $config = $phone.config.taboo
            $available = $null -ne $config
        }
    }
    $rev = 0
    if ($Hub.PSObject.Properties['rev']) { $rev = [int]$Hub.rev }
    $updated = ''
    $writtenBy = 'phone'
    if ($null -ne $phone) {
        if ($phone.PSObject.Properties['updated']) { $updated = [string]$phone.updated }
        if ($phone.PSObject.Properties['writtenBy']) { $writtenBy = [string]$phone.writtenBy }
    }
    $normal = ConvertTo-AfsPhoneTaboo $config
    Write-AfsPhoneTabooCache -Config $normal -Available $available -Updated $updated `
        -WrittenBy $writtenBy -HubRev $rev -Pending $false
    return $normal
}

function Get-AfsPhoneTabooHubContext {
    $cfgPath = Join-Path $PSScriptRoot 'config.json'
    $syncPath = Join-Path $PSScriptRoot 'sync-state.json'
    $tokPath = Join-Path $PSScriptRoot 'github-token.enc'
    if (-not (Test-Path -LiteralPath $cfgPath)) { throw 'config.json 不存在' }
    if (-not (Test-Path -LiteralPath $syncPath)) { throw '尚未登录同步' }
    if (-not (Test-Path -LiteralPath $tokPath)) { throw '尚未登录同步' }
    $sync = ConvertFrom-Json ([System.IO.File]::ReadAllText($syncPath, [System.Text.Encoding]::UTF8))
    if (-not $sync.gistId) { throw 'sync-state.json 里没有 gistId' }

    . (Join-Path $PSScriptRoot 'token.ps1')
    $token = Get-AfsGithubTokenText -Path $tokPath
    if (-not $token) { throw 'GitHub token 解密为空' }
    try {
        [System.Net.ServicePointManager]::SecurityProtocol =
            [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    } catch { }
    $headers = @{
        'Authorization' = ('token ' + $token)
        'User-Agent'    = 'AwayFromShorts-PC'
        'Accept'        = 'application/vnd.github+json'
    }
    return [pscustomobject]@{
        gistId  = [string]$sync.gistId
        headers = $headers
    }
}

function Get-AfsPhoneTabooHub {
    $ctx = Get-AfsPhoneTabooHubContext
    $gist = Invoke-RestMethod -Method Get `
        -Uri ('https://api.github.com/gists/' + $ctx.gistId) `
        -Headers $ctx.headers -TimeoutSec 20
    $raw = $null
    $file = $gist.files.'hub-config.json'
    if ($file) {
        $raw = $file.content
        if (-not $raw -and $file.truncated -and $file.raw_url) {
            $raw = [System.Text.Encoding]::UTF8.GetString(
                (Invoke-WebRequest -UseBasicParsing -Uri $file.raw_url -TimeoutSec 20).Content)
        }
    }
    $hub = if ($raw) {
        ConvertFrom-Json $raw
    } else {
        [pscustomobject]@{ rev = 0; updated = ''; pc = $null; phone = $null }
    }
    return [pscustomobject]@{ hub = $hub; context = $ctx }
}

function Get-AfsPhoneTabooView {
    param([switch]$ForceRefresh)
    $cache = Read-AfsPhoneTabooCache
    $fresh = $false
    if ($null -ne $cache -and $cache.lastFetch) {
        try {
            $fresh = ((Get-Date) - [datetime]::Parse($cache.lastFetch)).TotalSeconds -lt 60
        } catch { }
    }
    $errorText = ''
    if ($ForceRefresh -or -not $fresh) {
        try {
            $result = Get-AfsPhoneTabooHub
            Update-AfsPhoneTabooCacheFromHub -Hub $result.hub | Out-Null
            $cache = Read-AfsPhoneTabooCache
            $fresh = $true
        } catch {
            $errorText = [string]$_.Exception.Message
        }
    }
    if ($null -eq $cache) {
        return [pscustomobject]@{
            ok = $true
            available = $false
            config = ConvertTo-AfsPhoneTaboo $null
            updated = ''
            writtenBy = ''
            stale = $true
            error = $errorText
        }
    }
    return [pscustomobject]@{
        ok = $true
        available = [bool]$cache.available
        config = $cache.config
        updated = $cache.updated
        writtenBy = $cache.writtenBy
        stale = (-not $fresh)
        pending = [bool]$cache.pending
        error = $errorText
    }
}

function Save-AfsPhoneTabooRemote {
    param($Config)
    $next = ConvertTo-AfsPhoneTaboo $Config
    $result = Get-AfsPhoneTabooHub
    $hub = $result.hub
    $phone = if ($hub.PSObject.Properties['phone']) { $hub.phone } else { $null }
    if ($null -eq $phone) { $phone = [pscustomobject]@{} }
    if ($null -eq $phone.PSObject.Properties['config'] -or $null -eq $phone.config) {
        $phone | Add-Member -NotePropertyName config -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $current = $null
    if ($phone.config.PSObject.Properties['taboo']) { $current = $phone.config.taboo }
    if ($null -eq $current) {
        throw '手机还没有上报禁忌规则；请先在手机完成一次云端同步，避免用空白配置覆盖手机现有卡片'
    }
    $rev = 0
    if ($hub.PSObject.Properties['rev']) { $rev = [int]$hub.rev }
    if ($null -ne $current -and (Get-AfsPhoneTabooHash $current) -eq (Get-AfsPhoneTabooHash $next)) {
        $updated = ''
        if ($phone.PSObject.Properties['updated']) { $updated = [string]$phone.updated }
        $writtenBy = 'phone'
        if ($phone.PSObject.Properties['writtenBy']) { $writtenBy = [string]$phone.writtenBy }
        Write-AfsPhoneTabooCache -Config $next -Available $true -Updated $updated `
            -WrittenBy $writtenBy -HubRev $rev -Pending $false
        return [pscustomobject]@{ ok = $true; changed = $false; config = $next; note = '规则没有变化' }
    }

    $phone.config | Add-Member -NotePropertyName taboo -NotePropertyValue $next -Force
    $phone | Add-Member -NotePropertyName updated `
        -NotePropertyValue (Get-Date -Format 'yyyy-MM-dd HH:mm') -Force
    $phone | Add-Member -NotePropertyName writtenBy -NotePropertyValue 'pc' -Force
    # 手机端会把空 hash 视为“云端有新配置”，拉取后再用本机规范 hash 回写。
    $phone | Add-Member -NotePropertyName hash -NotePropertyValue '' -Force
    $hub | Add-Member -NotePropertyName phone -NotePropertyValue $phone -Force
    $hub | Add-Member -NotePropertyName rev -NotePropertyValue ($rev + 1) -Force
    $hub | Add-Member -NotePropertyName updated `
        -NotePropertyValue (Get-Date -Format 'yyyy-MM-dd HH:mm') -Force

    $json = $hub | ConvertTo-Json -Compress -Depth 12
    $body = '{"files":{"hub-config.json":{"content":' + ($json | ConvertTo-Json) + '}}}'
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    Invoke-RestMethod -Method Patch `
        -Uri ('https://api.github.com/gists/' + $result.context.gistId) `
        -Headers $result.context.headers -Body $bodyBytes `
        -ContentType 'application/json; charset=utf-8' -TimeoutSec 20 | Out-Null
    Write-AfsPhoneTabooCache -Config $next -Available $true `
        -Updated (Get-Date -Format 'yyyy-MM-dd HH:mm') -WrittenBy 'pc' `
        -HubRev ($rev + 1) -Pending $true
    return [pscustomobject]@{
        ok = $true
        changed = $true
        config = $next
        note = '已写入云端，手机下一次同步会拉取'
    }
}
