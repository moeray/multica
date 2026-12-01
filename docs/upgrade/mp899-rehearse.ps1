[CmdletBinding()]
param(
    [ValidateSet(
        'StaticSelfTest',
        'GateOnly',
        'NegativeGate',
        'Preflight',
        'Test',
        'Inventory',
        'Up',
        'UpAgain',
        'Down',
        'Verify'
    )]
    [string]$Mode = 'StaticSelfTest',

    [string]$UpgradeWorktree,
    [string]$TestSource,
    [string]$MonitorSource,
    [string]$EvidenceDir,
    [switch]$NoGoGate
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Web

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:UpgradeCommit = '276a5fad49e047e4afb0a247caa1220350a9c4d9'
$script:CloneOkExit = 10
$script:DsnEmptyExit = 11
$script:PgEnvExit = 12
$script:DsnInvalidExit = 13
$script:GoGateExit = 14
$script:TargetSuffixExit = 15

function Write-Mp899Utf8File {
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$Text)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function Write-Mp899Log {
    param([Parameter(Mandatory)][string]$Name, [AllowEmptyString()][string]$Text)
    if (-not $EvidenceDir) { return }
    Write-Mp899Utf8File -Path (Join-Path $EvidenceDir $Name) -Text $Text
}

function Fail-Mp899 {
    param([Parameter(Mandatory)][int]$Code, [Parameter(Mandatory)][string]$Message)
    [Console]::Error.WriteLine("MP899_ERROR: $Message")
    exit $Code
}

function Get-Mp899RedactedDsn {
    param([AllowEmptyString()][string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return '' }
    return [regex]::Replace($Raw, '://[^/\s]+@', '://***:***@')
}

function Test-Mp899CloneOkValue {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    return ($Value -ceq '1')
}

function Test-Mp899ScratchDsn {
    param([AllowEmptyString()][string]$Raw)

    $result = [pscustomobject]@{
        Ok             = $false
        Reason         = ''
        Host           = ''
        Port           = 0
        Database       = ''
        SslMode        = ''
        ConnectTimeout = ''
        RedactedDsn    = (Get-Mp899RedactedDsn $Raw)
    }

    if ([string]::IsNullOrWhiteSpace($Raw)) {
        $result.Reason = 'empty'
        return $result
    }
    if ($Raw -notmatch '^postgres(ql)?://') {
        $result.Reason = 'scheme'
        return $result
    }

    try {
        $u = [uri]$Raw
    } catch {
        $result.Reason = 'uri-parse'
        return $result
    }

    if ($u.Scheme -notin @('postgres', 'postgresql')) {
        $result.Reason = 'scheme'
        return $result
    }
    if (-not [string]::IsNullOrEmpty($u.Fragment)) {
        $result.Reason = 'fragment'
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($u.Host)) {
        $result.Reason = 'empty-authority'
        return $result
    }
    if ($u.Host.Contains(',')) {
        $result.Reason = 'multi-host'
        return $result
    }

    $userInfo = $u.UserInfo
    if ([string]::IsNullOrWhiteSpace($userInfo)) {
        $result.Reason = 'missing-userinfo'
        return $result
    }
    $userParts = $userInfo.Split(':', 2)
    if ($userParts.Count -ne 2 -or
        [string]::IsNullOrWhiteSpace($userParts[0]) -or
        [string]::IsNullOrWhiteSpace($userParts[1])) {
        $result.Reason = 'missing-user-password'
        return $result
    }

    $hostValue = $u.Host.Trim('[', ']')
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($hostValue, [ref]$ip)) {
        if ($hostValue -ne 'localhost') {
            $result.Reason = "host:$hostValue"
            return $result
        }
    } elseif (-not [System.Net.IPAddress]::IsLoopback($ip)) {
        $result.Reason = "host:$hostValue"
        return $result
    }

    $rawAuthority = ($Raw -replace '^postgres(ql)?://', '')
    $rawSlash = $rawAuthority.IndexOf('/')
    if ($rawSlash -ge 0) { $rawAuthority = $rawAuthority.Substring(0, $rawSlash) }
    $rawQuestion = $rawAuthority.IndexOf('?')
    if ($rawQuestion -ge 0) { $rawAuthority = $rawAuthority.Substring(0, $rawQuestion) }
    $rawAt = $rawAuthority.LastIndexOf('@')
    $rawHostPort = if ($rawAt -ge 0) { $rawAuthority.Substring($rawAt + 1) } else { $rawAuthority }
    if ($rawHostPort -match ':0$') {
        $result.Reason = 'port'
        return $result
    }

    $port = 5432
    $authority = $u.Authority
    $at = $authority.LastIndexOf('@')
    $hostPort = if ($at -ge 0) { $authority.Substring($at + 1) } else { $authority }
    if ($hostPort -match '^\[(.+)\]:(\d+)$') {
        $hostValue = $matches[1]
        $port = [int]$matches[2]
    } elseif ($hostPort -match '^(.+):(\d+)$') {
        $hostValue = $matches[1]
        $port = [int]$matches[2]
    }
    if ($port -lt 1 -or $port -gt 65535) {
        $result.Reason = 'port'
        return $result
    }

    $database = [uri]::UnescapeDataString($u.AbsolutePath).TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($database) -or
        $database.Contains('/') -or
        $database -in @('.', '..')) {
        $result.Reason = "database:$database"
        return $result
    }
    if ($database -notmatch '_mp880(_replay)?$') {
        $result.Reason = "database-suffix:$database"
        return $result
    }

    $queryText = $u.Query
    if ($queryText.StartsWith('?')) { $queryText = $queryText.Substring(1) }
    $query = [System.Web.HttpUtility]::ParseQueryString($queryText)
    $allowed = @('sslmode', 'connect_timeout')
    foreach ($key in $query.AllKeys) {
        if ($null -eq $key) { continue }
        if ($key -notin $allowed) {
            $result.Reason = "query-key:$key"
            return $result
        }
        if ($query.GetValues($key).Count -gt 1) {
            $result.Reason = "duplicate-query-key:$key"
            return $result
        }
    }

    $sslValues = @($query.GetValues('sslmode') | Where-Object { $null -ne $_ })
    if ($sslValues.Count -eq 0) {
        $result.Reason = 'sslmode-required'
        return $result
    }
    $sslmode = $sslValues[0]
    if ($sslmode -notin @('disable', 'require')) {
        $result.Reason = "sslmode:$sslmode"
        return $result
    }

    $timeoutValues = @($query.GetValues('connect_timeout') | Where-Object { $null -ne $_ })
    if ($timeoutValues.Count -gt 0) {
        $timeout = $timeoutValues[0]
        if ($timeout -notmatch '^[1-9][0-9]?$' -or [int]$timeout -gt 60) {
            $result.Reason = "connect_timeout:$timeout"
            return $result
        }
        $result.ConnectTimeout = $timeout
    }

    foreach ($key in @('PGOPTIONS', 'PGSERVICE', 'PGSERVICEFILE')) {
        $value = [Environment]::GetEnvironmentVariable($key)
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            $result.Reason = "env:$key"
            return $result
        }
    }

    $result.Ok = $true
    $result.Host = $hostValue
    $result.Port = $port
    $result.Database = $database
    $result.SslMode = $sslmode
    return $result
}

function Test-Mp899TargetSuffix {
    param(
        [ValidateSet('Up', 'Down')][string]$Which,
        [Parameter(Mandatory)][string]$Database
    )
    if ($Which -eq 'Up') {
        return ($Database -match '_mp880$')
    }
    return ($Database -match '_mp880_replay$')
}

function Get-Mp899Target {
    param([ValidateSet('Up', 'Down')][string]$Which)

    if (-not (Test-Mp899CloneOkValue $env:MP880_CLONE_OK)) {
        Fail-Mp899 $script:CloneOkExit 'MP880_CLONE_OK must be exactly 1'
    }
    foreach ($key in @('PGOPTIONS', 'PGSERVICE', 'PGSERVICEFILE')) {
        if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($key))) {
            Fail-Mp899 $script:PgEnvExit "$key must be empty"
        }
    }

    $envName = if ($Which -eq 'Up') { 'MP880_TEST_DATABASE_URL' } else { 'MP880_DOWN_DATABASE_URL' }
    $raw = [Environment]::GetEnvironmentVariable($envName)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        Fail-Mp899 $script:DsnEmptyExit "$envName is required"
    }
    $target = Test-Mp899ScratchDsn $raw
    if (-not $target.Ok) {
        Fail-Mp899 $script:DsnInvalidExit "$envName is invalid: $($target.Reason)"
    }
    if (-not (Test-Mp899TargetSuffix -Which $Which -Database $target.Database)) {
        $expected = if ($Which -eq 'Up') { '_mp880' } else { '_mp880_replay' }
        Fail-Mp899 $script:TargetSuffixExit "$envName database must end with $expected, got $($target.Database)"
    }
    return [pscustomobject]@{
        Which       = $Which
        EnvName     = $envName
        RawDsn      = $raw
        Host        = $target.Host
        Port        = $target.Port
        Database    = $target.Database
        SslMode     = $target.SslMode
        RedactedDsn = $target.RedactedDsn
    }
}

function Quote-Mp899Arg {
    param([AllowEmptyString()][string]$Arg)
    if ($Arg -match '[\s"]') {
        return '"' + ($Arg -replace '"', '\"') + '"'
    }
    return $Arg
}

function Invoke-Mp899Child {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$ArgList = @(),
        [string]$WorkingDirectory,
        [hashtable]$EnvMap = @{},
        [int]$TimeoutMs = 600000,
        [switch]$RecordSpawn
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.Arguments = (($ArgList | ForEach-Object { Quote-Mp899Arg $_ }) -join ' ')

    foreach ($key in $EnvMap.Keys) {
        if ($null -eq $EnvMap[$key]) {
            [void]$psi.EnvironmentVariables.Remove($key)
        } else {
            $psi.EnvironmentVariables[$key] = [string]$EnvMap[$key]
        }
    }

    if ($RecordSpawn -and $env:MP899_SPAWN_LOG) {
        $line = "spawn $Exe $($psi.Arguments)" + "`n"
        $parent = Split-Path -Parent $env:MP899_SPAWN_LOG
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        [System.IO.File]::AppendAllText($env:MP899_SPAWN_LOG, $line, $script:Utf8NoBom)
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    $finished = $process.WaitForExit($TimeoutMs)
    if (-not $finished) {
        try { $process.Kill() } catch { }
        [void]$process.WaitForExit(5000)
    }
    $stdout = ''
    $stderr = ''
    try { $stdout = $outTask.Result } catch { $stdout = '' }
    try { $stderr = $errTask.Result } catch { $stderr = '' }
    return [pscustomobject]@{
        ExitCode = if ($finished) { $process.ExitCode } else { -1 }
        StdOut   = $stdout
        StdErr   = $stderr
        TimedOut = (-not $finished)
        Command  = "$Exe $($psi.Arguments)"
    }
}

function Install-Mp899TestHarness {
    param([Parameter(Mandatory)][string]$UpgradeWorktree)
    if (-not $TestSource -or -not (Test-Path -LiteralPath $TestSource)) {
        Fail-Mp899 20 "temporary test source is missing: $TestSource"
    }
    $dest = Join-Path $UpgradeWorktree 'server\cmd\migrate\mp899_rehearsal_test.go'
    Copy-Item -LiteralPath $TestSource -Destination $dest -Force
    $srcHash = (Get-FileHash -LiteralPath $TestSource -Algorithm SHA256).Hash
    $dstHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
    if ($srcHash -ne $dstHash) {
        Fail-Mp899 21 "test harness hash mismatch: $srcHash != $dstHash"
    }
    return [pscustomobject]@{ Dest = $dest; SourceHash = $srcHash; DestHash = $dstHash }
}

function Remove-Mp899TestHarness {
    param([Parameter(Mandatory)][string]$UpgradeWorktree)
    $dest = Join-Path $UpgradeWorktree 'server\cmd\migrate\mp899_rehearsal_test.go'
    if (Test-Path -LiteralPath $dest) {
        Remove-Item -LiteralPath $dest -Force
    }
    if (Test-Path -LiteralPath $dest) {
        Fail-Mp899 22 "test harness cleanup failed: $dest"
    }
}

function Install-Mp899Monitor {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$MonitorSource,
        [Parameter(Mandatory)][string]$EvidenceDir
    )
    if (-not (Test-Path -LiteralPath $MonitorSource)) {
        Fail-Mp899 23 "monitor source is missing: $MonitorSource"
    }
    $dest = Join-Path $UpgradeWorktree 'server\cmd\mp899monitor\main.go'
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    Copy-Item -LiteralPath $MonitorSource -Destination $dest -Force
    $srcHash = (Get-FileHash -LiteralPath $MonitorSource -Algorithm SHA256).Hash
    $dstHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
    if ($srcHash -ne $dstHash) {
        Fail-Mp899 24 "monitor source hash mismatch"
    }
    $binDir = Join-Path $EvidenceDir 'bin'
    if (-not (Test-Path -LiteralPath $binDir)) {
        New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    }
    $binary = Join-Path $binDir 'mp899-monitor.exe'
    $build = Invoke-Mp899Child -Exe 'go.exe' -ArgList @('build', '-o', $binary, './cmd/mp899monitor') `
        -WorkingDirectory (Join-Path $UpgradeWorktree 'server') -TimeoutMs 300000
    if ($build.ExitCode -ne 0) {
        Fail-Mp899 25 "monitor build failed: $($build.StdErr)"
    }
    $binaryHash = (Get-FileHash -LiteralPath $binary -Algorithm SHA256).Hash
    Remove-Mp899MonitorSource -UpgradeWorktree $UpgradeWorktree
    return [pscustomobject]@{
        Binary     = $binary
        Source     = $dest
        SourceHash = $srcHash
        BinaryHash = $binaryHash
    }
}

function Remove-Mp899MonitorSource {
    param([Parameter(Mandatory)][string]$UpgradeWorktree)
    $dest = Join-Path $UpgradeWorktree 'server\cmd\mp899monitor\main.go'
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
    $dir = Join-Path $UpgradeWorktree 'server\cmd\mp899monitor'
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Force -Recurse }
}

function Start-Mp899Monitor {
    param(
        [Parameter(Mandatory)][string]$Binary,
        [Parameter(Mandatory)][string]$BeforePath,
        [Parameter(Mandatory)][string]$AfterPath,
        [Parameter(Mandatory)][string]$Dsn
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Binary
    $psi.Arguments = "-before `"$BeforePath`" -after `"$AfterPath`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['MP880_TEST_DATABASE_URL'] = $Dsn
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    [void]$process.Start()
    $readyTask = $process.StandardOutput.ReadLineAsync()
    if (-not $readyTask.Wait(30000)) {
        try { $process.Kill() } catch { }
        Fail-Mp899 26 "monitor did not become ready"
    }
    $ready = $readyTask.Result
    if ($ready -ne 'READY') {
        try { $process.Kill() } catch { }
        $err = ''
        try { $err = $process.StandardError.ReadToEnd() } catch { }
        Fail-Mp899 27 "monitor failed before READY: $ready $err"
    }
    return [pscustomobject]@{
        Process   = $process
        Pid       = $process.Id
        ReadyAt   = (Get-Date).ToUniversalTime().ToString('o')
        BeforePath = $BeforePath
        AfterPath  = $AfterPath
    }
}

function Stop-Mp899Monitor {
    param([Parameter(Mandatory)]$Monitor)
    $process = $Monitor.Process
    $process.StandardInput.WriteLine('after')
    $process.StandardInput.Close()
    $doneTask = $process.StandardOutput.ReadLineAsync()
    if (-not $doneTask.Wait(30000)) {
        try { $process.Kill() } catch { }
        Fail-Mp899 28 "monitor did not finish"
    }
    $done = $doneTask.Result
    [void]$process.WaitForExit(30000)
    if ($process.ExitCode -ne 0 -or $done -ne 'DONE') {
        $err = ''
        try { $err = $process.StandardError.ReadToEnd() } catch { }
        Fail-Mp899 29 "monitor failed after batch: $done $err"
    }
}

function Get-Mp899ProcessPids {
    return @(
        Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -in @('migrate.exe', 'go.exe') -or $_.Name -like '*.test.exe'
            } |
            Select-Object -ExpandProperty ProcessId
    )
}

function Get-Mp899DbStats {
    param([Parameter(Mandatory)][string]$Path)
    $text = [System.IO.File]::ReadAllText($Path, $script:Utf8NoBom)
    return @($text | ConvertFrom-Json)
}

function Compare-Mp899DbStats {
    param(
        [Parameter(Mandatory)][string]$BeforePath,
        [Parameter(Mandatory)][string]$AfterPath
    )
    $before = Get-Mp899DbStats -Path $BeforePath
    $after = Get-Mp899DbStats -Path $AfterPath
    $beforeMap = @{}
    foreach ($row in $before) { $beforeMap[$row.datname] = $row }
    $afterMap = @{}
    foreach ($row in $after) { $afterMap[$row.datname] = $row }
    $names = @($beforeMap.Keys + $afterMap.Keys | Sort-Object -Unique)
    $deltas = @()
    $allZero = $true
    $anyResetChanged = $false
    foreach ($name in $names) {
        $b = $beforeMap[$name]
        $a = $afterMap[$name]
        $bs = if ($null -eq $b) { 0 } else { [int64]$b.sessions }
        $as = if ($null -eq $a) { 0 } else { [int64]$a.sessions }
        $bn = if ($null -eq $b) { 0 } else { [int64]$b.numbackends }
        $an = if ($null -eq $a) { 0 } else { [int64]$a.numbackends }
        $bReset = if ($null -eq $b) { '' } else { [string]$b.stats_reset }
        $aReset = if ($null -eq $a) { '' } else { [string]$a.stats_reset }
        $resetChanged = ($bReset -ne $aReset)
        $delta = [pscustomobject]@{
            datname        = $name
            sessions_delta = ($as - $bs)
            backends_delta = ($an - $bn)
            stats_reset_changed = $resetChanged
            before_stats_reset  = $bReset
            after_stats_reset   = $aReset
        }
        $deltas += $delta
        if ($delta.sessions_delta -ne 0) { $allZero = $false }
        if ($resetChanged) {
            $allZero = $false
            $anyResetChanged = $true
        }
    }
    return [pscustomobject]@{
        AllZero           = $allZero
        StatsResetChanged = $anyResetChanged
        Deltas            = $deltas
        Before            = $before
        After             = $after
    }
}

function Invoke-Mp899GoTestJson {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$TestName,
        [hashtable]$EnvMap = @{},
        [int]$TimeoutMs = 900000
    )
    $result = Invoke-Mp899Child -Exe 'go.exe' `
        -ArgList @('test', './cmd/migrate', '-run', "^$TestName$", '-count=1', '-v', '-json') `
        -WorkingDirectory (Join-Path $UpgradeWorktree 'server') `
        -EnvMap $EnvMap -TimeoutMs $TimeoutMs -RecordSpawn
    $pass = $false
    $skip = 0
    foreach ($line in ($result.StdOut -split "`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $event = $line | ConvertFrom-Json } catch { continue }
        if ($event.Test -eq $TestName -and $event.Action -eq 'pass') { $pass = $true }
        if ($event.Action -eq 'skip') { $skip++ }
    }
    return [pscustomobject]@{
        TestName = $TestName
        ExitCode = $result.ExitCode
        Pass     = $pass
        Skip     = $skip
        StdOut   = $result.StdOut
        StdErr   = $result.StdErr
    }
}

function Assert-Mp899Worktree {
    param([Parameter(Mandatory)][string]$UpgradeWorktree)
    $head = (& git -C $UpgradeWorktree rev-parse HEAD).Trim()
    if ($head -ne $script:UpgradeCommit) {
        Fail-Mp899 30 "upgrade worktree HEAD is $head, want $script:UpgradeCommit"
    }
    return $head
}

function Get-Mp899MigrateLogName {
    param(
        [Parameter(Mandatory)][string]$Stage,
        [ValidateSet('stdout', 'stderr')][string]$Stream
    )
    return "migrate-$Stage-$Stream.log"
}

function Invoke-Mp899Migrate {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$Direction,
        [Parameter(Mandatory)][string]$Dsn,
        [Parameter(Mandatory)][string]$Stage,
        [int]$TimeoutMs = 3600000
    )
    $result = Invoke-Mp899Child -Exe 'go.exe' `
        -ArgList @('run', './cmd/migrate', $Direction) `
        -WorkingDirectory (Join-Path $UpgradeWorktree 'server') `
        -EnvMap @{
            'DATABASE_URL' = $Dsn
            'MP880_CLONE_OK' = '1'
        } -TimeoutMs $TimeoutMs -RecordSpawn
    Write-Mp899Log -Name (Get-Mp899MigrateLogName -Stage $Stage -Stream 'stdout') -Text $result.StdOut
    Write-Mp899Log -Name (Get-Mp899MigrateLogName -Stage $Stage -Stream 'stderr') -Text $result.StdErr
    return $result
}

function Get-Mp899UpLineCount {
    param([AllowEmptyString()][string]$StdOut)
    return @(($StdOut -split "`n") | Where-Object { $_ -match '^\s+up\s+' }).Count
}

function Get-Mp899SkipLineCount {
    param([AllowEmptyString()][string]$StdOut)
    return @(($StdOut -split "`n") | Where-Object { $_ -match '^\s+skip\s+' }).Count
}

function New-Mp899EvidenceDir {
    param([string]$Path)
    if (-not $Path) {
        $Path = Join-Path ([System.IO.Path]::GetTempPath()) ('mp899-evidence-' + [guid]::NewGuid().ToString('N'))
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Force -Path $Path | Out-Null
    }
    return $Path
}

function Get-Mp899DevIdentity {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    $branch = (& git -C $repoRoot branch --show-current 2>$null).Trim()
    $head = (& git -C $repoRoot rev-parse HEAD 2>$null).Trim()
    return [pscustomobject]@{
        branch = $branch
        head   = $head
    }
}

function Assert-Mp899NoPgEnv {
    foreach ($key in @('PGOPTIONS', 'PGSERVICE', 'PGSERVICEFILE')) {
        if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($key))) {
            Fail-Mp899 $script:PgEnvExit "$key must be empty"
        }
    }
}

function Invoke-Mp899StaticSelfTest {
    $accept = @(
        'postgres://user:pass@127.0.0.1:5432/foo_mp880?sslmode=disable',
        'postgresql://user:pass@localhost:5432/foo_mp880_replay?sslmode=require',
        'postgres://user:pass@[::1]:5432/foo_mp880?sslmode=disable',
        'postgres://user:pass@localhost:5433/foo_mp880?sslmode=disable&connect_timeout=5'
    )
    $reject = @(
        '',
        'not-a-dsn',
        'mysql://user:pass@127.0.0.1:5432/foo_mp880?sslmode=disable',
        'postgres:///foo_mp880?host=127.0.0.1',
        'postgres://user:pass@127.0.0.1,localhost:5432/foo_mp880?sslmode=disable',
        'postgres://user@127.0.0.1:5432/foo_mp880?sslmode=disable',
        'postgres://user:pass@10.0.0.1:5432/foo_mp880?sslmode=disable',
        'postgres://user:pass@127.0.0.1:5432/foo?sslmode=disable',
        'postgres://user:pass@127.0.0.1:5432/foo_mp880?sslmode=prefer',
        'postgres://user:pass@127.0.0.1:5432/foo_mp880?sslmode=verify-ca',
        'postgres://user:pass@127.0.0.1:5432/foo_mp880?sslmode=verify-full',
        'postgres://user:pass@127.0.0.1:5432/foo_mp880?sslmode=disable&host=prod',
        'postgres://user:pass@127.0.0.1:5432/foo_mp880?sslmode=disable#frag',
        'postgres://user:pass@127.0.0.1:0/foo_mp880?sslmode=disable'
    )
    $failures = 0
    foreach ($dsn in $accept) {
        $r = Test-Mp899ScratchDsn $dsn
        if (-not $r.Ok) {
            $failures++
            Write-Host ("FAIL accept reason={0}" -f $r.Reason)
        }
    }
    foreach ($dsn in $reject) {
        $r = Test-Mp899ScratchDsn $dsn
        if ($r.Ok) {
            $failures++
            Write-Host ("FAIL reject accepted: {0}" -f (Get-Mp899RedactedDsn $dsn))
        }
    }
    $cloneOkCases = @(
        @{ Value = $null; Want = $false },
        @{ Value = ''; Want = $false },
        @{ Value = '0'; Want = $false },
        @{ Value = 'true'; Want = $false },
        @{ Value = 'TRUE'; Want = $false },
        @{ Value = ' 1 '; Want = $false },
        @{ Value = '1'; Want = $true }
    )
    foreach ($case in $cloneOkCases) {
        $got = Test-Mp899CloneOkValue $case.Value
        if ($got -ne $case.Want) {
            $failures++
            Write-Host ("FAIL clone_ok value={0} got={1}" -f $case.Value, $got)
        }
    }
    $suffixCases = @(
        @{ Which = 'Up'; Database = 'foo_mp880'; Want = $true },
        @{ Which = 'Up'; Database = 'foo_mp880_replay'; Want = $false },
        @{ Which = 'Down'; Database = 'foo_mp880_replay'; Want = $true },
        @{ Which = 'Down'; Database = 'foo_mp880'; Want = $false }
    )
    foreach ($case in $suffixCases) {
        $got = Test-Mp899TargetSuffix -Which $case.Which -Database $case.Database
        if ($got -ne $case.Want) {
            $failures++
            Write-Host ("FAIL suffix which={0} db={1} got={2}" -f $case.Which, $case.Database, $got)
        }
    }
    $syntheticBefore = @(
        [pscustomobject]@{ datname = 'clone'; sessions = 10; numbackends = 2; stats_reset = '2026-01-01T00:00:00Z' },
        [pscustomobject]@{ datname = 'multica'; sessions = 5; numbackends = 1; stats_reset = '2026-01-01T00:00:00Z' }
    )
    $syntheticAfter = @(
        [pscustomobject]@{ datname = 'clone'; sessions = 10; numbackends = 2; stats_reset = '2026-01-01T00:00:00Z' },
        [pscustomobject]@{ datname = 'multica'; sessions = 5; numbackends = 1; stats_reset = '2026-01-01T00:01:00Z' }
    )
    $beforePath = Join-Path ([System.IO.Path]::GetTempPath()) ('mp899-selftest-stats-before-' + [guid]::NewGuid().ToString('N') + '.json')
    $afterPath = Join-Path ([System.IO.Path]::GetTempPath()) ('mp899-selftest-stats-after-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        Write-Mp899Utf8File -Path $beforePath -Text ($syntheticBefore | ConvertTo-Json -Depth 4)
        Write-Mp899Utf8File -Path $afterPath -Text ($syntheticAfter | ConvertTo-Json -Depth 4)
        $stats = Compare-Mp899DbStats -BeforePath $beforePath -AfterPath $afterPath
        if ($stats.AllZero -or -not $stats.StatsResetChanged) {
            $failures++
            Write-Host 'FAIL stats_reset synthetic case did not fail'
        }
    } finally {
        if (Test-Path -LiteralPath $beforePath) { Remove-Item -LiteralPath $beforePath -Force }
        if (Test-Path -LiteralPath $afterPath) { Remove-Item -LiteralPath $afterPath -Force }
    }
    Write-Host ("SUMMARY accept={0} reject={1} clone_ok={2} suffix={3} stats_reset={4} failures={5}" -f $accept.Count, $reject.Count, $cloneOkCases.Count, $suffixCases.Count, 1, $failures)
    if ($failures -ne 0) { exit 1 }
    exit 0
}

function Invoke-Mp899NegativeGate {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$EvidenceDir,
        [Parameter(Mandatory)][string]$TestSource,
        [Parameter(Mandatory)][string]$MonitorSource
    )

    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $target = Get-Mp899Target -Which Up
    $monitor = Install-Mp899Monitor -UpgradeWorktree $UpgradeWorktree -MonitorSource $MonitorSource -EvidenceDir $EvidenceDir
    $beforePath = Join-Path $EvidenceDir 'pg-stat-before.json'
    $afterPath = Join-Path $EvidenceDir 'pg-stat-after.json'
    $monitorState = Start-Mp899Monitor -Binary $monitor.Binary -BeforePath $beforePath -AfterPath $afterPath -Dsn $target.RawDsn
    Write-Mp899Log -Name 'monitor.json' -Text (@{
        pid = $monitorState.Pid
        ready_at = $monitorState.ReadyAt
        application_name = 'mp899_gate_monitor'
        binary_sha256 = $monitor.BinaryHash
        source_sha256 = $monitor.SourceHash
        clone_host = $target.Host
        clone_port = $target.Port
        clone_database = $target.Database
    } | ConvertTo-Json -Depth 4)

    $beforePids = Get-Mp899ProcessPids
    $cases = @(
        @{ Name = 'clone_ok_unset'; CloneOk = $null; Dsn = $target.RawDsn; Pg = @{} },
        @{ Name = 'clone_ok_empty'; CloneOk = ''; Dsn = $target.RawDsn; Pg = @{} },
        @{ Name = 'clone_ok_zero'; CloneOk = '0'; Dsn = $target.RawDsn; Pg = @{} },
        @{ Name = 'clone_ok_true'; CloneOk = 'true'; Dsn = $target.RawDsn; Pg = @{} },
        @{ Name = 'clone_ok_TRUE'; CloneOk = 'TRUE'; Dsn = $target.RawDsn; Pg = @{} },
        @{ Name = 'clone_ok_spaced'; CloneOk = ' 1 '; Dsn = $target.RawDsn; Pg = @{} },
        @{ Name = 'dsn_empty'; CloneOk = '1'; Dsn = ''; Pg = @{} },
        @{ Name = 'dsn_scheme'; CloneOk = '1'; Dsn = 'mysql://u:p@127.0.0.1:5432/x_mp880?sslmode=disable'; Pg = @{} },
        @{ Name = 'dsn_multi_host'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1,localhost:5432/x_mp880?sslmode=disable'; Pg = @{} },
        @{ Name = 'dsn_non_loopback'; CloneOk = '1'; Dsn = 'postgres://u:p@10.0.0.1:5432/x_mp880?sslmode=disable'; Pg = @{} },
        @{ Name = 'dsn_no_password'; CloneOk = '1'; Dsn = 'postgres://u@127.0.0.1:5432/x_mp880?sslmode=disable'; Pg = @{} },
        @{ Name = 'dsn_bad_suffix'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1:5432/x?sslmode=disable'; Pg = @{} },
        @{ Name = 'dsn_bad_sslmode'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1:5432/x_mp880?sslmode=prefer'; Pg = @{} },
        @{ Name = 'dsn_extra_query'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1:5432/x_mp880?sslmode=disable&host=prod'; Pg = @{} },
        @{ Name = 'pgoptions'; CloneOk = '1'; Dsn = $target.RawDsn; Pg = @{ PGOPTIONS = '-csearch_path=prod' } }
    )

    $failures = 0
    foreach ($case in $cases) {
        $spawnLog = Join-Path $EvidenceDir ('spawn-' + $case.Name + '.log')
        if (Test-Path -LiteralPath $spawnLog) { Remove-Item -LiteralPath $spawnLog -Force }
        $envMap = @{
            'MP880_CLONE_OK' = $case.CloneOk
            'MP880_TEST_DATABASE_URL' = $case.Dsn
            'MP899_SPAWN_LOG' = $spawnLog
            'DATABASE_URL' = 'postgres://sentinel:sentinel@127.0.0.1:1/sentinel_mp880?sslmode=disable&connect_timeout=1'
            'PGOPTIONS' = $null
            'PGSERVICE' = $null
            'PGSERVICEFILE' = $null
        }
        foreach ($key in $case.Pg.Keys) { $envMap[$key] = $case.Pg[$key] }
        $result = Invoke-Mp899Child -Exe 'powershell.exe' `
            -ArgList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Mode', 'GateOnly', '-NoGoGate', '-UpgradeWorktree', $UpgradeWorktree) `
            -WorkingDirectory $UpgradeWorktree -EnvMap $envMap -TimeoutMs 60000
        $caseJson = [ordered]@{
            name = $case.Name
            exit_code = $result.ExitCode
            stderr_summary = ($result.StdErr -split "`n" | Select-Object -First 3) -join ' | '
            stdout_summary = ($result.StdOut -split "`n" | Select-Object -First 3) -join ' | '
        }
        Write-Mp899Log -Name ("negative-case-$($case.Name).json") -Text ($caseJson | ConvertTo-Json -Depth 4)
        if ($result.ExitCode -eq 0) {
            $failures++
            Write-Host ("FAIL negative case unexpectedly succeeded: {0}" -f $case.Name)
        }
        if ((Test-Path -LiteralPath $spawnLog) -and ((Get-Content -LiteralPath $spawnLog -ErrorAction SilentlyContinue).Count -gt 0)) {
            $failures++
            Write-Host ("FAIL spawn log non-empty: {0}" -f $case.Name)
        }
        if ($result.StdErr -match 'connection refused|connect: connection') {
            $failures++
            Write-Host ("FAIL negative case attempted a connection: {0}" -f $case.Name)
        }
    }

    $afterPids = Get-Mp899ProcessPids
    $newPids = @($afterPids | Where-Object { $_ -notin $beforePids })
    if ($newPids.Count -ne 0) {
        $failures++
        Write-Host ("FAIL new go/test/migrate PIDs: {0}" -f ($newPids -join ','))
    }

    Stop-Mp899Monitor -Monitor $monitorState
    $stats = Compare-Mp899DbStats -BeforePath $beforePath -AfterPath $afterPath
    if (-not $stats.AllZero) {
        $failures++
        Write-Host ("FAIL pg_stat_database sessions delta: {0}" -f ($stats.Deltas | ConvertTo-Json -Compress))
    }
    Write-Mp899Log -Name 'pg-stat-delta.json' -Text ($stats | ConvertTo-Json -Depth 5)
    Write-Host ("SUMMARY negative_cases={0} failures={1} negative_go_test_spawns=0" -f $cases.Count, $failures)
    Write-Host ("PG_STAT_DATABASE_DELTA all_zero={0}" -f $stats.AllZero)
    if ($failures -ne 0) { exit 1 }
    exit 0
}

function Invoke-Mp899TestList {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$TestSource,
        [Parameter(Mandatory)][string]$EvidenceDir
    )
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $target = Get-Mp899Target -Which Up
    $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    $tests = @(
        'TestReviewDedupeRenumberedReplay',
        'TestReviewDedupeBackfillFailsClosedOnAppKey',
        'TestDownLedgerPreservesRowsWithoutDownFiles',
        'TestMP899DeferredRetryCleanup',
        'TestMP899InvalidIndexRepair'
    )
    $failures = 0
    try {
        foreach ($test in $tests) {
            $result = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName $test `
                -EnvMap @{
                    'MP880_CLONE_OK' = '1'
                    'MP880_TEST_DATABASE_URL' = $target.RawDsn
                    'PGOPTIONS' = $null
                    'PGSERVICE' = $null
                    'PGSERVICEFILE' = $null
                }
            Write-Mp899Log -Name ("test-$test.json.log") -Text $result.StdOut
            if ($result.ExitCode -ne 0 -or -not $result.Pass -or $result.Skip -ne 0) {
                $failures++
                Write-Host ("FAIL test={0} exit={1} pass={2} skip={3}" -f $test, $result.ExitCode, $result.Pass, $result.Skip)
            } else {
                Write-Host ("PASS test={0}" -f $test)
            }
        }
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
    Write-Host ("SUMMARY tests={0} failures={1}" -f $tests.Count, $failures)
    if ($failures -ne 0) { exit 1 }
    exit 0
}

function Invoke-Mp899Preflight {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$EvidenceDir,
        [string]$Phase = 'pre',
        [string]$BaselineJson
    )
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    if ($Phase -eq 'post' -and -not $BaselineJson) {
        Fail-Mp899 47 '-BaselineJson is required for post preflight'
    }
    if ($Phase -eq 'post' -and -not (Test-Path -LiteralPath $BaselineJson)) {
        Fail-Mp899 48 "baseline preflight not found: $BaselineJson"
    }
    $target = Get-Mp899Target -Which Up
    $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    $jsonPath = Join-Path $EvidenceDir ("preflight-$Phase.json")
    $failure = $false
    try {
        $envMap = @{
            'MP880_CLONE_OK' = '1'
            'MP880_TEST_DATABASE_URL' = $target.RawDsn
            'MP899_PREFLIGHT_JSON' = $jsonPath
            'MP899_PREFLIGHT_PHASE' = $Phase
            'PGOPTIONS' = $null
            'PGSERVICE' = $null
            'PGSERVICEFILE' = $null
        }
        if ($BaselineJson) { $envMap['MP899_BASELINE_JSON'] = $BaselineJson }
        $result = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899Preflight' `
            -EnvMap $envMap
        Write-Mp899Log -Name ("preflight-$Phase-test.log") -Text $result.StdOut
        if ($result.ExitCode -ne 0 -or -not $result.Pass -or $result.Skip -ne 0) {
            Write-Host ("FAIL preflight exit={0} pass={1} skip={2}" -f $result.ExitCode, $result.Pass, $result.Skip)
            $failure = $true
        } elseif (-not (Test-Path -LiteralPath $jsonPath)) {
            Write-Host ("FAIL preflight JSON missing: {0}" -f $jsonPath)
            $failure = $true
        } else {
            $data = [System.IO.File]::ReadAllText($jsonPath, $script:Utf8NoBom) | ConvertFrom-Json
            $errors = @()
            if (-not $data.ok) { $errors += 'json_ok=false' }
            if ($null -eq $data.pending_groups) { $errors += 'pending_groups_missing' }
            if ([int]$data.on_disk -ne 803) { $errors += "on_disk=$($data.on_disk)" }
            if ($null -ne $data.pending_groups) {
                if ([int]$data.pending_groups.upstream_583_606 -ne 24) { $errors += "g583=$($data.pending_groups.upstream_583_606)" }
                if ([int]$data.pending_groups.upstream_607_755 -ne 148) { $errors += "g607=$($data.pending_groups.upstream_607_755)" }
                if ([int]$data.pending_groups.local_762_785 -ne 24) { $errors += "g762=$($data.pending_groups.local_762_785)" }
                if ([int]$data.pending_groups.unexpected -ne 0) { $errors += "gunexpected=$($data.pending_groups.unexpected)" }
            }
            if (@($data.unexpected).Count -ne 0) { $errors += "unexpected=$(@($data.unexpected) -join ',')" }
            if ($data.current_schema -ne 'public') { $errors += "schema=$($data.current_schema)" }
            if ($Phase -in @('pre', 'inventory')) {
                if ([int]$data.common -ne 607) { $errors += "common=$($data.common)" }
                if ([int]$data.pending -ne 196) { $errors += "pending=$($data.pending)" }
                if ([int]$data.ledger -ne 631) { $errors += "ledger=$($data.ledger)" }
                if ($data.max_version -ne '606_chat_message_context_task_index') { $errors += "max=$($data.max_version)" }
            } elseif ($Phase -eq 'post') {
                if ([int]$data.common -ne 803) { $errors += "common=$($data.common)" }
                if ([int]$data.pending -ne 0) { $errors += "pending=$($data.pending)" }
                if ([int]$data.expected_ledger -ne 827) { $errors += "expected_ledger=$($data.expected_ledger)" }
                if ([int]$data.ledger -ne [int]$data.expected_ledger) { $errors += "ledger=$($data.ledger)" }
                if ($data.max_version -ne '785_chat_message_context_task_index') { $errors += "max=$($data.max_version)" }
            } else {
                $errors += "phase=$Phase"
            }
            if ($errors.Count -ne 0) {
                Write-Host ("FAIL preflight assertions: {0}" -f ($errors -join '; '))
                $failure = $true
            }
        }
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
    if ($failure) { exit 1 }
    Write-Host ("PASS preflight phase={0} json={1}" -f $Phase, $jsonPath)
    exit 0
}

function Assert-Mp899LedgerState {
    param(
        [Parameter(Mandatory)]$Data,
        [ValidateSet('pre', 'post', 'final')][string]$Phase
    )
    $errors = @()
    if ($null -eq $Data) { $errors += 'snapshot_missing' }
    if ($Phase -eq 'pre') {
        if ([int64]$Data.count -ne 631) { $errors += "count=$($Data.count)" }
        if ([int64]$Data.common -ne 607) { $errors += "common=$($Data.common)" }
        if ([int64]$Data.on_disk_count -ne 607) { $errors += "on_disk_count=$($Data.on_disk_count)" }
        if ([int64]$Data.legacy_count -ne 24) { $errors += "legacy_count=$($Data.legacy_count)" }
        if ([int64]$Data.pending -ne 196) { $errors += "pending=$($Data.pending)" }
        if ($Data.pending_zero) { $errors += 'pending_zero=true' }
        if ($Data.has_781) { $errors += 'has_781=true' }
        if ($Data.max_version -ne '606_chat_message_context_task_index') { $errors += "max=$($Data.max_version)" }
    } elseif ($Phase -eq 'post') {
        if ([int64]$Data.count -ne 827) { $errors += "count=$($Data.count)" }
        if ([int64]$Data.common -ne 803) { $errors += "common=$($Data.common)" }
        if ([int64]$Data.on_disk_count -ne 803) { $errors += "on_disk_count=$($Data.on_disk_count)" }
        if ([int64]$Data.legacy_count -ne 24) { $errors += "legacy_count=$($Data.legacy_count)" }
        if ([int64]$Data.pending -ne 0) { $errors += "pending=$($Data.pending)" }
        if (-not $Data.pending_zero) { $errors += 'pending_zero=false' }
        if (-not $Data.has_781) { $errors += 'has_781=false' }
        if ($Data.max_version -ne '785_chat_message_context_task_index') { $errors += "max=$($Data.max_version)" }
    } else {
        if ([int64]$Data.count -ne 24) { $errors += "count=$($Data.count)" }
        if ([int64]$Data.common -ne 0) { $errors += "common=$($Data.common)" }
        if ([int64]$Data.on_disk_count -ne 0) { $errors += "on_disk_count=$($Data.on_disk_count)" }
        if ([int64]$Data.legacy_count -ne 24) { $errors += "legacy_count=$($Data.legacy_count)" }
    }
    if ($errors.Count -ne 0) {
        Write-Host ("FAIL ledger state phase={0}: {1}" -f $Phase, ($errors -join '; '))
        exit 1
    }
}

function Invoke-Mp899Up {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$EvidenceDir,
        [Parameter(Mandatory)][string]$Stage,
        [switch]$Again
    )
    $target = Get-Mp899Target -Which Up
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    try {
        $beforeJson = Join-Path $EvidenceDir "ledger-$Stage-before.json"
        $afterJson = Join-Path $EvidenceDir "ledger-$Stage-after.json"
        $envBase = @{
            'MP880_CLONE_OK' = '1'
            'MP880_TEST_DATABASE_URL' = $target.RawDsn
            'MP899_LEDGER_DSN_ENV' = 'MP880_TEST_DATABASE_URL'
            'PGOPTIONS' = $null
            'PGSERVICE' = $null
            'PGSERVICEFILE' = $null
        }
        $beforeEnv = $envBase.Clone()
        $beforeEnv['MP899_LEDGER_JSON'] = $beforeJson
        $before = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899LedgerSnapshot' -EnvMap $beforeEnv
        if ($before.ExitCode -ne 0 -or -not $before.Pass -or $before.Skip -ne 0) {
            Fail-Mp899 50 "up pre-snapshot failed (stage=$Stage)"
        }
        $beforeData = [System.IO.File]::ReadAllText($beforeJson, $script:Utf8NoBom) | ConvertFrom-Json
        if ($Again) {
            Assert-Mp899LedgerState -Data $beforeData -Phase 'post'
        } else {
            Assert-Mp899LedgerState -Data $beforeData -Phase 'pre'
        }

        $result = Invoke-Mp899Migrate -UpgradeWorktree $UpgradeWorktree -Direction 'up' -Dsn $target.RawDsn -Stage $Stage
        $upLines = Get-Mp899UpLineCount $result.StdOut
        $skipLines = Get-Mp899SkipLineCount $result.StdOut
        Write-Host ("UP stage={0} exit={1} timed_out={2} up_lines={3} skip_lines={4}" -f $Stage, $result.ExitCode, $result.TimedOut, $upLines, $skipLines)
        if ($result.ExitCode -ne 0) { Fail-Mp899 51 "up failed (stage=$Stage)" }
        if ($Again) {
            if ($upLines -ne 0 -or $skipLines -ne 803) {
                Fail-Mp899 52 "up-again expected 0 up / 803 skip, got $upLines/$skipLines"
            }
        } else {
            if ($upLines -ne 196 -or $skipLines -ne 607) {
                Fail-Mp899 53 "up expected 196 up / 607 skip, got $upLines/$skipLines"
            }
        }

        $afterEnv = $envBase.Clone()
        $afterEnv['MP899_LEDGER_JSON'] = $afterJson
        $after = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899LedgerSnapshot' -EnvMap $afterEnv
        if ($after.ExitCode -ne 0 -or -not $after.Pass -or $after.Skip -ne 0) {
            Fail-Mp899 54 "up post-snapshot failed (stage=$Stage)"
        }
        $afterData = [System.IO.File]::ReadAllText($afterJson, $script:Utf8NoBom) | ConvertFrom-Json
        Assert-Mp899LedgerState -Data $afterData -Phase 'post'
        if ($Again -and [int64]$beforeData.count -ne [int64]$afterData.count) {
            Fail-Mp899 55 "up-again changed ledger count: $($beforeData.count) -> $($afterData.count)"
        }
        exit 0
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
}

function Invoke-Mp899Down {
    param([Parameter(Mandatory)][string]$UpgradeWorktree, [Parameter(Mandatory)][string]$EvidenceDir, [Parameter(Mandatory)][string]$TestSource)
    $upTarget = Get-Mp899Target -Which Up
    $downTarget = Get-Mp899Target -Which Down
    if ($upTarget.Database -eq $downTarget.Database) {
        Fail-Mp899 40 'up and down DSNs must point at different databases'
    }
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    try {
        $preJson = Join-Path $EvidenceDir 'down-ledger-before-up.json'
        $postJson = Join-Path $EvidenceDir 'down-ledger-after-up.json'
        $finalJson = Join-Path $EvidenceDir 'down-ledger-after-down.json'
        $envBase = @{
            'MP880_CLONE_OK' = '1'
            'MP880_DOWN_DATABASE_URL' = $downTarget.RawDsn
            'MP899_LEDGER_DSN_ENV' = 'MP880_DOWN_DATABASE_URL'
            'PGOPTIONS' = $null
            'PGSERVICE' = $null
            'PGSERVICEFILE' = $null
        }
        $preEnv = $envBase.Clone()
        $preEnv['MP899_LEDGER_JSON'] = $preJson
        $pre = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899LedgerSnapshot' -EnvMap $preEnv
        if ($pre.ExitCode -ne 0 -or -not $pre.Pass -or $pre.Skip -ne 0) { Fail-Mp899 41 'down pre-up ledger snapshot failed' }

        $up = Invoke-Mp899Migrate -UpgradeWorktree $UpgradeWorktree -Direction 'up' -Dsn $downTarget.RawDsn -Stage 'down-preup'
        if ($up.ExitCode -ne 0) { Fail-Mp899 42 ('down clone pre-up failed: ' + $up.StdErr) }
        $postEnv = $envBase.Clone()
        $postEnv['MP899_LEDGER_JSON'] = $postJson
        $post = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899LedgerSnapshot' -EnvMap $postEnv
        if ($post.ExitCode -ne 0 -or -not $post.Pass -or $post.Skip -ne 0) { Fail-Mp899 43 'down post-up ledger snapshot failed' }
        $preData = [System.IO.File]::ReadAllText($preJson, $script:Utf8NoBom) | ConvertFrom-Json
        $postData = [System.IO.File]::ReadAllText($postJson, $script:Utf8NoBom) | ConvertFrom-Json
        Assert-Mp899LedgerState -Data $preData -Phase 'pre'
        Assert-Mp899LedgerState -Data $postData -Phase 'post'
        if (([int64]$postData.count - [int64]$preData.count) -ne 196) {
            Fail-Mp899 44 'down clone did not reach the expected 803 state after up'
        }

        $down = Invoke-Mp899Migrate -UpgradeWorktree $UpgradeWorktree -Direction 'down' -Dsn $downTarget.RawDsn -Stage 'down-primary'
        $downLines = @(($down.StdOut -split "`n") | Where-Object { $_ -match '^\s+(down|skip)\s+' }).Count
        $downCompleted = ($down.ExitCode -eq 0 -and $downLines -eq 803)
        $finalEnv = $envBase.Clone()
        $finalEnv['MP899_LEDGER_JSON'] = $finalJson
        $final = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899LedgerSnapshot' -EnvMap $finalEnv
        if ($final.ExitCode -ne 0 -or -not $final.Pass -or $final.Skip -ne 0) { Fail-Mp899 45 'down final ledger snapshot failed' }
        $finalData = [System.IO.File]::ReadAllText($finalJson, $script:Utf8NoBom) | ConvertFrom-Json
        Write-Host ("DOWN exit={0} down_completed={1} on_disk={2} legacy={3}" -f $down.ExitCode, $downCompleted, $finalData.on_disk_count, $finalData.legacy_count)
        if ($downCompleted) {
            Assert-Mp899LedgerState -Data $finalData -Phase 'final'
        }
        exit 0
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
}

if ($Mode -ne 'StaticSelfTest') {
    if (-not $NoGoGate) {
        if (-not $UpgradeWorktree) { Fail-Mp899 2 '-UpgradeWorktree is required' }
        if (-not (Test-Path -LiteralPath $UpgradeWorktree)) { Fail-Mp899 3 "upgrade worktree not found: $UpgradeWorktree" }
    }
    if (-not $EvidenceDir) { $EvidenceDir = New-Mp899EvidenceDir }
    $devIdentity = Get-Mp899DevIdentity
    Write-Mp899Log -Name 'dev-identity.json' -Text ($devIdentity | ConvertTo-Json -Depth 3)
    Assert-Mp899NoPgEnv
}

switch ($Mode) {
    'StaticSelfTest' { Invoke-Mp899StaticSelfTest }
    'GateOnly' {
        $target = Get-Mp899Target -Which Up
        Write-Host ("GATE_OK host={0} port={1} database={2} sslmode={3} dsn={4}" -f $target.Host, $target.Port, $target.Database, $target.SslMode, $target.RedactedDsn)
        if ($NoGoGate) { exit 0 }
        $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
        try {
            $result = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899CloneDSN' `
                -EnvMap @{
                    'MP880_CLONE_OK' = '1'
                    'MP880_TEST_DATABASE_URL' = $target.RawDsn
                    'PGOPTIONS' = $null
                    'PGSERVICE' = $null
                    'PGSERVICEFILE' = $null
                }
            if ($result.ExitCode -ne 0 -or -not $result.Pass -or $result.Skip -ne 0) {
                Fail-Mp899 $script:GoGateExit 'Go DSN gate failed'
            }
            Write-Host 'GO_GATE_OK'
            exit 0
        } finally {
            Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
        }
    }
    'NegativeGate' {
        Invoke-Mp899NegativeGate -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -TestSource $TestSource -MonitorSource $MonitorSource
    }
    'Preflight' { Invoke-Mp899Preflight -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase 'pre' }
    'Inventory' { Invoke-Mp899Preflight -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase 'inventory' }
    'Verify' { Invoke-Mp899Preflight -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase 'post' }
    'Test' { Invoke-Mp899TestList -UpgradeWorktree $UpgradeWorktree -TestSource $TestSource -EvidenceDir $EvidenceDir }
    'Up' { Invoke-Mp899Up -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Stage 'up-primary' }
    'UpAgain' { Invoke-Mp899Up -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Stage 'up-again-primary' -Again }
    'Down' { Invoke-Mp899Down -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -TestSource $TestSource }
}
