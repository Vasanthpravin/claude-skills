# Index recommendation rules

The index recommendation pass runs after the proc-optimization pass. For each proc / each `@PROC_ACTION` branch / each statement, extract:

- Tables touched (skip system tables, cross-database refs, UDFs, table-vars)
- Equality predicates (`col = @param`, `col = literal`)
- Range / inequality (`col BETWEEN`, `col >=`, `col != 'D'`, `col LIKE 'x%'`)
- `JOIN` columns on both sides
- `ORDER BY` columns
- Columns selected from each table (for INCLUDE consideration)

Then group by table and apply the rules below.

## Rule set

### 1. Lead column = most selective equality predicate

Most selective means highest cardinality — typically PK foreign keys, GUIDs, narrow business codes. Wide low-cardinality columns (`STATUS_CODE`, `DELETED` flag) belong in a filter, not the lead key.

### 2. Subsequent key columns = remaining equalities, then ORDER BY columns

After the equality predicates, if there's an `ORDER BY` on a column not yet in the key, add it (with the matching `ASC`/`DESC`). This lets the optimizer satisfy the sort without a separate sort operator.

### 3. INCLUDE columns

Add the columns the SELECT projects from this same table, **only when**:
- The select list is narrow (≤8 cols).
- It is NOT `SELECT *` (can't cover what you don't know).
- The proc reads several columns and key-lookup IO is a real cost.

For wide SELECT lists, skip INCLUDEs — covering is futile and the leaf bloat costs more than it saves.

### 4. Filtered indexes for recurring constant predicates

These predicates show up in nearly every proc and are perfect filtered-index candidates:

| Predicate | Filter |
|---|---|
| `STAMP_ACTION_CODE != 'D'` | `WHERE STAMP_ACTION_CODE <> 'D'` |
| `MD_STATUS = 'A'` | `WHERE MD_STATUS = 'A'` |
| `STATUS_CODE <> 'X'` | `WHERE STATUS_CODE <> 'X'` |
| `DELETED = 0` / `DELETED != 1` | `WHERE DELETED = 0` |
| `IS_CURRENT = 1` | `WHERE IS_CURRENT = 1` |
| `CHECKED = 1` | `WHERE CHECKED = 1` |

Filtered indexes drastically shrink the leaf, removing buffer-pool pressure on hot tables. **Caveat**: filtered indexes require specific `SET` options on the calling connection (`ANSI_NULLS`, `QUOTED_IDENTIFIER`, `ANSI_PADDING`, `ANSI_WARNINGS`, `ARITHABORT`, `CONCAT_NULL_YIELDS_NULL` all `ON`, `NUMERIC_ROUNDABORT` `OFF`). If the legacy driver can't guarantee these, drop the filter clause and create a regular composite.

### 5. Cap per table

Stop at 3–4 indexes per table. Focus on the highest-leverage shapes. Every additional index is a write tax forever.

### 6. Don't propose what's obviously the PK

Surrogate-key identity columns (`PATIENT_ID`, `RESOURCE_ID`, `PROGRESS_ID`, etc.) are almost certainly the clustered PK. Don't propose them as standalone indexes; only as INCLUDEs or in composite keys after another equality column.

### 7. Multi-proc leverage = high priority

If an index helps three or more procs, it deserves priority bump regardless of per-proc call frequency. Note that in the justification ("Hit by N procs").

## Priority labels

| Label | Criterion |
|---|---|
| **HIGH** | Table is referenced by the top-3 procs in the trace, OR table is hit by 5+ procs in the folder |
| **MED** | Multi-action proc with measurable IO surface, OR table hit by 2–4 procs |
| **LOW** | Single-proc benefit, OR tiny lookup table where full scan is the right plan |

## Tables explicitly NOT to index

Some tables are small enough that a full scan is faster than an index seek + key lookup. Flag these explicitly in the report:

- Lookup tables with <100 rows (e.g., reference codes, state names, immunization codes).
- Append-only tables that are never queried by these procs (insert-only audit logs).

State this as "**No new index — full scan is correct.**" so the user doesn't second-guess it later.

## Verify-before-creating list

In the report's "Indexes to verify before creating" section, call out any proposed index that overlaps a likely PK or unique constraint. Common examples:

- `MD_AZDEX.DRUG_NO` — almost certainly the clustered PK.
- `CM_OPTION (SECTION_NAME, OPTION_NAME, RESOURCE_ID)` — often already a unique key.
- `CM_PATIENT_EMAIL (PATIENT_ID)` — likely already exists.

The user should run `sp_helpindex` or `index_dupe_check.txt` before deploying. Where overlap exists, the better move is to **drop the existing index and recreate** with extra INCLUDE columns or the filter clause, not stack a duplicate.
