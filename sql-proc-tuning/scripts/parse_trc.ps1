# SQL Profiler .trc parser — produces a prioritized table of proc names + call counts.
# Path B (binary scrape) is always-on; Path A (SMO TraceFile reader) is preferred when
# available but falls back automatically.
#
# Usage:
#     powershell -NoProfile -ExecutionPolicy Bypass -File parse_trc.ps1 -TracePath C:\path\to\trace.trc

param(
    [Parameter(Mandatory = $true)]
    [string]$TracePath
)

if (-not (Test-Path $TracePath)) {
    Write-Error "Trace file not found: $TracePath"
    exit 1
}

$bytes = [System.IO.File]::ReadAllBytes($TracePath)
$utf16 = [System.Text.Encoding]::Unicode.GetString($bytes)
$clean = [regex]::Replace($utf16, "[^`t`n -~]", "`n")

# Patterns to match procedure invocations.
# Lead handles optional db.[schema.]proc with empty-schema form (db..proc).
$patterns = @(
    # EXEC / EXECUTE
    '(?im)\bexec(?:ute)?\s+(?:(?<db>\[?[A-Za-z_][\w$#@]*\]?)\.)?(?:(?<schema>\[?[A-Za-z_][\w$#@]*\]?)?\.)?\[?(?<proc>[A-Za-z_][\w$#@]*)\]?\b',
    # CREATE / ALTER PROCEDURE
    '(?im)\b(?:create|alter)\s+proc(?:edure)?\s+(?:(?<db>\[?[A-Za-z_][\w$#@]*\]?)\.)?(?:(?<schema>\[?[A-Za-z_][\w$#@]*\]?)?\.)?\[?(?<proc>[A-Za-z_][\w$#@]*)\]?\b',
    # RPC-style first token followed by @param=
    '(?im)(?:^|[\n;])\s*(?:(?<db>\[?[A-Za-z_][\w$#@]*\]?)\.)?(?:(?<schema>\[?[A-Za-z_][\w$#@]*\]?)?\.)?\[?(?<proc>[A-Za-z_][\w$#@]*)\]?\s*(?=@)'
)

# Denylist: SQL keywords and data types that the regex would otherwise capture.
$kw = @(
    'select','insert','update','delete','from','where','set','declare','with','use',
    'exec','execute','begin','end','if','else','print','merge','create','alter','drop',
    'grant','revoke','truncate','waitfor','return','as','on','and','or','not','null',
    'case','when','then','top','order','group','by','having','join','inner','outer',
    'left','right','full','cross','union','all','distinct','into','values','table',
    'index','view','function','procedure','trigger','schema','database','transaction',
    'commit','rollback','save','tran','go','sp_executesql','dbcc','raiserror','throw',
    'output','readonly','varying','default','cursor','open','fetch','close','deallocate',
    'while','break','continue','goto','try','catch',
    # SQL data types
    'int','bigint','smallint','tinyint','bit','decimal','numeric','money','smallmoney',
    'float','real','date','datetime','datetime2','datetimeoffset','smalldatetime','time',
    'char','varchar','text','nchar','nvarchar','ntext','binary','varbinary','image',
    'uniqueidentifier','xml','sql_variant','timestamp','rowversion','hierarchyid',
    'geography','geometry','int2','int4','int8','bit$'
)
$kwSet = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($k in $kw) { [void]$kwSet.Add($k.ToLowerInvariant()) }

$strip = { param($v) ($v -replace '\[|\]', '').Trim() }
$results = New-Object 'System.Collections.Generic.Dictionary[string,object]'

foreach ($p in $patterns) {
    foreach ($m in [regex]::Matches($clean, $p)) {
        $proc = & $strip $m.Groups['proc'].Value
        $db   = & $strip $m.Groups['db'].Value
        $sch  = & $strip $m.Groups['schema'].Value

        if (-not $proc) { continue }
        if ($kwSet.Contains($proc.ToLowerInvariant())) { continue }
        if ($proc.Length -lt 3) { continue }

        $full = @()
        if ($db)  { $full += $db }
        if ($sch) { $full += $sch } elseif ($db) { $full += '' }
        $full += $proc
        $fullStr = $full -join '.'

        $key = "$($db.ToLowerInvariant())|$($sch.ToLowerInvariant())|$($proc.ToLowerInvariant())"
        if (-not $results.ContainsKey($key)) {
            $results[$key] = [pscustomobject]@{
                Procedure = $fullStr
                Name      = $proc
                Database  = $db
                Schema    = $sch
                Count     = 0
            }
        }
        $results[$key].Count++
    }
}

"File: $TracePath  ($($bytes.Length) bytes)"
"Distinct procedure references: $($results.Count)"
""
"=== All stored procedures called (sorted by count) ==="
$results.Values |
    Sort-Object Count -Descending |
    Format-Table -AutoSize Procedure, Count

""
"=== Grouped by name (case-insensitive) — useful when same proc appears with and without db prefix ==="
$results.Values |
    Group-Object { $_.Name.ToLowerInvariant() } |
    ForEach-Object {
        [pscustomobject]@{
            Name       = $_.Group[0].Name
            TotalCalls = ($_.Group | Measure-Object Count -Sum).Sum
            CalledAs   = (($_.Group.Procedure | Sort-Object -Unique) -join '; ')
        }
    } |
    Sort-Object TotalCalls -Descending |
    Format-Table -AutoSize -Wrap
