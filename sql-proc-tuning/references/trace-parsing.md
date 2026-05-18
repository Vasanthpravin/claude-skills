# Parsing a SQL Server Profiler `.trc` file

A `.trc` file is a binary capture from SQL Profiler / SQL Trace. The TextData column (which contains the SQL text) is stored as UTF-16LE inside the binary stream. There are two viable extraction paths.

## Path A — SMO `TraceFile` reader (when available)

The canonical reader is `Microsoft.SqlServer.Management.Trace.TraceFile` from the SQL Server SMO assembly. It needs `Microsoft.SqlServer.ConnectionInfoExtended.dll` plus dependencies. If SSMS is installed on the box, the DLLs live under:

```
C:\Program Files\Microsoft SQL Server Management Studio NN\Release\Common7\IDE\
```

PowerShell loader:

```powershell
[void][System.Reflection.Assembly]::LoadFrom('C:\Program Files\Microsoft SQL Server Management Studio 21\Release\Common7\IDE\Microsoft.SqlServer.ConnectionInfo.dll')
[void][System.Reflection.Assembly]::LoadFrom('C:\Program Files\Microsoft SQL Server Management Studio 21\Release\Common7\IDE\Microsoft.SqlServer.ConnectionInfoExtended.dll')

$tf = New-Object Microsoft.SqlServer.Management.Trace.TraceFile
$tf.InitializeAsReader('C:\path\to\trace.trc')
while ($tf.Read()) {
    $tf.GetValue($tf.GetOrdinal('TextData'))
}
```

This is the right path when it works — clean per-event columns including `EventClass`, `SPID`, `Duration`, `ObjectName`.

**Failure modes:** missing native dependency, version mismatch, missing assemblies on a non-SSMS box. If `InitializeAsReader` throws, fall back to Path B.

## Path B — Binary scrape with UTF-16LE decode (always works)

Read the whole file as bytes, decode it as UTF-16LE, replace non-printable runs with newlines, then regex-match for proc invocations. This is a "strings"-style scan and is robust against version drift.

```powershell
$bytes = [System.IO.File]::ReadAllBytes($TracePath)
$utf16 = [System.Text.Encoding]::Unicode.GetString($bytes)
$clean = [regex]::Replace($utf16, "[^`t`n -~]", "`n")
```

Then match for procedure invocations using these patterns:

| Pattern | What it catches |
|---|---|
| `\bexec(?:ute)?\s+(?:db\.)?(?:schema\.)?proc` | Direct `EXEC dbo.usp_Foo` |
| `\b(?:create\|alter)\s+proc(?:edure)?\s+proc` | DDL captured in trace |
| `^\s*db\.\.proc\s+@param` | RPC-style call with empty schema in three-part name |

## Filtering false positives

The pattern catches three classes of false positives — exclude them:

1. **SQL keywords / reserved words** — `select`, `from`, `where`, `exec`, `begin`, etc.
2. **SQL data types** — `int`, `bigint`, `bit`, `varchar`, `datetime`, `nvarchar`, `decimal`, etc. These appear inside `sp_executesql` parameter declarations like `@p1 int, @p2 datetime`.
3. **Database names captured as "leading proc"** — for three-part names like `HCN_CONTENT..usp_X`, the regex initially captures `HCN_CONTENT` as the "proc". Fix by handling the empty-schema `db..proc` form in the regex.

A maintained denylist of keywords + types lives in `scripts/parse_trc.ps1`.

## Counting calls

For each match, increment a per-proc counter. Output a sorted descending table:

```
Procedure                                 Calls
HCN_CONTENT..USP_CM_HCN_CONTENT_OPTIONS_GET   85
usp_CM_Resource_Get                            57
usp_CM_Option_Get                              48
...
```

This count is **textual occurrences in the trace stream**, not strict event counts. A proc called inside `sp_executesql` will count, and a proc whose name appears in a comment would too. For exact counts, recommend the canonical query (which requires SQL Server connectivity):

```sql
SELECT
    ObjectName,
    COUNT(*) AS Calls
FROM ::fn_trace_gettable('C:\path\to\trace.trc', default)
WHERE EventClass IN (10, 11, 42, 43)  -- RPC:Completed, RPC:Starting, SP:Starting, SP:Completed
GROUP BY ObjectName
ORDER BY Calls DESC;
```

## Cross-database references

When matches show three-part names (`OTHERDB..usp_Foo`), the proc lives in a different database. The source folder probably doesn't contain it. Note these in the prioritized list with a flag — they need their own source folder for the optimization pass.

## See the ready-to-run script

`scripts/parse_trc.ps1` in this skill — pass `-TracePath` and it prints the prioritized table.
