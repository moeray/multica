[CmdletBinding()]
param(
    [ValidateSet(
        'StaticSelfTest',
        'GateOnly',
        'NegativeGate',
        'Preflight',
        'Snapshot',
        'Inventory',
        'Test',
        'Provision',
        'Recover',
        'Restore',
        'CleanupClones',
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
    [string]$Target = '',
    [ValidateSet('pre', 'post', 'down')]
    [string]$Phase = 'pre',
    [string]$RestoreFromDump,
    [string]$DropApprovalCommentId,
    [string]$PgBin,
    [string]$ProdSslRootCert,
    [string]$ArtifactSha,
    [string]$ArtifactPath,
    [string]$RepoRoot,
    [string]$BaselineJson,
    [switch]$AllowGuard,
    [switch]$RestoreOnlyUp,
    [switch]$RestoreOnlyDown,
    [switch]$ExecuteCleanup,
    [string[]]$CleanupDatabaseNames,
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
$script:TargetMissingExit = 16
$script:AdminInvalidExit = 17
$script:ProdInvalidExit = 18
$script:EndpointMismatchExit = 19
$script:ApprovalInvalidExit = 20
$script:ProvisionInvalidExit = 21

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
    Write-Mp899Utf8File -Path (Join-Path $EvidenceDir $Name) -Text (Get-Mp899RedactedText $Text)
}

function Fail-Mp899 {
    param([Parameter(Mandatory)][int]$Code, [Parameter(Mandatory)][string]$Message)
    [Console]::Error.WriteLine("MP899_ERROR: " + (Get-Mp899RedactedText $Message))
    exit $Code
}

function Get-Mp899RedactedDsn {
    param([AllowEmptyString()][string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return '' }
    return [regex]::Replace($Raw, '://[^/\s]+@', '://***:***@')
}

function Get-Mp899RedactedText {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $redacted = [regex]::Replace($Text, '://[^/\s]+@', '://***:***@')
    $redacted = [regex]::Replace($redacted, '(?i)(PGPASSWORD|password)\s*=\s*[^\s;]+', '$1=***')
    foreach ($key in @('MP880_PROD_DUMP_URL', 'MP880_CLONE_ADMIN_URL', 'MP880_TEST_DATABASE_URL', 'MP880_DOWN_DATABASE_URL', 'DATABASE_URL')) {
        $value = [Environment]::GetEnvironmentVariable($key)
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            $redacted = $redacted.Replace($value, '<redacted>')
        }
    }
    return $redacted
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

function Test-Mp899ExactTargetName {
    param([ValidateSet('Up', 'Down')][string]$Which, [Parameter(Mandatory)][string]$Database)
    if ($Which -eq 'Up') { return ($Database -ceq 'multica_mp880') }
    return ($Database -ceq 'multica_mp880_replay')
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
    $expectedDatabase = if ($Which -eq 'Up') { 'multica_mp880' } else { 'multica_mp880_replay' }
    if (-not (Test-Mp899ExactTargetName -Which $Which -Database $target.Database)) {
        Fail-Mp899 $script:TargetSuffixExit "$envName database must be $expectedDatabase, got $($target.Database)"
    }
    return [pscustomobject]@{
        Which       = $Which
        EnvName     = $envName
        RawDsn      = $raw
        Host        = $target.Host
        Port        = $target.Port
        Database    = $target.Database
        Endpoint    = (Get-Mp899NormalizedEndpoint -HostName $target.Host -Port $target.Port)
        SslMode     = $target.SslMode
        RedactedDsn = $target.RedactedDsn
    }
}

function Get-Mp899NormalizedEndpoint {
    param([Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][int]$Port)
    $normalized = $HostName.ToLowerInvariant().Trim('[', ']')
    if ($normalized -in @('localhost', '127.0.0.1', '::1')) {
        $normalized = 'loopback'
    }
    return "$normalized`:$Port"
}

function Resolve-Mp899TargetName {
    param([switch]$AllowBoth)
    $envTarget = [Environment]::GetEnvironmentVariable('MP899_TARGET')
    if ($Target -and $envTarget -and $Target -ne $envTarget) {
        Fail-Mp899 2 "-Target=$Target conflicts with MP899_TARGET=$envTarget"
    }
    $name = if ($Target) { $Target } elseif ($envTarget) { $envTarget } else { 'Up' }
    $allowed = if ($AllowBoth) { @('Up', 'Down', 'Both') } else { @('Up', 'Down') }
    if ($name -notin $allowed) {
        Fail-Mp899 2 "target must be one of $($allowed -join '/'), got $name"
    }
    return $name
}

function Get-Mp899DsnConnInfo {
    param([AllowEmptyString()][string]$Raw)
    $result = [pscustomobject]@{
        Ok = $false
        Reason = ''
        Host = ''
        Port = 0
        User = ''
        Password = ''
        Database = ''
        SslMode = ''
        ConnectTimeout = ''
        Endpoint = ''
        RawDsn = $Raw
    }
    if ([string]::IsNullOrWhiteSpace($Raw)) { $result.Reason = 'empty'; return $result }
    try { $u = [uri]$Raw } catch { $result.Reason = 'uri'; return $result }
    if ($u.Scheme -notin @('postgres', 'postgresql')) { $result.Reason = 'scheme'; return $result }
    if ([string]::IsNullOrWhiteSpace($u.Host)) { $result.Reason = 'host'; return $result }
    if (-not [string]::IsNullOrEmpty($u.Fragment)) { $result.Reason = 'fragment'; return $result }
    if ($u.Host.Contains(',')) { $result.Reason = 'multi-host'; return $result }
    if ([string]::IsNullOrEmpty($u.UserInfo)) { $result.Reason = 'userinfo'; return $result }
    $parts = $u.UserInfo.Split(':', 2)
    if ($parts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($parts[0]) -or [string]::IsNullOrWhiteSpace($parts[1])) {
        $result.Reason = 'credentials'; return $result
    }
    $hostName = $u.Host.Trim('[', ']')
    $port = 5432
    $authority = $u.Authority
    $at = $authority.LastIndexOf('@')
    $hostPort = if ($at -ge 0) { $authority.Substring($at + 1) } else { $authority }
    if ($hostPort -match '^\[(.+)\]:(\d+)$') {
        $hostName = $matches[1]; $port = [int]$matches[2]
    } elseif ($hostPort -match '^(.+):(\d+)$') {
        $hostName = $matches[1]; $port = [int]$matches[2]
    }
    if ($port -lt 1 -or $port -gt 65535) { $result.Reason = 'port'; return $result }
    $database = [uri]::UnescapeDataString($u.AbsolutePath).TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($database) -or $database.Contains('/')) { $result.Reason = 'database'; return $result }
    $queryText = $u.Query
    if ($queryText.StartsWith('?')) { $queryText = $queryText.Substring(1) }
    $query = [System.Web.HttpUtility]::ParseQueryString($queryText)
    foreach ($key in $query.AllKeys) {
        if ($null -eq $key) { continue }
        if ($key -notin @('sslmode', 'connect_timeout')) { $result.Reason = "query-key:$key"; return $result }
        if ($query.GetValues($key).Count -gt 1) { $result.Reason = "duplicate:$key"; return $result }
    }
    $ssl = @($query.GetValues('sslmode') | Where-Object { $null -ne $_ })
    if ($ssl.Count -eq 0) { $result.Reason = 'sslmode'; return $result }
    $timeout = @($query.GetValues('connect_timeout') | Where-Object { $null -ne $_ })
    if ($timeout.Count -gt 0 -and ($timeout[0] -notmatch '^[1-9][0-9]?$' -or [int]$timeout[0] -gt 60)) {
        $result.Reason = 'connect_timeout'; return $result
    }
    $result.Ok = $true
    $result.Host = $hostName
    $result.Port = $port
    $result.User = [uri]::UnescapeDataString($parts[0])
    $result.Password = [uri]::UnescapeDataString($parts[1])
    $result.Database = $database
    $result.SslMode = $ssl[0]
    $result.ConnectTimeout = if ($timeout.Count -gt 0) { $timeout[0] } else { '' }
    $result.Endpoint = Get-Mp899NormalizedEndpoint -HostName $hostName -Port $port
    return $result
}

function Test-Mp899AdminDsn {
    param([AllowEmptyString()][string]$Raw)
    $c = Get-Mp899DsnConnInfo $Raw
    if (-not $c.Ok) { return $c }
    if ($c.Endpoint -notmatch '^loopback:') { $c.Ok = $false; $c.Reason = 'admin-loopback'; return $c }
    if ($c.Database -ne 'postgres') { $c.Ok = $false; $c.Reason = 'admin-database'; return $c }
    if ($c.SslMode -notin @('disable', 'require')) { $c.Ok = $false; $c.Reason = 'admin-sslmode'; return $c }
    $c
}

function Test-Mp899ProdDumpDsn {
    param([AllowEmptyString()][string]$Raw, [string]$RootCert)
    $c = Get-Mp899DsnConnInfo $Raw
    if (-not $c.Ok) { return $c }
    if ($c.Database -in @('postgres', 'multica_mp880', 'multica_mp880_replay')) {
        $c.Ok = $false; $c.Reason = 'prod-database'; return $c
    }
    if ($c.SslMode -notin @('disable', 'require', 'verify-ca', 'verify-full')) {
        $c.Ok = $false; $c.Reason = 'prod-sslmode'; return $c
    }
    if ($c.SslMode -in @('verify-ca', 'verify-full')) {
        if ([string]::IsNullOrWhiteSpace($RootCert) -or -not (Test-Path -LiteralPath $RootCert)) {
            $c.Ok = $false; $c.Reason = 'prod-rootcert'; return $c
        }
    }
    $c
}

function Get-Mp899AdminTarget {
    $raw = [Environment]::GetEnvironmentVariable('MP880_CLONE_ADMIN_URL')
    if ([string]::IsNullOrWhiteSpace($raw)) { Fail-Mp899 $script:TargetMissingExit 'MP880_CLONE_ADMIN_URL is required' }
    $target = Test-Mp899AdminDsn $raw
    if (-not $target.Ok) { Fail-Mp899 $script:AdminInvalidExit "MP880_CLONE_ADMIN_URL is invalid: $($target.Reason)" }
    $target
}

function Get-Mp899ProdTarget {
    $raw = [Environment]::GetEnvironmentVariable('MP880_PROD_DUMP_URL')
    if ([string]::IsNullOrWhiteSpace($raw)) { Fail-Mp899 $script:TargetMissingExit 'MP880_PROD_DUMP_URL is required' }
    $target = Test-Mp899ProdDumpDsn -Raw $raw -RootCert $ProdSslRootCert
    if (-not $target.Ok) { Fail-Mp899 $script:ProdInvalidExit "MP880_PROD_DUMP_URL is invalid: $($target.Reason)" }
    $target
}

function Assert-Mp899EndpointMatrix {
    param($Prod, $Admin, $Up, $Down)
    $errors = @()
    if ($Admin.Endpoint -ne $Up.Endpoint -or $Admin.Endpoint -ne $Down.Endpoint) {
        $errors += "clone endpoints admin=$($Admin.Endpoint) up=$($Up.Endpoint) down=$($Down.Endpoint)"
    }
    if ($Prod.Endpoint -eq $Admin.Endpoint) { $errors += "prod endpoint equals clone: $($Prod.Endpoint)" }
    if ($Admin.Database -ne 'postgres') { $errors += "admin db=$($Admin.Database)" }
    if ($Up.Database -ne 'multica_mp880') { $errors += "up db=$($Up.Database)" }
    if ($Down.Database -ne 'multica_mp880_replay') { $errors += "down db=$($Down.Database)" }
    if ($errors.Count -ne 0) {
        Fail-Mp899 $script:EndpointMismatchExit ("endpoint matrix failed: " + ($errors -join '; '))
    }
}

function Get-Mp899PgBin {
    if ($PgBin -and (Test-Path -LiteralPath $PgBin)) { return $PgBin }
    $envBin = [Environment]::GetEnvironmentVariable('MP880_PG_BIN')
    if ($envBin -and (Test-Path -LiteralPath $envBin)) { return $envBin }
    $dump = Get-Command pg_dump.exe -ErrorAction SilentlyContinue
    if ($dump) { return (Split-Path -Parent $dump.Source) }
    Fail-Mp899 $script:ProvisionInvalidExit 'PostgreSQL bin directory not found; set -PgBin or MP880_PG_BIN'
}

function Get-Mp899PgEnv {
    param([Parameter(Mandatory)][string]$Raw, [string]$Purpose)
    $c = Get-Mp899DsnConnInfo $Raw
    if (-not $c.Ok) { Fail-Mp899 $script:ProvisionInvalidExit "pg DSN parse failed: $($c.Reason)" }
    $envMap = @{
        'PGPASSWORD' = $c.Password
        'PGSSLMODE' = $c.SslMode
    }
    if ($c.ConnectTimeout) { $envMap['PGCONNECT_TIMEOUT'] = $c.ConnectTimeout }
    if ($Purpose -eq 'pg_dump' -and $ProdSslRootCert) { $envMap['PGSSLROOTCERT'] = $ProdSslRootCert }
    $envMap
}

function Get-Mp899BaseEnv {
    $keys = @(
        'PATH', 'SystemRoot', 'WINDIR', 'TEMP', 'TMP', 'COMSPEC', 'PATHEXT',
        'USERPROFILE', 'HOMEDRIVE', 'HOMEPATH', 'APPDATA', 'LOCALAPPDATA',
        'PROCESSOR_ARCHITECTURE', 'NUMBER_OF_PROCESSORS',
        'GOCACHE', 'GOMODCACHE',
        'GOPATH', 'GOROOT', 'GOENV', 'GOFLAGS', 'CGO_ENABLED'
    )
    $envMap = @{}
    foreach ($key in $keys) {
        $value = [Environment]::GetEnvironmentVariable($key)
        if (-not [string]::IsNullOrWhiteSpace($value)) { $envMap[$key] = $value }
    }
    if (-not $script:EmptyPgPassFile) {
        $passDir = if ($script:EvidenceDir) { $script:EvidenceDir } else { [System.IO.Path]::GetTempPath() }
        $script:EmptyPgPassFile = Join-Path $passDir 'pgpass.empty'
        [System.IO.File]::WriteAllText($script:EmptyPgPassFile, '', $script:Utf8NoBom)
    }
    $envMap['PGPASSFILE'] = $script:EmptyPgPassFile
    $envMap
}

function Invoke-Mp899PgTool {
    param(
        [Parameter(Mandatory)][string]$Tool,
        [Parameter(Mandatory)][string]$Dsn,
        [Parameter(Mandatory)][string]$Purpose,
        [string[]]$ExtraArgs = @(),
        [string]$Database,
        [switch]$NoDatabase,
        [int]$TimeoutMs = 7200000
    )
    $c = Get-Mp899DsnConnInfo $Dsn
    if (-not $c.Ok) { Fail-Mp899 $script:ProvisionInvalidExit "pg target parse failed: $($c.Reason)" }
    $bin = Get-Mp899PgBin
    $exe = Join-Path $bin $Tool
    $db = if ($NoDatabase) { '' } elseif ($Database) { $Database } else { $c.Database }
    $args = @()
    if ($Tool -in @('pg_dump.exe', 'pg_restore.exe')) {
        $args += @('--host', $c.Host, '--port', "$($c.Port)", '--username', $c.User, '--dbname', $db, '--no-password')
    } elseif ($Tool -eq 'psql.exe') {
        $args += @('-h', $c.Host, '-p', "$($c.Port)", '-U', $c.User, '-d', $db, '-w')
    } else {
        $args += @('-h', $c.Host, '-p', "$($c.Port)", '-U', $c.User, '-w')
        if ($db) { $args += $db }
    }
    $args += $ExtraArgs
    $envMap = Get-Mp899PgEnv -Raw $Dsn -Purpose $Purpose
    Invoke-Mp899Child -Exe $exe -ArgList $args -EnvMap $envMap -TimeoutMs $TimeoutMs -RecordSpawn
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

    $psi.EnvironmentVariables.Clear()
    $baseEnv = Get-Mp899BaseEnv
    foreach ($key in $baseEnv.Keys) {
        $psi.EnvironmentVariables[$key] = [string]$baseEnv[$key]
    }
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
    Write-Mp899Log -Name 'test-harness.json' -Text (@{
        source = $TestSource
        destination = $dest
        source_sha256 = $srcHash
        destination_sha256 = $dstHash
    } | ConvertTo-Json)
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

function Get-Mp899MonitorEnv {
    param([Parameter(Mandatory)][string]$Dsn)
    $envMap = Get-Mp899BaseEnv
    $envMap['MP880_TEST_DATABASE_URL'] = $Dsn
    return $envMap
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
    $psi.EnvironmentVariables.Clear()
    $monitorEnv = Get-Mp899MonitorEnv -Dsn $Dsn
    foreach ($key in $monitorEnv.Keys) {
        $psi.EnvironmentVariables[$key] = [string]$monitorEnv[$key]
    }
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
        BackendsDeltaGate = $false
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
    $repoRoot = Get-Mp899RepoRoot
    try {
        $branchRaw = & git -C $repoRoot branch --show-current 2>$null
    } catch {
        $branchRaw = $null
    }
    $branch = if ($null -eq $branchRaw) { '' } else { ($branchRaw -join '').Trim() }
    try {
        $headRaw = & git -C $repoRoot rev-parse HEAD 2>$null
    } catch {
        $headRaw = $null
    }
    $head = if ($null -eq $headRaw) { '' } else { ($headRaw -join '').Trim() }
    $detached = [string]::IsNullOrWhiteSpace($branch)
    if ($detached) { $branch = 'DETACHED' }
    return [pscustomobject]@{
        branch   = $branch
        head     = $head
        detached = $detached
    }
}

function Get-Mp899RepoRoot {
    if ($RepoRoot) { return (Resolve-Path $RepoRoot).Path }
    if (-not [string]::IsNullOrWhiteSpace($env:MP899_REPO_ROOT)) { return (Resolve-Path $env:MP899_REPO_ROOT).Path }
    if ($UpgradeWorktree -and (Test-Path -LiteralPath (Join-Path $UpgradeWorktree '.git'))) {
        return (Resolve-Path $UpgradeWorktree).Path
    }
    try {
        $top = (& git -C $PSScriptRoot rev-parse --show-toplevel 2>$null)
        if ($null -ne $top -and -not [string]::IsNullOrWhiteSpace(($top -join '').Trim())) {
            return (Resolve-Path (($top -join '').Trim())).Path
        }
    } catch {
    }
    return (Resolve-Path $PSScriptRoot).Path
}

function Assert-Mp899Artifact {
    param([Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][string]$Path)
    $repo = Get-Mp899RepoRoot
    $expected = (& git -C $repo rev-parse "${Sha}:docs/upgrade/mp899-rehearse.ps1" 2>$null)
    if ($null -eq $expected) { Fail-Mp899 2 "cannot resolve artifact blob for $Sha" }
    $expected = ($expected -join '').Trim()
    $actual = (& git hash-object $Path 2>$null)
    if ($null -eq $actual) { Fail-Mp899 2 "cannot hash artifact $Path" }
    $actual = ($actual -join '').Trim()
    if ($expected -ne $actual) { Fail-Mp899 2 "artifact blob mismatch: expected $expected, got $actual" }
    $running = (& git hash-object $PSCommandPath 2>$null)
    if ($null -eq $running) { Fail-Mp899 2 'cannot hash running script' }
    $running = ($running -join '').Trim()
    if ($running -ne $expected) { Fail-Mp899 2 "running script is not the approved artifact: $running != $expected" }
    $bytes = (Get-Item -LiteralPath $Path).Length
    $sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    Write-Mp899Log -Name 'artifact.json' -Text (@{
        commit = $Sha
        blob_sha1 = $expected
        bytes = $bytes
        sha256 = $sha256
        path = $Path
    } | ConvertTo-Json)
}

function Assert-Mp899NoPgEnv {
    foreach ($key in @('PGOPTIONS', 'PGSERVICE', 'PGSERVICEFILE', 'PGPASSFILE')) {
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
    $exactCases = @(
        @{ Which = 'Up'; Database = 'multica_mp880'; Want = $true },
        @{ Which = 'Up'; Database = 'foo_mp880'; Want = $false },
        @{ Which = 'Up'; Database = 'multica_mp880_replay'; Want = $false },
        @{ Which = 'Down'; Database = 'multica_mp880_replay'; Want = $true },
        @{ Which = 'Down'; Database = 'multica_mp880'; Want = $false }
    )
    foreach ($case in $exactCases) {
        $got = Test-Mp899ExactTargetName -Which $case.Which -Database $case.Database
        if ($got -ne $case.Want) {
            $failures++
            Write-Host ("FAIL exact which={0} db={1} got={2}" -f $case.Which, $case.Database, $got)
        }
    }
    $adminAccept = Test-Mp899AdminDsn 'postgresql://u:p@127.0.0.1:5432/postgres?sslmode=disable&connect_timeout=5'
    if (-not $adminAccept.Ok) { $failures++; Write-Host 'FAIL admin accept' }
    foreach ($dsn in @(
        'postgresql://u:p@10.0.0.1:5432/postgres?sslmode=disable',
        'postgresql://u:p@127.0.0.1:5432/multica_mp880?sslmode=disable',
        'postgresql://u@127.0.0.1:5432/postgres?sslmode=disable',
        'postgresql://u:p@127.0.0.1:5432/postgres?sslmode=verify-full',
        'postgresql://u:p@127.0.0.1:5432/postgres?sslmode=disable#frag',
        'postgresql:///postgres?sslmode=disable'
    )) {
        if ((Test-Mp899AdminDsn $dsn).Ok) { $failures++; Write-Host ("FAIL admin reject accepted: {0}" -f (Get-Mp899RedactedDsn $dsn)) }
    }
    $prodAccept = Test-Mp899ProdDumpDsn -Raw 'postgresql://u:p@db.example:5432/multica?sslmode=require&connect_timeout=5' -RootCert ''
    if (-not $prodAccept.Ok) { $failures++; Write-Host 'FAIL prod accept' }
    foreach ($dsn in @(
        'postgresql://u:p@db.example:5432/postgres?sslmode=require',
        'postgresql://u:p@db.example:5432/multica_mp880?sslmode=require',
        'postgresql://u:p@db.example:5432/multica?sslmode=prefer',
        'postgresql://u@db.example:5432/multica?sslmode=require',
        'postgresql://u:p@db.example:5432/multica?sslmode=require&host=x'
    )) {
        if ((Test-Mp899ProdDumpDsn -Raw $dsn -RootCert '').Ok) { $failures++; Write-Host ("FAIL prod reject accepted: {0}" -f (Get-Mp899RedactedDsn $dsn)) }
    }
    $verifyFullDsn = 'postgresql://u:p@db.example:5432/multica?sslmode=verify-full'
    if ((Test-Mp899ProdDumpDsn -Raw $verifyFullDsn -RootCert '').Ok) {
        $failures++
        Write-Host 'FAIL prod verify-full accepted without root cert'
    }
    $certPath = Join-Path ([System.IO.Path]::GetTempPath()) ('mp899-root-' + [guid]::NewGuid().ToString('N') + '.pem')
    try {
        Write-Mp899Utf8File -Path $certPath -Text 'test-root-cert'
        if (-not (Test-Mp899ProdDumpDsn -Raw $verifyFullDsn -RootCert $certPath).Ok) {
            $failures++
            Write-Host 'FAIL prod verify-full rejected with root cert'
        }
    } finally {
        if (Test-Path -LiteralPath $certPath) { Remove-Item -LiteralPath $certPath -Force }
    }
    $endpointCases = @(
        @{ H = 'localhost'; P = 5432; Want = 'loopback:5432' },
        @{ H = '127.0.0.1'; P = 5432; Want = 'loopback:5432' },
        @{ H = '::1'; P = 5433; Want = 'loopback:5433' },
        @{ H = 'db.example'; P = 5432; Want = 'db.example:5432' }
    )
    foreach ($case in $endpointCases) {
        $got = Get-Mp899NormalizedEndpoint -HostName $case.H -Port $case.P
        if ($got -ne $case.Want) { $failures++; Write-Host ("FAIL endpoint {0} got {1}" -f $case.H, $got) }
    }
    $redactionInput = 'postgres://user:pass@db.example:5432/multica?sslmode=require password=supersecret'
    $redactionOutput = Get-Mp899RedactedText $redactionInput
    if ($redactionOutput -match 'user:pass|supersecret') {
        $failures++
        Write-Host 'FAIL log redaction'
    }
    $logDir = Join-Path ([System.IO.Path]::GetTempPath()) ('mp899-log-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $oldEvidence = $script:EvidenceDir
    try {
        $script:EvidenceDir = $logDir
        Write-Mp899Log -Name 'redaction.log' -Text $redactionInput
        $logText = [System.IO.File]::ReadAllText((Join-Path $logDir 'redaction.log'), $script:Utf8NoBom)
        if ($logText -match 'user:pass|supersecret') {
            $failures++
            Write-Host 'FAIL log file redaction'
        }
    } finally {
        $script:EvidenceDir = $oldEvidence
        Remove-Item -LiteralPath $logDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $localeFixture = "CREATE DATABASE multica WITH TEMPLATE = template0 ENCODING = 'UTF8' LOCALE = 'C.UTF-8' LOCALE_PROVIDER = 'libc';"
    $localeInfo = Get-Mp899DatabaseLocaleInfo -SchemaText $localeFixture
    if (-not $localeInfo.Ok -or $localeInfo.Collate -ne 'C.UTF-8' -or $localeInfo.Provider -ne 'libc') {
        $failures++
        Write-Host 'FAIL PG17 LOCALE fixture'
    }
    $icuFixture = "CREATE DATABASE multica WITH TEMPLATE = template0 ENCODING = 'UTF8' ICU_LOCALE = 'en-US' LOCALE_PROVIDER = 'icu';"
    $icuInfo = Get-Mp899DatabaseLocaleInfo -SchemaText $icuFixture
    if (-not $icuInfo.Ok -or $icuInfo.Provider -ne 'icu') {
        $failures++
        Write-Host 'FAIL PG17 ICU locale fixture'
    }

    $saved = @{}
    foreach ($key in @('MP880_PROD_DUMP_URL', 'MP880_CLONE_ADMIN_URL', 'PGPASSWORD', 'PGHOST', 'PGPORT', 'PGUSER', 'PGDATABASE', 'PGPASSFILE', 'PGSSLROOTCERT')) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, "MP899_SENTINEL_$key", 'Process')
    }
    try {
        $leak = Invoke-Mp899Child -Exe 'cmd.exe' -ArgList @('/c', 'set') -TimeoutMs 30000
        if ($leak.ExitCode -ne 0) {
            $failures++
            Write-Host 'FAIL child env dump command failed'
        } else {
            foreach ($key in @('MP880_PROD_DUMP_URL', 'MP880_CLONE_ADMIN_URL', 'PGPASSWORD', 'PGHOST', 'PGPORT', 'PGUSER', 'PGDATABASE', 'PGSSLROOTCERT')) {
                if ($leak.StdOut -match [regex]::Escape("$key=MP899_SENTINEL_$key")) {
                    $failures++
                    Write-Host ("FAIL child inherited {0}" -f $key)
                }
            }
            if ($leak.StdOut -match 'MP899_SENTINEL_PGPASSFILE') {
                $failures++
                Write-Host 'FAIL child inherited parent PGPASSFILE'
            }
        }
    } finally {
        foreach ($key in $saved.Keys) {
            [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process')
        }
    }
    $monitorEnv = Get-Mp899MonitorEnv -Dsn 'postgres://u:p@127.0.0.1:5432/multica_mp880?sslmode=disable'
    foreach ($key in @('MP880_PROD_DUMP_URL', 'MP880_CLONE_ADMIN_URL', 'PGPASSWORD', 'PGHOST', 'PGPORT', 'PGUSER', 'PGDATABASE', 'PGSSLROOTCERT')) {
        if ($monitorEnv.ContainsKey($key)) {
            $failures++
            Write-Host ("FAIL monitor env contains {0}" -f $key)
        }
    }
    if (-not $monitorEnv.ContainsKey('PGPASSFILE')) {
        $failures++
        Write-Host 'FAIL monitor env missing controlled PGPASSFILE'
    }
    $dryRun = [pscustomobject]@{
        created_at = '2026-12-02T00:00:00Z'
        databases = @('multica_mp880', 'multica_mp880_replay')
    }
    $approvalBody = 'APPROVE DROP multica_mp880 multica_mp880_replay'
    $approvalBase = [pscustomobject]@{
        id = 'test-approval-id'
        issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'
        author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'
        created_at = '2026-12-02T00:01:00Z'
        body = $approvalBody
        body_sha256 = (Get-Mp899Sha256Text $approvalBody)
    }
    $approvalCases = @(
        @{ A = $approvalBase; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $false },
        @{ A = [pscustomobject]@{ id = 'x'; issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = '2026-12-02T00:01:00Z'; body = 'Owner allows creating multica_mp880 and multica_mp880_replay'; body_sha256 = (Get-Mp899Sha256Text 'Owner allows creating multica_mp880 and multica_mp880_replay') }; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true },
        @{ A = [pscustomobject]@{ id = 'x'; issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = '2026-12-02T00:01:00Z'; body = 'DO NOT APPROVE DROP multica_mp880 multica_mp880_replay'; body_sha256 = (Get-Mp899Sha256Text 'DO NOT APPROVE DROP multica_mp880 multica_mp880_replay') }; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true },
        @{ A = [pscustomobject]@{ id = 'x'; issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = ''; body = $approvalBody; body_sha256 = (Get-Mp899Sha256Text $approvalBody) }; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true },
        @{ A = [pscustomobject]@{ id = 'x'; issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = '2026-12-02T00:01:00Z'; body = $approvalBody; body_sha256 = 'bad' }; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true },
        @{ A = $approvalBase; D = [pscustomobject]@{ created_at = '2026-12-02T00:00:00Z'; databases = @('multica_mp880') }; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true },
        @{ A = [pscustomobject]@{ id = 'x'; issue_id = 'other-issue'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = '2026-12-02T00:01:00Z'; body = $approvalBody; body_sha256 = (Get-Mp899Sha256Text $approvalBody) }; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true },
        @{ A = [pscustomobject]@{ id = 'x'; issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'; author_id = 'not-an-owner'; created_at = '2026-12-02T00:01:00Z'; body = $approvalBody; body_sha256 = (Get-Mp899Sha256Text $approvalBody) }; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true },
        @{ A = [pscustomobject]@{ id = 'x'; issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = '2026-12-01T23:59:00Z'; body = $approvalBody; body_sha256 = (Get-Mp899Sha256Text $approvalBody) }; D = $dryRun; N = @('multica_mp880', 'multica_mp880_replay'); WantErrors = $true }
    )
    foreach ($case in $approvalCases) {
        $got = @(Test-Mp899ApprovalDocument -Approval $case.A -DryRun $case.D -Names $case.N)
        if (($got.Count -gt 0) -ne $case.WantErrors) {
            $failures++
            Write-Host ("FAIL approval case errors={0}" -f ($got -join ','))
        }
    }
    $platformJson = @(
        [pscustomobject]@{ id = 'platform-comment-1'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = '2026-12-02T00:01:00Z'; content = 'not an approval' },
        [pscustomobject]@{ id = 'platform-comment-2'; author_id = '70965e4d-2761-4e77-928a-6370061cb3ee'; created_at = '2026-12-02T00:02:00Z'; content = $approvalBody }
    ) | ConvertTo-Json -Depth 4
    $platformComment = Get-Mp899CommentFromJson -RawJson $platformJson -CommentId 'platform-comment-2'
    if ($null -eq $platformComment -or $platformComment.body -ne $approvalBody) {
        $failures++
        Write-Host 'FAIL platform comment JSON fixture'
    } else {
        $platformApproval = [pscustomobject]@{
            id = 'platform-comment-2'
            issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'
            author_id = $platformComment.author_id
            created_at = $platformComment.created_at
            body = $platformComment.body
            body_sha256 = (Get-Mp899Sha256Text $platformComment.body)
        }
        if (@(Test-Mp899ApprovalDocument -Approval $platformApproval -DryRun $dryRun -Names @('multica_mp880', 'multica_mp880_replay')).Count -ne 0) {
            $failures++
            Write-Host 'FAIL platform approval fixture'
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
    Write-Host ("SUMMARY accept={0} reject={1} clone_ok={2} suffix={3} exact={4} admin={5} prod={6} endpoint={7} env={8} monitor_env={9} approval={10} platform_json={11} platform_approval={12} redaction={13} log_file={14} locale={15} stats_reset={16} failures={17}" -f $accept.Count, $reject.Count, $cloneOkCases.Count, $suffixCases.Count, $exactCases.Count, 1, 1, $endpointCases.Count, 1, 1, $approvalCases.Count, 1, 1, 1, 1, 2, 1, $failures)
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
        @{ Name = 'clone_ok_unset'; CloneOk = $null; Dsn = $target.RawDsn; Pg = @{}; ExitCode = 10 },
        @{ Name = 'clone_ok_empty'; CloneOk = ''; Dsn = $target.RawDsn; Pg = @{}; ExitCode = 10 },
        @{ Name = 'clone_ok_zero'; CloneOk = '0'; Dsn = $target.RawDsn; Pg = @{}; ExitCode = 10 },
        @{ Name = 'clone_ok_true'; CloneOk = 'true'; Dsn = $target.RawDsn; Pg = @{}; ExitCode = 10 },
        @{ Name = 'clone_ok_TRUE'; CloneOk = 'TRUE'; Dsn = $target.RawDsn; Pg = @{}; ExitCode = 10 },
        @{ Name = 'clone_ok_spaced'; CloneOk = ' 1 '; Dsn = $target.RawDsn; Pg = @{}; ExitCode = 10 },
        @{ Name = 'dsn_empty'; CloneOk = '1'; Dsn = ''; Pg = @{}; ExitCode = 11 },
        @{ Name = 'dsn_scheme'; CloneOk = '1'; Dsn = 'mysql://u:p@127.0.0.1:5432/x_mp880?sslmode=disable'; Pg = @{}; ExitCode = 13 },
        @{ Name = 'dsn_multi_host'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1,localhost:5432/x_mp880?sslmode=disable'; Pg = @{}; ExitCode = 13 },
        @{ Name = 'dsn_non_loopback'; CloneOk = '1'; Dsn = 'postgres://u:p@10.0.0.1:5432/x_mp880?sslmode=disable'; Pg = @{}; ExitCode = 13 },
        @{ Name = 'dsn_no_password'; CloneOk = '1'; Dsn = 'postgres://u@127.0.0.1:5432/x_mp880?sslmode=disable'; Pg = @{}; ExitCode = 13 },
        @{ Name = 'dsn_bad_suffix'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1:5432/x?sslmode=disable'; Pg = @{}; ExitCode = 13 },
        @{ Name = 'dsn_bad_sslmode'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1:5432/x_mp880?sslmode=prefer'; Pg = @{}; ExitCode = 13 },
        @{ Name = 'dsn_extra_query'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1:5432/x_mp880?sslmode=disable&host=prod'; Pg = @{}; ExitCode = 13 },
        @{ Name = 'pgoptions'; CloneOk = '1'; Dsn = $target.RawDsn; Pg = @{ PGOPTIONS = '-csearch_path=prod' }; ExitCode = 12 },
        @{ Name = 'up_wrong_exact_suffix'; CloneOk = '1'; Dsn = 'postgres://u:p@127.0.0.1:5432/foo_mp880?sslmode=disable'; Pg = @{}; ExitCode = 15 }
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
            'PGPASSFILE' = $null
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
        if ($result.ExitCode -ne $case.ExitCode) {
            $failures++
            Write-Host ("FAIL negative case exit={0} want={1}: {2}" -f $result.ExitCode, $case.ExitCode, $case.Name)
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
                    'MP899_TARGET' = 'Up'
                    'MP899_EXPECTED_DATABASE' = $target.Database
                    'PGOPTIONS' = $null
                    'PGSERVICE' = $null
                    'PGSERVICEFILE' = $null
                }
            Write-Mp899Log -Name ("test-$test.json.log") -Text ($result.StdOut + "`n" + $result.StdErr)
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
        [string]$BaselineJson,
        [string]$ResultName
    )
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $targetName = Resolve-Mp899TargetName
    $targetKey = $targetName.ToLowerInvariant()
    if ($Phase -eq 'post' -and [string]::IsNullOrWhiteSpace($BaselineJson)) {
        $BaselineJson = Join-Path $EvidenceDir "preflight-$targetKey-pre.json"
    }
    if ($Phase -eq 'post' -and -not (Test-Path -LiteralPath $BaselineJson)) {
        Fail-Mp899 48 "baseline preflight not found: $BaselineJson"
    }
    $baselineData = $null
    if ($BaselineJson) {
        $baselineData = [System.IO.File]::ReadAllText($BaselineJson, $script:Utf8NoBom) | ConvertFrom-Json
    }
    $target = Get-Mp899Target -Which $targetName
    $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    $jsonPath = if ($ResultName) {
        Join-Path $EvidenceDir $ResultName
    } else {
        Join-Path $EvidenceDir ("preflight-$targetKey-$Phase.json")
    }
    $failure = $false
    try {
        $envMap = @{
            'MP880_CLONE_OK' = '1'
            'MP899_TARGET' = $targetName
            'MP899_EXPECTED_DATABASE' = $target.Database
            'MP899_PREFLIGHT_JSON' = $jsonPath
            'MP899_PREFLIGHT_PHASE' = $Phase
            'PGOPTIONS' = $null
            'PGSERVICE' = $null
            'PGSERVICEFILE' = $null
        }
        if ($targetName -eq 'Up') {
            $envMap['MP880_TEST_DATABASE_URL'] = $target.RawDsn
        } else {
            $envMap['MP880_DOWN_DATABASE_URL'] = $target.RawDsn
        }
        if ($BaselineJson) { $envMap['MP899_BASELINE_JSON'] = $BaselineJson }
        $result = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899Preflight' `
            -EnvMap $envMap
        Write-Mp899Log -Name ("preflight-$targetKey-$Phase-test.log") -Text ($result.StdOut + "`n" + $result.StdErr)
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
            if ($data.current_database -ne $target.Database) { $errors += "database=$($data.current_database)" }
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
            if ($data.v1_usable) { $errors += 'v1_usable=true' }
            if (-not $data.v2_usable) { $errors += 'v2_usable=false' }
            if ($data.plan_apply) { $errors += 'plan_apply=true' }
            if ($data.plan_reason -ne 'v2 index already usable') { $errors += "plan_reason=$($data.plan_reason)" }
            if ($data.plan_error) { $errors += "plan_error=$($data.plan_error)" }
            if ($data.v1_shape.exists) { $errors += 'v1_shape_exists' }
            if (-not $data.v2_shape.exists) {
                $errors += 'v2_shape_missing'
            } else {
                if (-not $data.v2_shape.unique -or -not $data.v2_shape.valid -or -not $data.v2_shape.ready -or -not $data.v2_shape.live) {
                    $errors += 'v2_shape_flags'
                }
                if ([int]$data.v2_shape.nkeyatts -ne 1 -or [int]$data.v2_shape.natts -ne 1) {
                    $errors += 'v2_shape_columns'
                }
                $expectedV2Predicate = "(dedupe_key IS NOT NULL) AND (status = ANY (ARRAY['queued'::text, 'deferred'::text, 'dispatched'::text, 'running'::text, 'waiting_local_directory'::text]))"
                if ($data.v2_shape.predicate -ne $expectedV2Predicate) { $errors += 'v2_shape_predicate' }
            }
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
            if ($BaselineJson) {
                $fields = @('v1_shape', 'v2_shape', 'plan_apply', 'plan_reason', 'table_counts', 'table_checksums')
                if ($Phase -eq 'pre') {
                    $fields += @('on_disk', 'ledger', 'common', 'pending', 'pending_groups', 'max_version')
                }
                foreach ($field in $fields) {
                    $a = $data.$field | ConvertTo-Json -Depth 12 -Compress
                    $b = $baselineData.$field | ConvertTo-Json -Depth 12 -Compress
                    if ($a -ne $b) { $errors += "baseline_diff:$field" }
                }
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

function Invoke-Mp899Snapshot {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$EvidenceDir,
        [string]$Phase = 'pre',
        [string]$BaselineJson
    )
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $targetName = Resolve-Mp899TargetName
    $targetKey = $targetName.ToLowerInvariant()
    $target = Get-Mp899Target -Which $targetName
    if ($Phase -eq 'post' -and [string]::IsNullOrWhiteSpace($BaselineJson)) {
        $BaselineJson = Join-Path $EvidenceDir "snapshot-$targetKey-pre.json"
    }
    if ($Phase -eq 'post' -and -not (Test-Path -LiteralPath $BaselineJson)) {
        Fail-Mp899 $script:ProvisionInvalidExit "snapshot baseline missing: $BaselineJson"
    }
    $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    $jsonPath = Join-Path $EvidenceDir ("snapshot-$targetKey-$Phase.json")
    $failure = $false
    try {
        $ledgerEnv = if ($targetName -eq 'Up') { 'MP880_TEST_DATABASE_URL' } else { 'MP880_DOWN_DATABASE_URL' }
        $envMap = @{
            'MP880_CLONE_OK' = '1'
            'MP899_TARGET' = $targetName
            'MP899_EXPECTED_DATABASE' = $target.Database
            'MP899_LEDGER_JSON' = $jsonPath
            'MP899_LEDGER_DSN_ENV' = $ledgerEnv
            'PGOPTIONS' = $null
            'PGSERVICE' = $null
            'PGSERVICEFILE' = $null
        }
        if ($targetName -eq 'Up') {
            $envMap['MP880_TEST_DATABASE_URL'] = $target.RawDsn
        } else {
            $envMap['MP880_DOWN_DATABASE_URL'] = $target.RawDsn
        }
        $result = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899LedgerSnapshot' -EnvMap $envMap
        Write-Mp899Log -Name ("snapshot-$targetKey-$Phase-test.log") -Text ($result.StdOut + "`n" + $result.StdErr)
        if ($result.ExitCode -ne 0 -or -not $result.Pass -or $result.Skip -ne 0) {
            Write-Host ("FAIL snapshot target={0} phase={1} exit={2} pass={3} skip={4}" -f $targetName, $Phase, $result.ExitCode, $result.Pass, $result.Skip)
            $failure = $true
        } elseif (-not (Test-Path -LiteralPath $jsonPath)) {
            Write-Host ("FAIL snapshot JSON missing: {0}" -f $jsonPath)
            $failure = $true
        } else {
            $data = [System.IO.File]::ReadAllText($jsonPath, $script:Utf8NoBom) | ConvertFrom-Json
            if ($data.database -ne $target.Database) {
                Write-Host ("FAIL snapshot database={0}, want {1}" -f $data.database, $target.Database)
                $failure = $true
            }
            if ($BaselineJson) {
                $baseline = [System.IO.File]::ReadAllText($BaselineJson, $script:Utf8NoBom) | ConvertFrom-Json
                foreach ($field in @('count', 'on_disk_count', 'common', 'legacy_count', 'pending', 'pending_zero', 'has_781', 'max_version')) {
                    $actualValue = $data.$field | ConvertTo-Json -Compress
                    $baselineValue = $baseline.$field | ConvertTo-Json -Compress
                    if ($actualValue -ne $baselineValue) {
                        Write-Host ("FAIL snapshot baseline diff field={0}" -f $field)
                        $failure = $true
                    }
                }
            }
        }
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
    if ($failure) { exit 1 }
    Write-Host ("PASS snapshot target={0} phase={1} json={2}" -f $targetName, $Phase, $jsonPath)
    exit 0
}

function Invoke-Mp899Inventory {
    param(
        [Parameter(Mandatory)][string]$UpgradeWorktree,
        [Parameter(Mandatory)][string]$EvidenceDir,
        [string]$Phase = 'pre'
    )
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $targetName = Resolve-Mp899TargetName
    $targetKey = $targetName.ToLowerInvariant()
    $target = Get-Mp899Target -Which $targetName
    $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    $outputPhase = if ($Phase -eq 'down') { 'post' } else { $Phase }
    $jsonPath = Join-Path $EvidenceDir ("inventory-$targetKey-$outputPhase.json")
    $baselinePath = Join-Path $EvidenceDir ("inventory-$targetKey-pre.json")
    if ($Phase -in @('post', 'down') -and -not (Test-Path -LiteralPath $baselinePath)) {
        Fail-Mp899 $script:ProvisionInvalidExit "inventory baseline missing: $baselinePath"
    }
    $failure = $false
    try {
        $envMap = @{
            'MP880_CLONE_OK' = '1'
            'MP899_TARGET' = $targetName
            'MP899_EXPECTED_DATABASE' = $target.Database
            'MP899_INVENTORY_JSON' = $jsonPath
            'MP899_INVENTORY_PHASE' = $Phase
            'PGOPTIONS' = $null
            'PGSERVICE' = $null
            'PGSERVICEFILE' = $null
        }
        if ($targetName -eq 'Up') {
            $envMap['MP880_TEST_DATABASE_URL'] = $target.RawDsn
        } else {
            $envMap['MP880_DOWN_DATABASE_URL'] = $target.RawDsn
        }
        if ($Phase -in @('post', 'down')) { $envMap['MP899_INVENTORY_BASELINE'] = $baselinePath }
        $result = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899Inventory' -EnvMap $envMap
        Write-Mp899Log -Name ("inventory-$targetKey-$outputPhase-test.log") -Text ($result.StdOut + "`n" + $result.StdErr)
        if ($result.ExitCode -ne 0 -or -not $result.Pass -or $result.Skip -ne 0) {
            Write-Host ("FAIL inventory target={0} phase={1} exit={2} pass={3} skip={4}" -f $targetName, $Phase, $result.ExitCode, $result.Pass, $result.Skip)
            $failure = $true
        } elseif (-not (Test-Path -LiteralPath $jsonPath)) {
            Write-Host ("FAIL inventory JSON missing: {0}" -f $jsonPath)
            $failure = $true
        } else {
            $data = [System.IO.File]::ReadAllText($jsonPath, $script:Utf8NoBom) | ConvertFrom-Json
            if ($data.current_database -ne $target.Database) {
                Write-Host ("FAIL inventory database={0}, want {1}" -f $data.current_database, $target.Database)
                $failure = $true
            }
            if (-not $data.ok) {
                Write-Host ("FAIL inventory baseline diff: {0}" -f (@($data.baseline_errors) -join '; '))
                $failure = $true
            }
        }
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
    if ($failure) { exit 1 }
    Write-Host ("PASS inventory target={0} phase={1} json={2}" -f $targetName, $Phase, $jsonPath)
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
        if ([int64]$Data.pending -ne 803) { $errors += "pending=$($Data.pending)" }
        if ($Data.max_version -ne '606_chat_message_context_task_index') { $errors += "max=$($Data.max_version)" }
        if ($Data.has_781) { $errors += 'has_781=true' }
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
        if ($Again) {
            $beforeVersions = $beforeData.ledger_versions | ConvertTo-Json -Compress
            $afterVersions = $afterData.ledger_versions | ConvertTo-Json -Compress
            if ($beforeVersions -ne $afterVersions) {
                Fail-Mp899 56 'up-again changed ledger version set'
            }
        }
        exit 0
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
}

function Invoke-Mp899Down {
    param([Parameter(Mandatory)][string]$UpgradeWorktree, [Parameter(Mandatory)][string]$EvidenceDir, [Parameter(Mandatory)][string]$TestSource, [switch]$AllowGuard)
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
        Write-Mp899Log -Name 'down-summary.json' -Text (@{
            exit_code = $down.ExitCode
            down_lines = $downLines
            down_completed = $downCompleted
            allow_guard = [bool]$AllowGuard
        } | ConvertTo-Json)
        if ($downCompleted) {
            Assert-Mp899LedgerState -Data $finalData -Phase 'final'
        } else {
            Write-Host 'DOWN_INCOMPLETE'
            if (-not $AllowGuard) { exit 60 }
        }
        exit 0
    } finally {
        Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
    }
}

function Get-Mp899FreeBytes {
    param([Parameter(Mandatory)][string]$Path)
    $root = [System.IO.Path]::GetPathRoot((Resolve-Path $Path).Path)
    $drive = New-Object System.IO.DriveInfo($root)
    return [int64]$drive.AvailableFreeSpace
}

function Get-Mp899Sha256Text {
    param([AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '')
    } finally {
        $sha.Dispose()
    }
}

function Test-Mp899ApprovalDocument {
    param($Approval, $DryRun, [string[]]$Names)
    $errors = @()
    if ($DropApprovalCommentId -and $Approval.id -ne $DropApprovalCommentId) { $errors += 'approval id' }
    if ($Approval.issue_id -ne '01a22daf-8a2f-7637-927d-69484ffd453a') { $errors += 'approval issue' }
    $allowed = @('70965e4d-2761-4e77-928a-6370061cb3ee', 'd4d46044-29c8-4b39-90fd-6204bdcd4271')
    if ($Approval.author_id -notin $allowed) { $errors += 'approval author' }
    if ([string]::IsNullOrWhiteSpace($Approval.created_at)) {
        $errors += 'approval created_at missing'
    } else {
        try {
            $created = [datetime]::Parse($Approval.created_at)
            $dry = [datetime]::Parse($DryRun.created_at)
            if ($created -le $dry) { $errors += 'approval predates dry-run' }
        } catch {
            $errors += 'approval created_at invalid'
        }
    }
    if ([string]::IsNullOrWhiteSpace($Approval.body_sha256)) {
        $errors += 'approval body_sha256 missing'
    } elseif ((Get-Mp899Sha256Text $Approval.body) -ne $Approval.body_sha256) {
        $errors += 'approval body_sha256 mismatch'
    }
    $token = 'APPROVE DROP ' + ((@($Names) | Sort-Object) -join ' ')
    $lines = @($Approval.body -split "`n" | ForEach-Object { $_.Trim() })
    if (@($lines | Where-Object { $_ -ceq $token }).Count -ne 1) { $errors += 'approval token' }
    $dryNames = @($DryRun.databases | Sort-Object)
    $wantNames = @($Names | Sort-Object)
    if (($dryNames -join ',') -ne ($wantNames -join ',')) { $errors += 'approval database set' }
    return $errors
}

function Get-Mp899CommentFromJson {
    param([Parameter(Mandatory)][string]$RawJson, [Parameter(Mandatory)][string]$CommentId)
    $parsed = $RawJson | ConvertFrom-Json
    $comments = @($parsed)
    $comment = $comments | Where-Object { $_.id -eq $CommentId } | Select-Object -First 1
    if ($null -eq $comment) { return $null }
    $body = if ($comment.content) { $comment.content } elseif ($comment.body) { $comment.body } else { '' }
    return [pscustomobject]@{
        id = $comment.id
        author_id = $comment.author_id
        created_at = $comment.created_at
        body = $body
    }
}

function Get-Mp899PlatformComment {
    param([Parameter(Mandatory)][string]$CommentId)
    $raw = (& multica issue comment list '01a22daf-8a2f-7637-927d-69484ffd453a' --compact --output json 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { Fail-Mp899 $script:ApprovalInvalidExit 'platform comment read failed' }
    $comment = Get-Mp899CommentFromJson -RawJson $raw -CommentId $CommentId
    if ($null -eq $comment) { Fail-Mp899 $script:ApprovalInvalidExit 'approval comment not found on platform' }
    return $comment
}

function Test-Mp899DropApproval {
    param([Parameter(Mandatory)][string]$CommentId, $DryRun, [string[]]$Names)
    $comment = Get-Mp899PlatformComment -CommentId $CommentId
    $approval = [pscustomobject]@{
        id = $comment.id
        issue_id = '01a22daf-8a2f-7637-927d-69484ffd453a'
        author_id = $comment.author_id
        created_at = $comment.created_at
        body = $comment.body
        body_sha256 = (Get-Mp899Sha256Text $comment.body)
    }
    $errors = Test-Mp899ApprovalDocument -Approval $approval -DryRun $DryRun -Names $Names
    if ($errors.Count -ne 0) {
        Fail-Mp899 $script:ApprovalInvalidExit ("approval rejected: " + ($errors -join '; '))
    }
    return $approval
}

function Invoke-Mp899CleanupClones {
    param([switch]$Execute, [string[]]$DatabaseNames, [switch]$NoExit)
    $admin = Get-Mp899AdminTarget
    $up = Get-Mp899Target -Which Up
    $down = Get-Mp899Target -Which Down
    Assert-Mp899EndpointMatrix -Prod (Get-Mp899ProdTarget) -Admin $admin -Up $up -Down $down
    $names = if ($DatabaseNames) { $DatabaseNames } else { @($up.Database, $down.Database) }
    foreach ($name in $names) {
        if ($name -notin @('multica_mp880', 'multica_mp880_replay')) {
            Fail-Mp899 $script:ApprovalInvalidExit "refusing unexpected database name: $name"
        }
        Write-Host ("CLEANUP_PLAN drop database {0} (loopback only)" -f $name)
    }
    $dryRunPath = Join-Path $EvidenceDir 'cleanup-dryrun.json'
    if (-not $Execute) {
        Write-Mp899Log -Name 'cleanup-dryrun.json' -Text (@{
            created_at = (Get-Date).ToUniversalTime().ToString('o')
            databases = $names
        } | ConvertTo-Json)
        if ($NoExit) { return }
        exit 0
    }
    if (-not (Test-Path -LiteralPath $dryRunPath)) {
        Fail-Mp899 $script:ApprovalInvalidExit 'cleanup dry-run record missing'
    }
    $dryRun = [System.IO.File]::ReadAllText($dryRunPath, $script:Utf8NoBom) | ConvertFrom-Json
    $script:DryRunStartedAt = [datetime]::Parse($dryRun.created_at)
    if ([Environment]::GetEnvironmentVariable('MP880_ALLOW_CLONE_DROP') -ne '1') {
        Fail-Mp899 $script:ApprovalInvalidExit 'MP880_ALLOW_CLONE_DROP=1 is required'
    }
    if (-not $DropApprovalCommentId) { Fail-Mp899 $script:ApprovalInvalidExit '-DropApprovalCommentId is required' }
    $approval = Test-Mp899DropApproval -CommentId $DropApprovalCommentId -DryRun $dryRun -Names $names
    Write-Mp899Log -Name 'cleanup-approval.json' -Text (@{
        id = $approval.id
        author_id = $approval.author_id
        created_at = $approval.created_at
        body_sha256 = $approval.body_sha256
        databases = $names
        token = ('APPROVE DROP ' + ((@($names) | Sort-Object) -join ' '))
    } | ConvertTo-Json)
    foreach ($name in $names) {
        $r = Invoke-Mp899PgTool -Tool 'dropdb.exe' -Dsn $admin.RawDsn -Purpose 'pg_admin' -Database '' -NoDatabase -ExtraArgs @('--if-exists', $name)
        if ($r.ExitCode -ne 0) { Fail-Mp899 $script:ProvisionInvalidExit "dropdb failed for $name" }
    }
    Write-Host 'CLEANUP_DONE'
    if ($NoExit) { return }
    exit 0
}

function Get-Mp899DatabaseLocaleInfo {
    param([AllowEmptyString()][string]$SchemaText)
    $result = [pscustomobject]@{ Ok = $false; Encoding = ''; Collate = ''; CType = ''; Provider = 'libc' }
    $encodingMatch = [regex]::Match($SchemaText, "ENCODING\s*=\s*'([^']+)'")
    if (-not $encodingMatch.Success) { return $result }
    $providerMatch = [regex]::Match($SchemaText, "LOCALE_PROVIDER\s*=\s*'([^']+)'")
    $icuLocaleMatch = [regex]::Match($SchemaText, "ICU_LOCALE\s*=\s*'([^']+)'")
    $localeMatch = [regex]::Match($SchemaText, "LOCALE\s*=\s*'([^']+)'")
    $collateMatch = [regex]::Match($SchemaText, "LC_COLLATE\s*=\s*'([^']+)'")
    $ctypeMatch = [regex]::Match($SchemaText, "LC_CTYPE\s*=\s*'([^']+)'")
    $result.Encoding = $encodingMatch.Groups[1].Value
    if ($providerMatch.Success) { $result.Provider = $providerMatch.Groups[1].Value }
    if ($result.Provider -eq 'icu' -and $icuLocaleMatch.Success) {
        $result.Collate = $icuLocaleMatch.Groups[1].Value
        $result.CType = $icuLocaleMatch.Groups[1].Value
    } elseif ($localeMatch.Success) {
        $result.Collate = $localeMatch.Groups[1].Value
        $result.CType = $localeMatch.Groups[1].Value
    } elseif ($collateMatch.Success -and $ctypeMatch.Success) {
        $result.Collate = $collateMatch.Groups[1].Value
        $result.CType = $ctypeMatch.Groups[1].Value
    } else {
        return $result
    }
    $result.Ok = $true
    return $result
}

function Invoke-Mp899Provision {
    param([Parameter(Mandatory)][string]$UpgradeWorktree, [Parameter(Mandatory)][string]$EvidenceDir, [switch]$NoExit, [switch]$RestoreOnlyUp, [switch]$RestoreOnlyDown)
    [void](Assert-Mp899Worktree -UpgradeWorktree $UpgradeWorktree)
    $prod = Get-Mp899ProdTarget
    $admin = Get-Mp899AdminTarget
    $up = Get-Mp899Target -Which Up
    $down = Get-Mp899Target -Which Down
    Assert-Mp899EndpointMatrix -Prod $prod -Admin $admin -Up $up -Down $down
    $bin = Get-Mp899PgBin
    $recover = -not [string]::IsNullOrWhiteSpace($RestoreFromDump)
    if ($recover -and -not (Test-Path -LiteralPath $RestoreFromDump)) {
        Fail-Mp899 $script:ProvisionInvalidExit 'restore dump not found'
    }
    if ($recover -and -not $RestoreOnlyUp -and -not $RestoreOnlyDown) {
        if ((Resolve-Mp899TargetName) -ne 'Down') { Fail-Mp899 $script:ProvisionInvalidExit 'Provision recover requires -Target Down' }
        if (-not (Test-Path -LiteralPath (Join-Path $EvidenceDir 'preflight-down-pre.json'))) {
            Fail-Mp899 $script:ProvisionInvalidExit 'Provision recover requires preflight-down-pre.json'
        }
    }
    if ($RestoreOnlyUp -and (Resolve-Mp899TargetName) -ne 'Up') {
        Fail-Mp899 $script:ProvisionInvalidExit 'Restore up requires -Target Up'
    }
    if ($RestoreOnlyDown -and (Resolve-Mp899TargetName) -ne 'Down') {
        Fail-Mp899 $script:ProvisionInvalidExit 'Restore down requires -Target Down'
    }
    $dump = if ($recover) { (Resolve-Path $RestoreFromDump).Path } else { Join-Path $EvidenceDir 'prod.dump' }
    $toc = Join-Path $EvidenceDir 'prod.toc'
    $schema = Join-Path $EvidenceDir 'prod.schema.sql'
    $provenance = Join-Path $EvidenceDir 'clone-provenance.json'
    if (-not $recover) {
        if ((Get-Mp899FreeBytes $EvidenceDir) -lt 2GB) { Fail-Mp899 $script:ProvisionInvalidExit 'free space below 2GB before dump' }
        $r = Invoke-Mp899PgTool -Tool 'pg_dump.exe' -Dsn $prod.RawDsn -Purpose 'pg_dump' -Database $prod.Database `
            -ExtraArgs @('--format=custom', '--no-owner', '--no-privileges', '--file', $dump)
        if ($r.ExitCode -ne 0) { Fail-Mp899 $script:ProvisionInvalidExit 'pg_dump failed' }
        $tocResult = Invoke-Mp899Child -Exe (Join-Path $bin 'pg_restore.exe') -ArgList @('--list', $dump) -TimeoutMs 600000
        if ($tocResult.ExitCode -ne 0) { Fail-Mp899 $script:ProvisionInvalidExit 'pg_restore --list failed' }
        if ((Get-Item -LiteralPath $dump).Length -le 0 -or $tocResult.StdOut -notmatch 'schema_migrations') {
            Fail-Mp899 $script:ProvisionInvalidExit 'dump empty or TOC missing schema_migrations'
        }
        Write-Mp899Utf8File -Path $toc -Text $tocResult.StdOut
        $schemaResult = Invoke-Mp899PgTool -Tool 'pg_dump.exe' -Dsn $prod.RawDsn -Purpose 'pg_dump' -Database $prod.Database `
            -ExtraArgs @('--create', '--schema-only', '--format=plain', '--file', $schema)
        if ($schemaResult.ExitCode -ne 0) { Fail-Mp899 $script:ProvisionInvalidExit 'schema dump failed' }
        $schemaText = [System.IO.File]::ReadAllText($schema, $script:Utf8NoBom)
        $localeInfo = Get-Mp899DatabaseLocaleInfo -SchemaText $schemaText
        if (-not $localeInfo.Ok) { Fail-Mp899 $script:ProvisionInvalidExit 'cannot parse CREATE DATABASE locale/encoding' }
        $encoding, $collate, $ctype, $localeProvider = $localeInfo.Encoding, $localeInfo.Collate, $localeInfo.CType, $localeInfo.Provider
    } else {
        if (-not (Test-Path -LiteralPath $provenance)) { Fail-Mp899 $script:ProvisionInvalidExit 'recover requires clone-provenance.json' }
        $p = [System.IO.File]::ReadAllText($provenance, $script:Utf8NoBom) | ConvertFrom-Json
        $encoding, $collate, $ctype = $p.encoding, $p.lc_collate, $p.lc_ctype
        $localeProvider = if ($p.locale_provider) { $p.locale_provider } else { 'libc' }
    }
    $dumpItem = Get-Item -LiteralPath $dump
    $dumpHash = (Get-FileHash -LiteralPath $dump -Algorithm SHA256).Hash
    $size = $dumpItem.Length
    if ($recover -and $p.dump_sha256 -ne $dumpHash) {
        Fail-Mp899 $script:ProvisionInvalidExit 'recover dump SHA256 mismatch'
    }
    $requiredBytes = [int64][Math]::Max([double](8 * $size), [double](4 * $size + 2GB))
    if ((Get-Mp899FreeBytes $EvidenceDir) -lt $requiredBytes) {
        Fail-Mp899 $script:ProvisionInvalidExit 'free space below max(8*dump, 4*dump+2GB)'
    }
    $versionResult = Invoke-Mp899Child -Exe (Join-Path $bin 'pg_dump.exe') -ArgList @('--version') -TimeoutMs 30000
    $pgVersion = if ($versionResult.ExitCode -eq 0) { $versionResult.StdOut.Trim() } else { 'unknown' }
    Write-Mp899Log -Name 'toolchain.json' -Text (@{
        pg_bin = $bin
        pg_dump_version = $pgVersion
        pgsslmode = $prod.SslMode
        root_cert = if ($ProdSslRootCert) { 'provided' } else { 'none' }
    } | ConvertTo-Json)
    if (-not $recover) {
        Write-Mp899Log -Name 'pg-dump.json' -Text (@{
            dump = $dump
            bytes = $size
            sha256 = $dumpHash
            toc = $toc
            sslmode = $prod.SslMode
        } | ConvertTo-Json)
        Write-Mp899Log -Name 'clone-provenance.json' -Text (@{
            dump = $dump
            dump_sha256 = $dumpHash
            up = $up.Database
            down = $down.Database
            endpoint = $up.Endpoint
            encoding = $encoding
            lc_collate = $collate
            lc_ctype = $ctype
            locale_provider = $localeProvider
        } | ConvertTo-Json)
    } else {
        $recoverTargetName = if ($RestoreOnlyUp) { $up.Database } elseif ($RestoreOnlyDown) { $down.Database } else { $down.Database }
        $recoverEndpoint = if ($RestoreOnlyUp) { $up.Endpoint } elseif ($RestoreOnlyDown) { $down.Endpoint } else { $down.Endpoint }
        Write-Mp899Log -Name 'recover-provenance.json' -Text (@{
            dump = $dump
            dump_sha256 = $dumpHash
            source_provenance = $provenance
            target = $recoverTargetName
            endpoint = $recoverEndpoint
        } | ConvertTo-Json)
    }
    $createNames = if ($RestoreOnlyUp) { @($up.Database) } elseif ($RestoreOnlyDown) { @($down.Database) } elseif ($recover) { @($down.Database) } else { @($up.Database, $down.Database) }
    foreach ($name in $createNames) {
        $sql = "SELECT 1 FROM pg_database WHERE datname='$name'"
        $exists = Invoke-Mp899PgTool -Tool 'psql.exe' -Dsn $admin.RawDsn -Purpose 'pg_admin' -Database 'postgres' -ExtraArgs @('-tAc', $sql)
        if ($exists.ExitCode -ne 0) { Fail-Mp899 $script:ProvisionInvalidExit "database existence check failed for $name" }
        if (($exists.StdOut.Trim() -eq '1')) {
            if (-not $recover) { Fail-Mp899 $script:ProvisionInvalidExit "$name already exists; drop requires approval" }
            Invoke-Mp899CleanupClones -DatabaseNames @($name) -NoExit | Out-Null
            Fail-Mp899 22 "CLEANUP_REQUIRED: run -Mode CleanupClones -ExecuteCleanup -CleanupDatabaseNames $name -DropApprovalCommentId <id>, then rerun the same mode (Recover/Restore)"
        }
        $createArgs = if ($localeProvider -eq 'icu') {
            @('-T', 'template0', '-E', $encoding, '--locale-provider=icu', '--icu-locale', $collate, $name)
        } else {
            @('-T', 'template0', '-E', $encoding, '--lc-collate', $collate, '--lc-ctype', $ctype, $name)
        }
        $create = Invoke-Mp899PgTool -Tool 'createdb.exe' -Dsn $admin.RawDsn -Purpose 'pg_admin' -Database '' -NoDatabase `
            -ExtraArgs $createArgs
        if ($create.ExitCode -ne 0) { Fail-Mp899 $script:ProvisionInvalidExit "createdb failed for $name" }
    }
    $restoreTargets = if ($RestoreOnlyUp) { @($up) } elseif ($RestoreOnlyDown) { @($down) } elseif ($recover) { @($down) } else { @($up, $down) }
    foreach ($target in $restoreTargets) {
        $restore = Invoke-Mp899PgTool -Tool 'pg_restore.exe' -Dsn $target.RawDsn -Purpose 'pg_restore' -Database $target.Database `
            -ExtraArgs @('--no-owner', '--no-privileges', '--single-transaction', '--exit-on-error', $dump)
        if ($restore.ExitCode -ne 0) { Fail-Mp899 $script:ProvisionInvalidExit "pg_restore failed for $($target.Database)" }
    }
    Write-Mp899Log -Name 'clone-retained.json' -Text (@{
        clone_retained = $true
        up = if ($RestoreOnlyDown) { $null } else { $up.Database }
        down = if ($RestoreOnlyUp) { $null } else { $down.Database }
    } | ConvertTo-Json)
    Write-Host 'PROVISION_OK'
    if ($NoExit) { return }
    exit 0
}

if ($Mode -ne 'StaticSelfTest') {
    if (-not $NoGoGate) {
        if (-not $UpgradeWorktree) { Fail-Mp899 2 '-UpgradeWorktree is required' }
        if (-not (Test-Path -LiteralPath $UpgradeWorktree)) { Fail-Mp899 3 "upgrade worktree not found: $UpgradeWorktree" }
    }
    if (-not $EvidenceDir) { $EvidenceDir = New-Mp899EvidenceDir }
    if (-not $ProdSslRootCert) {
        $ProdSslRootCert = [Environment]::GetEnvironmentVariable('MP880_PROD_SSLROOTCERT')
    }
    $artifactModes = @('Preflight', 'Snapshot', 'Inventory', 'Verify', 'Test', 'Provision', 'Recover', 'Restore', 'Up', 'UpAgain', 'Down', 'NegativeGate')
    if (-not $NoGoGate -and $Mode -in $artifactModes -and -not $ArtifactSha) {
        Fail-Mp899 2 '-ArtifactSha is required for DB execution modes'
    }
    if ($Mode -eq 'CleanupClones' -and $ExecuteCleanup -and -not $NoGoGate -and -not $ArtifactSha) {
        Fail-Mp899 2 '-ArtifactSha is required for CleanupClones execution'
    }
    $devIdentity = Get-Mp899DevIdentity
    Write-Mp899Log -Name 'dev-identity.json' -Text ($devIdentity | ConvertTo-Json -Depth 3)
    if ($ArtifactSha) {
        $artifactFile = if ($ArtifactPath) { $ArtifactPath } else { $PSCommandPath }
        Assert-Mp899Artifact -Sha $ArtifactSha -Path $artifactFile
    }
    Assert-Mp899NoPgEnv
}

switch ($Mode) {
    'StaticSelfTest' { Invoke-Mp899StaticSelfTest }
    'GateOnly' {
        $gateTargetName = Resolve-Mp899TargetName -AllowBoth
        $gateTargets = @()
        if ($gateTargetName -eq 'Both') {
            $upRaw = [Environment]::GetEnvironmentVariable('MP880_TEST_DATABASE_URL')
            $downRaw = [Environment]::GetEnvironmentVariable('MP880_DOWN_DATABASE_URL')
            if ([string]::IsNullOrWhiteSpace($upRaw) -or [string]::IsNullOrWhiteSpace($downRaw)) {
                Fail-Mp899 $script:DsnEmptyExit 'both target DSNs are required for -Target Both'
            }
            $upInfo = Test-Mp899ScratchDsn $upRaw
            $downInfo = Test-Mp899ScratchDsn $downRaw
            if (-not $upInfo.Ok) { Fail-Mp899 $script:DsnInvalidExit "up DSN invalid: $($upInfo.Reason)" }
            if (-not $downInfo.Ok) { Fail-Mp899 $script:DsnInvalidExit "down DSN invalid: $($downInfo.Reason)" }
            if ($upInfo.Database -eq $downInfo.Database) {
                Fail-Mp899 40 'up and down DSNs point at the same database'
            }
            $gateTargets += Get-Mp899Target -Which Up
            $gateTargets += Get-Mp899Target -Which Down
        } else {
            $gateTargets += Get-Mp899Target -Which $gateTargetName
        }
        foreach ($gateTarget in $gateTargets) {
            Write-Host ("GATE_OK target={0} host={1} port={2} database={3} sslmode={4} dsn={5}" -f $gateTarget.Which, $gateTarget.Host, $gateTarget.Port, $gateTarget.Database, $gateTarget.SslMode, $gateTarget.RedactedDsn)
        }
        if ($NoGoGate) { exit 0 }
        $harness = Install-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
        try {
            foreach ($gateTarget in $gateTargets) {
                $result = Invoke-Mp899GoTestJson -UpgradeWorktree $UpgradeWorktree -TestName 'TestMP899CloneDSN' `
                    -EnvMap @{
                        'MP880_CLONE_OK' = '1'
                        'MP880_TEST_DATABASE_URL' = $gateTarget.RawDsn
                        'PGOPTIONS' = $null
                        'PGSERVICE' = $null
                        'PGSERVICEFILE' = $null
                    }
                if ($result.ExitCode -ne 0 -or -not $result.Pass -or $result.Skip -ne 0) {
                    Fail-Mp899 $script:GoGateExit "Go DSN gate failed for $($gateTarget.Which)"
                }
            }
            Write-Host 'GO_GATE_OK'
        } finally {
            Remove-Mp899TestHarness -UpgradeWorktree $UpgradeWorktree
        }
        exit 0
    }
    'NegativeGate' {
        Invoke-Mp899NegativeGate -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -TestSource $TestSource -MonitorSource $MonitorSource
    }
    'Preflight' { Invoke-Mp899Preflight -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase $Phase -BaselineJson $BaselineJson }
    'Snapshot' { Invoke-Mp899Snapshot -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase $Phase -BaselineJson $BaselineJson }
    'Inventory' { Invoke-Mp899Inventory -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase $Phase }
    'Verify' {
        $verifyTarget = Resolve-Mp899TargetName
        if ($verifyTarget -ne 'Up') { Fail-Mp899 2 'Verify supports Up only' }
        Invoke-Mp899Preflight -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase 'post' -BaselineJson $BaselineJson
    }
    'Provision' {
        if (-not [string]::IsNullOrWhiteSpace($RestoreFromDump)) { Fail-Mp899 $script:ProvisionInvalidExit 'Provision does not accept -RestoreFromDump; use -Mode Recover' }
        Invoke-Mp899Provision -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir
    }
    'Recover' {
        if ([string]::IsNullOrWhiteSpace($RestoreFromDump)) { Fail-Mp899 $script:ProvisionInvalidExit 'Recover requires -RestoreFromDump' }
        if (-not (Test-Path -LiteralPath $RestoreFromDump)) { Fail-Mp899 $script:ProvisionInvalidExit 'restore dump not found' }
        $recoverTarget = Resolve-Mp899TargetName
        if ($recoverTarget -ne 'Down') { Fail-Mp899 2 'Recover requires -Target Down' }
        $baseline = Join-Path $EvidenceDir 'preflight-down-pre.json'
        if (-not (Test-Path -LiteralPath $baseline)) { Fail-Mp899 $script:ProvisionInvalidExit 'Recover requires preflight-down-pre.json' }
        Invoke-Mp899Provision -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -NoExit
        Invoke-Mp899Preflight -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Phase 'pre' -BaselineJson $baseline -ResultName 'preflight-down-recover.json'
    }
    'Restore' {
        $restoreTarget = Resolve-Mp899TargetName
        if ([string]::IsNullOrWhiteSpace($RestoreFromDump)) { Fail-Mp899 $script:ProvisionInvalidExit 'Restore requires -RestoreFromDump' }
        if (-not (Test-Path -LiteralPath $RestoreFromDump)) { Fail-Mp899 $script:ProvisionInvalidExit 'restore dump not found' }
        if ($restoreTarget -eq 'Up') {
            Invoke-Mp899Provision -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -RestoreOnlyUp
        } else {
            Invoke-Mp899Provision -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -RestoreOnlyDown
        }
    }
    'CleanupClones' { Invoke-Mp899CleanupClones -Execute:$ExecuteCleanup -DatabaseNames $CleanupDatabaseNames }
    'Test' { Invoke-Mp899TestList -UpgradeWorktree $UpgradeWorktree -TestSource $TestSource -EvidenceDir $EvidenceDir }
    'Up' { Invoke-Mp899Up -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Stage 'up-primary' }
    'UpAgain' { Invoke-Mp899Up -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -Stage 'up-again-primary' -Again }
    'Down' { Invoke-Mp899Down -UpgradeWorktree $UpgradeWorktree -EvidenceDir $EvidenceDir -TestSource $TestSource -AllowGuard:$AllowGuard }
}
