---
name: sql-proc-tuning
description: Performance-tune SQL Server stored procedures from a folder of .sql files, with strict output-preserving safety rules. Use this skill whenever the user asks to tune, optimize, or improve performance of stored procedures, asks for index recommendations grounded in proc predicates, points at a folder of .sql files and says "make these faster" / "review for performance" / "performance audit", or hands over a SQL Profiler .trc file and wants to know which procs to focus on. Also triggers on phrases like "optimize without breaking", "performance pass on these SPs", "what indexes should we add", "missing index report", or "tune the database". Produces optimized proc files, a per-table index recommendation report, idempotent CREATE INDEX scripts wrapped in DROP IF EXISTS, and a duplicate-overlap check against sys.indexes — all preserving exact output (columns, order, row order, error semantics).
---

# SQL Server Stored Procedure Performance Tuning

This skill executes a four-artifact workflow against a folder of `.sql` stored procedure files:

1. **Optimized procs** — rewrites of source files with only mechanically safe changes that preserve exact output. Each file gets a change-log header.
2. **Index recommendations report** (`_INDEX_RECOMMENDATIONS.md`) — per-table suggested indexes, grounded in the actual `WHERE` / `JOIN` / `ORDER BY` predicates in the procs, with priority labels tied to call frequency.
3. **Idempotent CREATE INDEX script** (`index_scripts.txt`) — every CREATE wrapped with `DROP INDEX IF EXISTS` so it's safe to re-run.
4. **Duplicate-overlap check script** (`index_dupe_check.txt`) — compares proposed indexes against the existing `sys.indexes` catalog to spot redundant CREATEs.

The output folder is configurable; default is `<source folder>/_optimized/`.

## When to invoke

Look for cues like:
- "Optimize / tune / performance-review these stored procedures"
- "What indexes should we add for these procs"
- A folder path containing many `.sql` files mentioned with a performance ask
- A `.trc` (SQL Profiler trace) file mentioned alongside proc tuning — use it to prioritize procs by call frequency
- "Don't break anything" / "without changing behavior" / "preserve output" — strong fit for this skill's strict rules

If the user only wants a syntax review or refactor-for-readability (no performance angle), this is not the right skill.

## Inputs

| Required | What | Format |
|---|---|---|
| Yes | Source folder | Directory containing `.sql` files, one proc per file |
| No | Target proc list | If the user names specific procs, optimize only those |
| No | SQL Profiler trace | `.trc` binary file — extracts proc names + call frequency |
| No | Output folder | Defaults to `<source>/_optimized/`; user can override |

## Outputs (always all four, written to the output folder)

```
<output>/
├── <each_optimized_proc>.sql         (one per input file, same filename)
├── _INDEX_RECOMMENDATIONS.md          (per-table reasoning + priority)
├── index_scripts.txt                  (DROP IF EXISTS + CREATE INDEX)
└── index_dupe_check.txt               (sys.indexes overlap check)
```

If the work spans multiple databases (e.g., an app DB and a reference DB referenced via three-part names like `OTHERDB..usp_xxx`), split the index_scripts.txt and the recommendations into per-DB sections separated by `USE <database>; GO`.

## Workflow

### Step 1 — Triage the input

Read the source folder. If the user provided a `.trc` file, parse it first (see `references/trace-parsing.md`) to get a prioritized proc list with call counts. Without a trace, prioritize by file size (large procs likely have more optimization surface) but treat every file as equal-priority by default.

If procs in the trace reference a different database (three-part names like `HCN_CONTENT..usp_X`), they are likely **not** in the same folder — flag missing procs in the final report instead of silently dropping them.

### Step 2 — Optimize each proc

For each `.sql` file:

1. Read the file.
2. Match against the **Safe Rewrite Catalog** below — apply only changes whose pattern matches exactly.
3. Write the optimized version to the output folder with the **same filename**.
4. Prepend a change-log header (see below) listing what changed, or marking it as reviewed-but-unchanged.
5. Preserve CRLF line endings and any UTF-16 LE / UTF-8 BOM from the source.

### Step 3 — Extract predicates and build the index report

After all procs are written, re-read each one and extract:
- Tables touched (skip system tables, skip cross-database references like `HCN_CONTENT.dbo.X`, skip UDF/table-var references)
- Equality / inequality / range / `LIKE` / `IN` predicates per `WHERE` clause
- `JOIN` columns on both sides
- `ORDER BY` columns
- Columns selected from each table (for `INCLUDE` consideration)

Then group by table and propose indexes using the rules in `references/index-recommendations.md`. Cap at 3–4 indexes per table — focus on highest-leverage shapes.

### Step 4 — Generate idempotent index scripts

Wrap every proposed `CREATE NONCLUSTERED INDEX` with a preceding:

```sql
DROP INDEX IF EXISTS IX_<name> ON dbo.<Table>;
GO
```

`DROP INDEX IF EXISTS` requires SQL Server 2016+. Include a portable `IF EXISTS (SELECT 1 FROM sys.indexes …)` fallback in a comment block at the bottom of the file.

Include `WITH (ONLINE = ON)` on every CREATE for Enterprise Edition; document that Standard Edition users should strip the clause.

### Step 5 — Generate the duplicate-overlap check

Produce `index_dupe_check.txt` — a SQL script that, when run against the target DB, returns four result sets:

1. Every existing index on the target tables (key + include cols + filter).
2. The proposed indexes side-by-side as a reference catalog.
3. **The actionable overlap report** — every existing index whose **lead key column matches** a proposed lead column.
4. SQL Server's own `sys.dm_db_missing_index_*` suggestions for those tables (corroboration).

See `references/output-templates.md` for the exact SQL template.

## Safety rules — DO NOT VIOLATE

These would change observable behavior and break callers:

- **No `WITH (NOLOCK)`** or other isolation hint additions — changes read consistency.
- **No column-list changes** — don't add, remove, reorder, rename, or recase columns in any `SELECT`. Callers may read by ordinal.
- **No `SELECT *` expansion** — even though it would enable covering indexes, expanding it locks the column set against future schema changes.
- **No `ORDER BY` additions or removals.** Don't change `ASC`/`DESC`.
- **No parameter changes** — name, type, default value, order.
- **No `@PROC_ACTION` branch additions or removals.**
- **No `DROP PROCEDURE` / `CREATE PROCEDURE` boilerplate changes.**
- **No `OPTION (RECOMPILE)`** sprinkled blanket-style — only on a specific dynamic-SQL branch with confirmed parameter-sniffing pain.
- **No `WITH(NOLOCK)` removal** when already present in source — those are deliberate.
- **No CTE structure changes** if the CTE is referenced more than once.
- **No `LTRIM`/`RTRIM`/`ISNULL` removal** even if "redundant" — they're intentional in this codebase.
- **No dynamic-SQL ↔ static-SQL conversion** except the one specific UDF case in the rewrite catalog.
- **No `EXEC` casing changes** (`sp_executesql` vs `sp_ExecuteSql`).
- **No "fix" of latent logic bugs** — operator-precedence issues, missing parens, `UNION` that should be `UNION ALL` — leave them alone and flag for human review. Callers may depend on the existing behavior.
- **When unsure whether a rewrite preserves output, leave the original code unchanged.**

## Safe Rewrite Catalog

Apply each pattern only when it matches exactly. If in doubt, skip.

### R1. Correlated `(SELECT TOP(1) col FROM …)` in SELECT list → `OUTER APPLY`

The correlated scalar subquery returns one value per outer row. Rewriting as `OUTER APPLY` produces the same value and often a better plan (the optimizer can push the inner once per outer row context).

**Before:**
```sql
SELECT P.*, (SELECT TOP(1) [STATE] FROM dbo.udf_GetState(P.CITY, P.POSTCODE)) AS [STATE]
FROM CM_PRACTITIONER P
```

**After:**
```sql
SELECT P.*, S.[STATE]
FROM CM_PRACTITIONER P
OUTER APPLY (SELECT TOP(1) [STATE] FROM dbo.udf_GetState(P.CITY, P.POSTCODE)) AS S
```

Preserve the alias name exactly — `S.[STATE]` projects a column named `STATE`, matching the original alias.

### R2. N scalar subqueries from the same table with same partial WHERE → conditional `MAX` aggregate

When the SELECT list has multiple `(SELECT col FROM T WHERE …)` subqueries that all share an identical filter predicate and differ only in one column or in one key value, collapse them into one aggregate scan.

**Highest-leverage rewrite in the whole catalog.** Example: a proc with 19 separate scans of an options table for 19 different `OPTION_NAME` values collapses to 1 scan.

**Before:**
```sql
SELECT
    (SELECT OPTION_VALUE FROM CM_OPTIONS WHERE SECTION = 'Foo' AND NAME = 'A') AS A,
    (SELECT OPTION_VALUE FROM CM_OPTIONS WHERE SECTION = 'Foo' AND NAME = 'B') AS B,
    -- ... 17 more
```

**After:**
```sql
SELECT
    MAX(CASE WHEN NAME = 'A' THEN OPTION_VALUE END) AS A,
    MAX(CASE WHEN NAME = 'B' THEN OPTION_VALUE END) AS B
    -- ... 17 more
FROM CM_OPTIONS
WHERE SECTION = 'Foo'
  AND NAME IN ('A', 'B', /* ... */)
```

**Critical preservation:**
- Output column aliases must match exactly, including bracketed names with dots (`[Path_V1.4]`).
- Output column order must match.
- Edge case: if duplicate keys exist, the original would raise *"subquery returned more than one value"*; the rewrite silently picks `MAX`. Note this in the file header.

### R3. Redundant `DISTINCT` / `GROUP BY` inside `IN (…)` → remove

`IN` already deduplicates implicitly. Stripping `DISTINCT` or `GROUP BY col` from the inner SELECT removes a sort/aggregate step with no semantic change.

**Before:**
```sql
WHERE AZCODE IN (SELECT DISTINCT AZCODE FROM REF_AZDEX WHERE DELETED != 1)
```

**After:**
```sql
WHERE AZCODE IN (SELECT AZCODE FROM REF_AZDEX WHERE DELETED != 1)
```

### R4. Implicit comma-joins → explicit `INNER JOIN`

**Before:**
```sql
FROM MD_PROGRESS P, MD_DIAGNOSIS D
WHERE P.PATIENT_ID = D.PATIENT_ID AND P.STATUS = 'A'
```

**After:**
```sql
FROM MD_PROGRESS P
INNER JOIN MD_DIAGNOSIS D ON P.PATIENT_ID = D.PATIENT_ID
WHERE P.STATUS = 'A'
```

Verify the WHERE clause cleanly partitions into join predicates and filter predicates. Don't apply if the comma-join has an outer-join in spirit (e.g., using `*=` in legacy code — different issue).

### R5. Two `OUTER APPLY` blocks with identical inner queries → merge

When two `OUTER APPLY` blocks reference the same table with the same WHERE predicate and only differ in the column they project, merge into one apply returning both columns.

**Before:**
```sql
OUTER APPLY (SELECT COL_A FROM T WHERE T.ID = P.ID) AS A
OUTER APPLY (SELECT COL_B FROM T WHERE T.ID = P.ID) AS B
SELECT ..., A.COL_A, B.COL_B
```

**After:**
```sql
OUTER APPLY (SELECT COL_A, COL_B FROM T WHERE T.ID = P.ID) AS AB
SELECT ..., AB.COL_A, AB.COL_B
```

### R6. Dynamic-SQL integer-list concatenation → static `udf_SplitTextToTableInteger`

This codebase has `dbo.udf_SplitTextToTableInteger(@list, ',')` (a table-valued function). When a proc builds dynamic SQL solely to interpolate an integer list into an `IN` clause, the rewrite is a strict win: plan caches reuse, SQL injection surface vanishes, no `EXEC` of a built string.

**Before:**
```sql
SET @SQL = N'SELECT * FROM T WHERE PATIENT_ID IN (' + @PATIENT_ID_LIST + ') AND CHECKED = 1'
EXEC sp_executesql @SQL
```

**After:**
```sql
SELECT * FROM T WHERE PATIENT_ID IN (SELECT VALUE FROM dbo.udf_SplitTextToTableInteger(@PATIENT_ID_LIST, ','))
AND CHECKED = 1
```

Only apply this if the codebase already uses `udf_SplitTextToTableInteger` elsewhere (grep to confirm). Otherwise the UDF may not exist in the target DB.

## Things you might be tempted to do — DON'T

| Anti-rewrite | Why not |
|---|---|
| Remove `RTRIM(col)` from WHERE clause | Different rows match if column is `CHAR`-padded |
| Change `UNION` to `UNION ALL` | Different row count if arms produce dupes |
| Rewrite `DATEDIFF(d, col, @date) >= 0` to `col <= @date` | Boundary semantics differ when datetime has time component |
| Expand `SELECT *` to column list | Schema-evolution and ordinal-read breakage |
| Fix missing parentheses in `WHERE A AND B OR C` | Changes which rows match — callers may depend on the bug |
| Add `WITH (NOLOCK)` | Dirty reads change observable behavior |
| Blanket `OPTION (RECOMPILE)` | Defeats plan cache; timing characteristics change |

Flag these in the report as *"Items for human review"* — don't apply them.

## File-header format

When you applied changes:

```sql
/* ============================================================
   Performance optimizations applied (no functional change):
   - <bullet describing change with @PROC_ACTION number>
   - <bullet>
   Notes:
   - <edge-case note, e.g. duplicate-error behavior>
   ============================================================ */
```

When nothing safely rewritable was found:

```sql
/* ============================================================
   Reviewed for performance — no safe optimization applicable.
   ============================================================ */
```

When opportunities exist but require behavior-changing decisions:

```sql
/* ============================================================
   Reviewed for performance — no safe optimization applicable
   given the strict no-output-change constraint.
   Opportunities exist but require behavior-changing decisions
   (e.g., RTRIM removal, UNION→UNION ALL).
   ============================================================ */
```

## Index recommendation rules (summary)

Full detail in `references/index-recommendations.md`. Key points:

- Lead column = most selective equality predicate.
- Next key columns = remaining equalities, then `ORDER BY` columns if they enable an ordered seek.
- INCLUDE columns = columns selected from the same table when access is a narrow covering lookup (≤8 cols, no `SELECT *`).
- Filtered indexes for recurring constant predicates (`STAMP_ACTION_CODE <> 'D'`, `STATUS = 'A'`, `DELETED = 0`).
- Cap at 3–4 indexes per table.
- Don't propose what's obviously the PK.
- An index that helps multiple procs is a big leverage signal — note it.

## Output specifications

Each artifact has a strict template — see `references/output-templates.md`.

## Trace file handling

When a `.trc` file is provided, parse it to get proc names and per-proc call counts. The TRC format is binary (UTF-16LE text fields embedded in a binary stream). See `references/trace-parsing.md` for the PowerShell-based extraction approach. Use the call counts to:

1. **Prioritize** the proc list — highest-call procs deserve the most analysis effort.
2. **Tag the index recommendations** — `HIGH` priority for tables hit by the top-N procs.
3. **Quick-wins section** in `index_scripts.txt` — promote the indexes that pair with the highest-call procs.

## Multi-database scope

When the trace shows procs referenced via three-part names like `OTHERDB..usp_X`, those procs live in a separate database. If the source folder doesn't contain them:

- Report the missing procs explicitly — don't silently drop them.
- Ask the user for the second folder, or proceed with only the procs you have.

When tuning spans two DBs, the index scripts have two sections separated by `USE <db>; GO`. Same for the dupe check.

## Reporting back to the user

After producing all artifacts, summarize:

1. How many procs were modified vs reviewed-and-unchanged.
2. The single biggest win (usually the R2 collapse — that's the highest-leverage rewrite).
3. Quick-wins index list (top 3–5 by expected impact).
4. Items flagged for human review (latent bugs, behavior-dependent quirks).
5. Caveats (`DROP IF EXISTS` requires SQL 2016+, `WITH (ONLINE = ON)` requires Enterprise, filtered-index SET options, etc.).

## See also

- `references/trace-parsing.md` — how to extract proc names from a `.trc` binary file
- `references/index-recommendations.md` — detailed per-pattern index reasoning
- `references/output-templates.md` — exact templates for the four output artifacts
- `scripts/parse_trc.ps1` — ready-to-run PowerShell trace parser
