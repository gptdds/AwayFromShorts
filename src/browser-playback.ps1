# Read-only playback detection for already-running Chrome/Edge windows.
# No browser extension, remote-debugging port, or extra page/window is used.

$script:AfsBrowserHistoryCache = @{}
$script:AfsBrowserTitleCache = @{}
$script:AfsBrowserNativeReady = $false
$script:AfsBrowserUiaReady = $false
$script:AfsBrowserRecentPlaybackMinutes = 20

function Initialize-AfsBrowserPlaybackNative {
    if ($script:AfsBrowserNativeReady) { return }

    $code = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
class AfsMMDeviceEnumeratorComObject { }

[ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("A95664D2-9614-4F35-A746-DE8DB63617E6")]
interface IAfsMMDeviceEnumerator {
    int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    int GetDefaultAudioEndpoint(int dataFlow, int role, out IAfsMMDevice endpoint);
}

[ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("D666063F-1587-4E43-81F1-B948E807363F")]
interface IAfsMMDevice {
    int Activate(ref Guid iid, int clsCtx, IntPtr activationParams,
                 [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    int OpenPropertyStore(int stgmAccess, out IntPtr properties);
    int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetState(out int state);
}

[ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F")]
interface IAfsAudioSessionManager2 {
    int NotImpl1();
    int NotImpl2();
    int GetSessionEnumerator(out IAfsAudioSessionEnumerator sessionEnum);
}

[ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8")]
interface IAfsAudioSessionEnumerator {
    int GetCount(out int count);
    int GetSession(int index, out IAfsAudioSessionControl session);
}

[ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD")]
interface IAfsAudioSessionControl {
    int GetState(out int state);
    int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string name);
    int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string name, ref Guid eventContext);
    int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string path);
    int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string path, ref Guid eventContext);
    int GetGroupingParam(out Guid grouping);
    int SetGroupingParam(ref Guid grouping, ref Guid eventContext);
    int RegisterAudioSessionNotification(IntPtr client);
    int UnregisterAudioSessionNotification(IntPtr client);
}

[ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D")]
interface IAfsAudioSessionControl2 {
    int GetState(out int state);
    int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string name);
    int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string name, ref Guid eventContext);
    int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string path);
    int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string path, ref Guid eventContext);
    int GetGroupingParam(out Guid grouping);
    int SetGroupingParam(ref Guid grouping, ref Guid eventContext);
    int RegisterAudioSessionNotification(IntPtr client);
    int UnregisterAudioSessionNotification(IntPtr client);
    int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetProcessId(out uint pid);
    int IsSystemSoundsSession();
    int SetDuckingPreference(bool optOut);
}

public sealed class AfsBrowserWindowInfo {
    public IntPtr Handle;
    public uint ProcessId;
    public string Title;
}

public sealed class AfsBrowserHistoryRow {
    public string Url;
    public string Title;
    public long LastVisitTime;
}

public static class AfsBrowserPlaybackNative {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll")]
    static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int n, out IntPtr stmt, IntPtr tail);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_bind_text(IntPtr stmt, int index, byte[] value, int n, IntPtr destructor);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_bind_int64(IntPtr stmt, int index, long value);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_step(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_column_text(IntPtr stmt, int column);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_bytes(IntPtr stmt, int column);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern long sqlite3_column_int64(IntPtr stmt, int column);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_reset(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_clear_bindings(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_close(IntPtr db);

    static byte[] Utf8Z(string value) {
        return Encoding.UTF8.GetBytes(value + "\0");
    }

    static string ColumnText(IntPtr stmt, int column) {
        IntPtr pointer = sqlite3_column_text(stmt, column);
        if (pointer == IntPtr.Zero) { return ""; }
        int length = sqlite3_column_bytes(stmt, column);
        byte[] buffer = new byte[length];
        if (length > 0) { Marshal.Copy(pointer, buffer, 0, length); }
        return Encoding.UTF8.GetString(buffer);
    }

    public static uint[] GetAudibleProcessIds() {
        HashSet<uint> result = new HashSet<uint>();
        try {
            IAfsMMDeviceEnumerator enumerator =
                (IAfsMMDeviceEnumerator)(new AfsMMDeviceEnumeratorComObject());
            IAfsMMDevice device;
            if (enumerator.GetDefaultAudioEndpoint(0, 1, out device) != 0 || device == null) {
                return new uint[0];
            }
            Guid iid = typeof(IAfsAudioSessionManager2).GUID;
            object managerObject;
            if (device.Activate(ref iid, 1, IntPtr.Zero, out managerObject) != 0 ||
                managerObject == null) {
                return new uint[0];
            }
            IAfsAudioSessionManager2 manager = (IAfsAudioSessionManager2)managerObject;
            IAfsAudioSessionEnumerator sessions;
            if (manager.GetSessionEnumerator(out sessions) != 0 || sessions == null) {
                return new uint[0];
            }
            int count;
            sessions.GetCount(out count);
            for (int index = 0; index < count; index++) {
                IAfsAudioSessionControl control;
                if (sessions.GetSession(index, out control) != 0 || control == null) { continue; }
                int state;
                if (control.GetState(out state) != 0 || state != 1) { continue; }
                IAfsAudioSessionControl2 control2 = control as IAfsAudioSessionControl2;
                if (control2 == null) { continue; }
                uint processId;
                if (control2.GetProcessId(out processId) == 0 && processId > 0) {
                    result.Add(processId);
                }
            }
        } catch {
            return new uint[0];
        }
        uint[] ids = new uint[result.Count];
        result.CopyTo(ids);
        return ids;
    }

    public static AfsBrowserWindowInfo[] GetWindowsForProcesses(int[] processIds) {
        HashSet<uint> wanted = new HashSet<uint>();
        foreach (int processId in processIds) {
            if (processId > 0) { wanted.Add((uint)processId); }
        }
        List<AfsBrowserWindowInfo> windows = new List<AfsBrowserWindowInfo>();
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
            if (!IsWindowVisible(hWnd)) { return true; }
            uint processId;
            GetWindowThreadProcessId(hWnd, out processId);
            if (!wanted.Contains(processId)) { return true; }
            int length = GetWindowTextLength(hWnd);
            if (length <= 0) { return true; }
            StringBuilder title = new StringBuilder(length + 1);
            GetWindowText(hWnd, title, title.Capacity);
            if (title.Length <= 0) { return true; }
            AfsBrowserWindowInfo item = new AfsBrowserWindowInfo();
            item.Handle = hWnd;
            item.ProcessId = processId;
            item.Title = title.ToString();
            windows.Add(item);
            return true;
        }, IntPtr.Zero);
        return windows.ToArray();
    }

    public static AfsBrowserHistoryRow[] RecentHistory(string path, int limit) {
        if (limit < 1) { return new AfsBrowserHistoryRow[0]; }
        IntPtr db = IntPtr.Zero;
        IntPtr stmt = IntPtr.Zero;
        try {
            if (sqlite3_open_v2(Utf8Z(path), out db, 1, IntPtr.Zero) != 0 || db == IntPtr.Zero) {
                return new AfsBrowserHistoryRow[0];
            }
            byte[] sql = Utf8Z("select url,title,last_visit_time from urls order by last_visit_time desc limit ?");
            if (sqlite3_prepare_v2(db, sql, -1, out stmt, IntPtr.Zero) != 0 || stmt == IntPtr.Zero) {
                return new AfsBrowserHistoryRow[0];
            }
            sqlite3_bind_int64(stmt, 1, limit);
            List<AfsBrowserHistoryRow> rows = new List<AfsBrowserHistoryRow>();
            while (sqlite3_step(stmt) == 100) {
                AfsBrowserHistoryRow row = new AfsBrowserHistoryRow();
                row.Url = ColumnText(stmt, 0);
                row.Title = ColumnText(stmt, 1);
                row.LastVisitTime = sqlite3_column_int64(stmt, 2);
                if (row.Url.Length > 0) { rows.Add(row); }
            }
            return rows.ToArray();
        } catch {
            return new AfsBrowserHistoryRow[0];
        } finally {
            if (stmt != IntPtr.Zero) { sqlite3_finalize(stmt); }
            if (db != IntPtr.Zero) { sqlite3_close(db); }
        }
    }

    static string QueryUrl(IntPtr db, string sql, string value) {
        IntPtr stmt = IntPtr.Zero;
        try {
            if (sqlite3_prepare_v2(db, Utf8Z(sql), -1, out stmt, IntPtr.Zero) != 0 ||
                stmt == IntPtr.Zero) {
                return "";
            }
            byte[] bytes = Encoding.UTF8.GetBytes(value);
            sqlite3_bind_text(stmt, 1, bytes, bytes.Length, new IntPtr(-1));
            if (sqlite3_step(stmt) == 100) { return ColumnText(stmt, 0); }
            return "";
        } finally {
            if (stmt != IntPtr.Zero) { sqlite3_finalize(stmt); }
        }
    }

    public static string ResolveHistoryTitle(string path, string title) {
        if (String.IsNullOrWhiteSpace(title)) { return ""; }
        IntPtr db = IntPtr.Zero;
        try {
            if (sqlite3_open_v2(Utf8Z(path), out db, 1, IntPtr.Zero) != 0 || db == IntPtr.Zero) {
                return "";
            }
            string exact = QueryUrl(db,
                "select url from urls where title=? order by last_visit_time desc limit 1", title);
            if (exact.Length > 0) { return exact; }
            string escaped = title.Replace("\\", "\\\\").Replace("%", "\\%").Replace("_", "\\_");
            return QueryUrl(db,
                "select url from urls where title like ? escape '\\' order by last_visit_time desc limit 1",
                escaped + "%");
        } catch {
            return "";
        } finally {
            if (db != IntPtr.Zero) { sqlite3_close(db); }
        }
    }
}
'@

    Add-Type -TypeDefinition $code -Language CSharp
    $script:AfsBrowserNativeReady = $true
}

function Initialize-AfsBrowserUia {
    if ($script:AfsBrowserUiaReady) { return }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $script:AfsBrowserUiaReady = $true
}

function Get-AfsBrowserHostFromUrl {
    param([string]$Url)
    $value = ([string]$Url).Trim()
    if (-not $value) { return '' }
    try {
        $uri = [Uri]$value
        if ($uri.Scheme -notin @('http', 'https') -or -not $uri.Host) { return '' }
        return $uri.IdnHost.TrimEnd('.').ToLowerInvariant()
    } catch {
        return ''
    }
}

function Test-AfsBrowserDomainMatch {
    param([string]$HostName, [string]$Domain)
    $hostValue = ([string]$HostName).Trim().TrimEnd('.').ToLowerInvariant()
    $domainValue = ([string]$Domain).Trim().TrimEnd('.').ToLowerInvariant()
    if (-not $hostValue -or -not $domainValue) { return $false }
    return (
        $hostValue -eq $domainValue -or
        $hostValue.EndsWith('.' + $domainValue, [StringComparison]::OrdinalIgnoreCase) -or
        ($domainValue.StartsWith('www.', [StringComparison]::OrdinalIgnoreCase) -and
            $hostValue -eq $domainValue.Substring(4))
    )
}

function Test-AfsBrowserAnyDomainMatch {
    param([string]$HostName, [string[]]$Domains)
    foreach ($domain in @($Domains | Where-Object { $_ })) {
        if (Test-AfsBrowserDomainMatch $HostName $domain) { return $true }
    }
    return $false
}

function Copy-AfsBrowserFileShared {
    param([string]$Source, [string]$Destination)
    $input = [IO.File]::Open($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $output = [IO.File]::Create($Destination)
        try { $input.CopyTo($output) } finally { $output.Dispose() }
    } finally {
        $input.Dispose()
    }
}

function New-AfsBrowserHistoryCopy {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $dir = Join-Path $env:TEMP ('afs-browser-history-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $copy = Join-Path $dir 'History'
    try {
        Copy-AfsBrowserFileShared $Path $copy
        foreach ($suffix in @('-wal', '-shm')) {
            $extra = $Path + $suffix
            if (Test-Path -LiteralPath $extra) {
                try { Copy-AfsBrowserFileShared $extra ($copy + $suffix) } catch { }
            }
        }
        return @{ directory = $dir; path = $copy }
    } catch {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        return $null
    }
}

function Get-AfsBrowserHistoryRows {
    param([string]$HistoryPath, [int]$Limit = 240)
    if (-not $HistoryPath -or -not (Test-Path -LiteralPath $HistoryPath)) { return @() }
    Initialize-AfsBrowserPlaybackNative
    $now = Get-Date
    $cached = $script:AfsBrowserHistoryCache[$HistoryPath]
    if ($null -ne $cached -and ($now - $cached.at).TotalSeconds -lt 12) {
        return @($cached.rows)
    }
    $snapshot = New-AfsBrowserHistoryCopy $HistoryPath
    $rows = @()
    if ($null -ne $snapshot) {
        try {
            $rows = @([AfsBrowserPlaybackNative]::RecentHistory($snapshot.path, $Limit))
        } finally {
            Remove-Item -LiteralPath $snapshot.directory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    $script:AfsBrowserHistoryCache[$HistoryPath] = @{ at = $now; rows = @($rows) }
    return @($rows)
}

function Resolve-AfsBrowserHistoryHost {
    param([string]$HistoryPath, [string]$Title)
    $titleValue = ([string]$Title).Trim()
    if (-not $HistoryPath -or -not $titleValue) { return '' }
    Initialize-AfsBrowserPlaybackNative
    $key = $HistoryPath + '|' + $titleValue
    $now = Get-Date
    $cached = $script:AfsBrowserTitleCache[$key]
    if ($null -ne $cached -and ($now - $cached.at).TotalSeconds -lt 600) {
        return [string]$cached.host
    }
    $hostName = ''
    foreach ($row in @(Get-AfsBrowserHistoryRows $HistoryPath 240)) {
        if ([string]$row.Title -eq $titleValue) {
            $hostName = Get-AfsBrowserHostFromUrl $row.Url
            if ($hostName) { break }
        }
    }
    if (-not $hostName) {
        $snapshot = New-AfsBrowserHistoryCopy $HistoryPath
        if ($null -ne $snapshot) {
            try {
                $url = [AfsBrowserPlaybackNative]::ResolveHistoryTitle($snapshot.path, $titleValue)
                $hostName = Get-AfsBrowserHostFromUrl $url
            } finally {
                Remove-Item -LiteralPath $snapshot.directory -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    $script:AfsBrowserTitleCache[$key] = @{ at = $now; host = $hostName }
    return $hostName
}

function Get-AfsBrowserCommandValue {
    param([string]$CommandLine, [string]$Name)
    if (-not $CommandLine) { return '' }
    $pattern = '(?i)--' + [regex]::Escape($Name) + '(?:=|\s+)(?:"([^"]+)"|([^\s"]+))'
    $match = [regex]::Match($CommandLine, $pattern)
    if (-not $match.Success) { return '' }
    if ($match.Groups[1].Value) { return $match.Groups[1].Value }
    return $match.Groups[2].Value
}

function Get-AfsBrowserRootProcesses {
    $roots = @()
    $processes = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -in @('chrome.exe', 'msedge.exe')
    })
    foreach ($process in @($processes | Where-Object { $_.CommandLine -notmatch '(?i)(^|\s)--type=' })) {
        $name = [string]$process.Name
        $browser = if ($name -ieq 'msedge.exe') { 'Edge' } else { 'Chrome' }
        $defaultUserData = if ($browser -eq 'Edge') {
            Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data'
        } else {
            Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data'
        }
        $userData = Get-AfsBrowserCommandValue ([string]$process.CommandLine) 'user-data-dir'
        if (-not $userData) { $userData = $defaultUserData }
        $profile = Get-AfsBrowserCommandValue ([string]$process.CommandLine) 'profile-directory'
        if (-not $profile) { $profile = 'Default' }
        $historyPath = Join-Path (Join-Path $userData $profile) 'History'
        $roots += @{
            id = [int]$process.ProcessId
            key = $browser.ToLowerInvariant() + ':' + [string]$process.ProcessId
            process = $name
            browser = $browser
            profile = $profile
            userData = $userData
            historyPath = $historyPath
        }
    }
    return @($roots)
}

function Get-AfsBrowserAddressHost {
    param([IntPtr]$Window)
    Initialize-AfsBrowserUia
    try {
        $root = [Windows.Automation.AutomationElement]::FromHandle($Window)
        $edits = [Windows.Automation.PropertyCondition]::new(
            [Windows.Automation.AutomationElement]::ControlTypeProperty,
            [Windows.Automation.ControlType]::Edit)
        foreach ($element in $root.FindAll([Windows.Automation.TreeScope]::Descendants, $edits)) {
            if ($element.Current.AutomationId -ne 'addressEdit' -and
                $element.Current.Name -notin @(
                    'Address and search bar', '地址和搜索栏', '地址和搜尋列', '地址栏和搜索栏'
                )) { continue }
            $parent = [Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($element)
            while ($parent -and
                $parent.Current.ControlType -ne [Windows.Automation.ControlType]::Document -and
                -not $parent.Equals($root)) {
                $parent = [Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($parent)
            }
            if (-not $parent -or -not $parent.Equals($root)) { continue }
            if ($element.Current.HasKeyboardFocus -or $element.Current.IsOffscreen) { return '' }
            $pattern = $null
            if ($element.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
                return (Get-AfsBrowserHostFromUrl $pattern.Current.Value)
            }
        }
    } catch { }
    return ''
}

function ConvertTo-AfsBrowserTabTitle {
    param([string]$Name)
    $title = ([string]$Name).Trim()
    $title = $title -replace '(?i)\s+-\s+(?:正在播放音频|Playing audio|Audio is playing|Audio playing)\b.*$', ''
    $title = $title -replace '(?i)\s+-\s+(?:Google Chrome|Microsoft Edge)$', ''
    return $title.Trim()
}

function Get-AfsBrowserAudioTabs {
    param([IntPtr]$Window)
    Initialize-AfsBrowserUia
    $tabs = @()
    try {
        $root = [Windows.Automation.AutomationElement]::FromHandle($Window)
        $condition = [Windows.Automation.PropertyCondition]::new(
            [Windows.Automation.AutomationElement]::ControlTypeProperty,
            [Windows.Automation.ControlType]::TabItem)
        $items = $root.FindAll([Windows.Automation.TreeScope]::Descendants, $condition)
        $alertCondition = [Windows.Automation.PropertyCondition]::new(
            [Windows.Automation.AutomationElement]::ClassNameProperty, 'AlertIndicatorButton')
        for ($index = 0; $index -lt $items.Count; $index++) {
            $item = $items[$index]
            if ($item.Current.ClassName -ne 'TabView') { continue }
            $marker = $item.Current.Name -match '(?i)正在播放音频|Playing audio|Audio is playing|Audio playing'
            $alert = $item.FindFirst([Windows.Automation.TreeScope]::Children, $alertCondition)
            $alertName = if ($alert) { [string]$alert.Current.Name } else { '' }
            $audible = $marker -or ($alert -and $alertName -notmatch '(?i)取消静音|unmute')
            if (-not $audible) { continue }
            $selected = $false
            $pattern = $null
            if ($item.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
                $selected = [bool]$pattern.Current.IsSelected
            }
            $title = ConvertTo-AfsBrowserTabTitle $item.Current.Name
            if ($title) {
                $tabs += @{ title = $title; selected = $selected }
            }
        }
    } catch { }
    return @($tabs)
}

function Get-AfsBrowserRecentHost {
    param([string]$HistoryPath, [string[]]$Domains, [datetime]$Now)
    if (-not $HistoryPath -or @($Domains).Count -eq 0) { return $null }
    foreach ($row in @(Get-AfsBrowserHistoryRows $HistoryPath 240)) {
        $hostName = Get-AfsBrowserHostFromUrl $row.Url
        if (-not $hostName -or -not (Test-AfsBrowserAnyDomainMatch $hostName $Domains)) { continue }
        $visitedAt = [datetime]::MinValue
        try {
            if ([int64]$row.LastVisitTime -gt 0) {
                $visitedAt = [datetime]::FromFileTimeUtc([int64]$row.LastVisitTime * 10).ToLocalTime()
            }
        } catch { }
        if ($visitedAt -ne [datetime]::MinValue -and
            ($Now - $visitedAt).TotalMinutes -gt $script:AfsBrowserRecentPlaybackMinutes) { continue }
        return @{ host = $hostName; title = [string]$row.Title; url = [string]$row.Url }
    }
    return $null
}

function Get-AfsBrowserPlaybackSnapshot {
    param(
        [string[]]$Domains = @(),
        [hashtable]$Previous = @{},
        [datetime]$Now = (Get-Date)
    )
    Initialize-AfsBrowserPlaybackNative
    $roots = @(Get-AfsBrowserRootProcesses)
    $rootById = @{}
    foreach ($root in $roots) { $rootById[[int]$root.id] = $root }

    $processRows = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Select-Object ProcessId, ParentProcessId)
    $parentById = @{}
    foreach ($process in $processRows) { $parentById[[int]$process.ProcessId] = [int]$process.ParentProcessId }

    $audibleById = @{}
    foreach ($pidValue in @([AfsBrowserPlaybackNative]::GetAudibleProcessIds())) {
        $current = [int]$pidValue
        $guard = 0
        while ($current -gt 0 -and $guard -lt 16) {
            if ($rootById.ContainsKey($current)) {
                $audibleById[$current] = $true
                break
            }
            if (-not $parentById.ContainsKey($current)) { break }
            $current = [int]$parentById[$current]
            $guard++
        }
    }

    $reports = @()
    $browsers = @()
    $unresolved = @()
    $previousNext = @{}
    $foreground = [AfsBrowserPlaybackNative]::GetForegroundWindow()

    foreach ($root in $roots) {
        $rootId = [int]$root.id
        $audible = $audibleById.ContainsKey($rootId)
        $browserState = @{
            browser = [string]$root.browser
            profile = [string]$root.profile
            processId = $rootId
            audible = $audible
        }
        if (-not $audible) {
            $browsers += $browserState
            continue
        }

        $rootReports = @()
        $windows = @([AfsBrowserPlaybackNative]::GetWindowsForProcesses(@($rootId)))
        foreach ($window in $windows) {
            $isForeground = ([IntPtr]$window.Handle -eq $foreground)
            $selectedHost = Get-AfsBrowserAddressHost ([IntPtr]$window.Handle)
            $tabs = @(Get-AfsBrowserAudioTabs ([IntPtr]$window.Handle))
            if ($tabs.Count -gt 0) {
                foreach ($tab in $tabs) {
                    $hostName = Resolve-AfsBrowserHistoryHost ([string]$root.historyPath) ([string]$tab.title)
                    if (-not $hostName -and $tab.selected) { $hostName = $selectedHost }
                    if (-not $hostName) { continue }
                    $rootReports += @{
                        host = $hostName
                        title = [string]$tab.title
                        background = (-not [bool]$tab.selected) -or (-not $isForeground)
                        source = 'tab'
                    }
                }
            } elseif ([string]$window.Title -match '(?i)正在播放音频|Playing audio|Audio is playing|Audio playing') {
                $title = ConvertTo-AfsBrowserTabTitle ([string]$window.Title)
                $hostName = Resolve-AfsBrowserHistoryHost ([string]$root.historyPath) $title
                if (-not $hostName) { $hostName = $selectedHost }
                if ($hostName) {
                    $rootReports += @{
                        host = $hostName
                        title = $title
                        background = (-not $isForeground)
                        source = 'window'
                    }
                }
            }
        }

        if ($rootReports.Count -eq 0) {
            $previousHost = ''
            $previousAt = [datetime]::MinValue
            $previousValue = $Previous[[string]$root.key]
            if ($previousValue -is [hashtable]) {
                $previousHost = [string]$previousValue.host
                try { $previousAt = [datetime]::Parse([string]$previousValue.at) } catch { }
            }
            if ($previousHost -and
                ($previousAt -eq [datetime]::MinValue -or
                    ($Now - $previousAt).TotalMinutes -gt $script:AfsBrowserRecentPlaybackMinutes)) {
                $previousHost = ''
            }
            if ($previousHost -and -not (Test-AfsBrowserAnyDomainMatch $previousHost $Domains)) {
                $previousHost = ''
            }
            if (-not $previousHost) {
                $recent = Get-AfsBrowserRecentHost ([string]$root.historyPath) $Domains $Now
                if ($null -ne $recent) { $previousHost = [string]$recent.host }
            }
            if ($previousHost) {
                $selectedHost = ''
                $isForeground = $false
                foreach ($window in $windows) {
                    if ([IntPtr]$window.Handle -eq $foreground) {
                        $isForeground = $true
                        $selectedHost = Get-AfsBrowserAddressHost ([IntPtr]$window.Handle)
                        break
                    }
                }
                $rootReports += @{
                    host = $previousHost
                    title = ''
                    background = -not ($isForeground -and (Test-AfsBrowserDomainMatch $selectedHost $previousHost))
                    source = 'history'
                }
            }
        }

        if ($rootReports.Count -gt 0) {
            $resolvedHosts = @()
            foreach ($report in $rootReports) {
                $resolvedHosts += [string]$report.host
                $reports += @{
                    tabId = 0
                    host = [string]$report.host
                    title = [string]$report.title
                    playing = $true
                    background = [bool]$report.background
                    source = [string]$report.source
                    browser = [string]$root.browser
                    profile = [string]$root.profile
                }
            }
            $previousNext[[string]$root.key] = @{
                host = [string]$resolvedHosts[0]
                at = $Now.ToString('o')
            }
        } else {
            $unresolved += @{
                browser = [string]$root.browser
                profile = [string]$root.profile
                processId = $rootId
            }
        }
        $browserState.resolved = ($rootReports.Count -gt 0)
        $browsers += $browserState
    }

    return @{
        sampledAt = $Now.ToString('o')
        browserRunning = ($roots.Count -gt 0)
        browserAudible = ($audibleById.Count -gt 0)
        browsers = @($browsers)
        reports = @($reports)
        unresolved = @($unresolved)
        previous = $previousNext
    }
}
