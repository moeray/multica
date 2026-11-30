$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Web

function Normalize-Mp880Host {
    param([Parameter(Mandatory)][string]$HostText)

    $value = $HostText.Trim()
    if ($value.StartsWith('[') -and $value.EndsWith(']')) {
        $value = $value.Substring(1, $value.Length - 2)
    }

    $ip = $null
    if ([System.Net.IPAddress]::TryParse($value, [ref]$ip)) {
        return $ip.ToString()
    }

    return $value.ToLowerInvariant()
}

function Test-Mp880ScratchDsn {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Raw)

    $result = [pscustomobject]@{
        Ok             = $false
        Reason         = ''
        Host           = ''
        Database       = ''
        SslMode        = ''
        ConnectTimeout = ''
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

    $queryText = $u.Query
    if ($queryText.StartsWith('?')) {
        $queryText = $queryText.Substring(1)
    }
    $query = [System.Web.HttpUtility]::ParseQueryString($queryText)

    $allowed = @('sslmode', 'connect_timeout')
    foreach ($key in $query.AllKeys) {
        if ($null -eq $key) {
            continue
        }
        if ($key -notin $allowed) {
            $result.Reason = "query-key:$key"
            return $result
        }
        if ($query.GetValues($key).Count -gt 1) {
            $result.Reason = "duplicate-query-key:$key"
            return $result
        }
    }

    $sslmodeValues = @($query.GetValues('sslmode') | Where-Object { $null -ne $_ })
    if ($sslmodeValues.Count -eq 0) {
        $result.Reason = 'sslmode-required'
        return $result
    }
    $sslmode = $sslmodeValues[0]
    if ($sslmode -notin @('disable', 'require', 'verify-ca', 'verify-full')) {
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

    $hostValue = Normalize-Mp880Host $u.Host
    if ($hostValue -notin @('localhost', '127.0.0.1', '::1')) {
        $result.Reason = "host:$hostValue"
        return $result
    }

    $database = [uri]::UnescapeDataString($u.AbsolutePath).TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($database) -or $database.Contains('/') -or $database -in @('.', '..')) {
        $result.Reason = "database:$database"
        return $result
    }
    if ($database -notmatch '_mp880(_replay)?$') {
        $result.Reason = "database-suffix:$database"
        return $result
    }

    $result.Ok = $true
    $result.Host = $hostValue
    $result.Database = $database
    $result.SslMode = $sslmode
    return $result
}

if ($MyInvocation.InvocationName -ne '.') {
$accept = @(
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=disable&connect_timeout=2',
    'postgresql://mp880:mp880@localhost:5432/multica_mp880_replay?sslmode=require',
    'postgres://mp880:mp880@[::1]:5432/mp880_mp880?sslmode=verify-full',
    'postgres://mp880:mp880@[0000:0000:0000:0000:0000:0000:0000:0001]:5432/mp880_mp880?sslmode=disable'
)

$reject = @(
    '',
    'not-a-dsn',
    'mysql://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=disable',
    'postgres:///mp880_mp880?host=127.0.0.1',
    'postgres://127.0.0.1,prod:5432/mp880_mp880?sslmode=disable',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?host=prod.example.com',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?hostaddr=10.0.0.1',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?port=5433',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?dbname=prod',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?database=prod',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?service=prod',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?options=-csearch_path%3Dprod',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?h%6Fst=prod',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=disable&sslmode=require',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=disable#frag',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=prefer',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=allow',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880?sslmode=disable',
    'postgres://mp880:mp880@127.0.0.1:1/mp880?sslmode=disable&connect_timeout=2',
    'postgres://mp880:mp880@10.0.0.1:5432/mp880_mp880?sslmode=disable',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=disable&connect_timeout=0',
    'postgres://mp880:mp880@127.0.0.1:5432/mp880_mp880?sslmode=disable&connect_timeout=61'
)

$failures = 0
foreach ($dsn in $accept) {
    $r = Test-Mp880ScratchDsn -Raw $dsn
    if ($r.Ok) {
        Write-Host ("PASS accept host={0} db={1} sslmode={2}" -f $r.Host, $r.Database, $r.SslMode)
    } else {
        $failures++
        Write-Host ("FAIL accept reason={0} raw={1}" -f $r.Reason, $dsn)
    }
}

foreach ($dsn in $reject) {
    $r = Test-Mp880ScratchDsn -Raw $dsn
    if (-not $r.Ok) {
        Write-Host ("PASS reject reason={0}" -f $r.Reason)
    } else {
        $failures++
        Write-Host ("FAIL reject raw={0}" -f $dsn)
    }
}

Write-Host ("SUMMARY accept={0} reject={1} failures={2}" -f $accept.Count, $reject.Count, $failures)
if ($failures -ne 0) {
    exit 1
}
exit 0
}
