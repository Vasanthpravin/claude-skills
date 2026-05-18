# Output templates

Exact templates for the four output artifacts.

## 1. `_INDEX_RECOMMENDATIONS.md`

```markdown
# Suggested Indexes for <scope>

Source procs analyzed: <N> (in <output folder>). Recommendations are grounded
in the predicates and join keys in those procs.

## Important caveats
- Existing indexes were NOT inspected. Verify against sys.indexes /
  sys.index_columns before creating to avoid duplicates of PK/UK/NCIs.
- PKs are assumed on obvious surrogates and not restated.
- Filtered indexes require ANSI_NULLS, QUOTED_IDENTIFIER, ANSI_PADDING,
  ANSI_WARNINGS, ARITHABORT, CONCAT_NULL_YIELDS_NULL ON and
  NUMERIC_ROUNDABORT OFF on every connection. Confirm before deploying.
- SELECT * and very wide column lists are NOT covered — keying only.
- A few procs build dynamic SQL with optional predicates;
  OPTION (RECOMPILE) may help where an index alone can't fix sniffing.

## Recommendations by table

### TABLE_NAME — (HIGH/MED/LOW)
**Used by:** proc1 (action X), proc2 (action Y)

| # | Suggested index | Justification |
|---|---|---|
| 1 | `CREATE INDEX IX_TABLE_<cols> ON dbo.TABLE (col1, col2) INCLUDE (col3, col4) [WHERE filter];` | One short sentence: which proc/action, what predicate this satisfies, why this column order. |
| 2 | … | … |

### TABLE_NAME_2 — …

## Indexes to verify before creating
- **CM_OPTION** — often already has a unique key on the proposed lead columns.
- **CM_PATIENT_EMAIL (PATIENT_ID)** — common shape that probably exists.
- (etc.)

## Quick wins (top 5 by expected impact)
1. **IX_…** — reason tied to call frequency × selectivity × current scan cost
2. …
```

## 2. `index_scripts.txt`

```sql
/* ============================================================================
   Suggested Index Scripts
   Source: <N> trace-captured stored procedures in <folder>
   See _INDEX_RECOMMENDATIONS.md for the per-table justification.

   BEFORE RUNNING
   --------------
   1. Run index_dupe_check.txt first to spot duplicates.
   2. DROP INDEX IF EXISTS requires SQL Server 2016+. Portable fallback at
      the bottom of this file.
   3. WITH (ONLINE = ON) requires Enterprise Edition. Remove on Standard.
   4. Filtered-index SET-options reminder applies.
   5. Test one index at a time in non-prod first.
   ============================================================================ */

USE <database>;
GO

SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO


/* ============================================================================
   QUICK WINS - run these first
   ============================================================================ */

-- [HIGH] CM_OPTION - usp_CM_Option_Get (48 trace calls) + every Prompts branch
DROP INDEX IF EXISTS IX_CM_OPTION_Section_Option_Resource ON dbo.CM_OPTION;
GO
CREATE NONCLUSTERED INDEX IX_CM_OPTION_Section_Option_Resource
    ON dbo.CM_OPTION (SECTION_NAME, OPTION_NAME, RESOURCE_ID)
    INCLUDE (OPTION_VALUE, STAMP_ACTION_CODE)
    WITH (ONLINE = ON);
GO

-- … more quick wins …


/* ============================================================================
   TABLE_NAME (HIGH/MED/LOW)
   ============================================================================ */

DROP INDEX IF EXISTS IX_… ON dbo.…;
GO
CREATE NONCLUSTERED INDEX IX_…
    ON dbo.… (…)
    INCLUDE (…)
    [WHERE …]
    WITH (ONLINE = ON);
GO


/* … more sections, one per table … */


/* ============================================================================
   FALLBACK for SQL Server < 2016 (no DROP INDEX IF EXISTS)
   ----------------------------------------------------------------------------
   Replace each DROP IF EXISTS block with:

       IF EXISTS (SELECT 1 FROM sys.indexes
                  WHERE name = 'IX_xxx'
                    AND object_id = OBJECT_ID('dbo.Table'))
           DROP INDEX IX_xxx ON dbo.Table;
       GO
   ============================================================================ */


/* ============================================================================
   POST-CREATE VERIFICATION
   ----------------------------------------------------------------------------
   SELECT  OBJECT_NAME(i.object_id) AS TableName,
           i.name                   AS IndexName,
           i.type_desc,
           i.is_unique,
           i.filter_definition,
           p.rows                   AS RowsInLeaf
   FROM    sys.indexes i
   JOIN    sys.partitions p ON p.object_id = i.object_id
                            AND p.index_id  = i.index_id
   WHERE   i.name LIKE 'IX_%'
     AND   OBJECT_NAME(i.object_id) IN ('Table1', 'Table2', …)
   ORDER BY TableName, IndexName;
   ============================================================================ */
```

## 3. `index_dupe_check.txt`

Four-section SQL script. Run against the target DB; returns four result grids.

```sql
SET NOCOUNT ON;

DECLARE @TargetTables TABLE (TableName SYSNAME);
INSERT INTO @TargetTables VALUES ('Table1'), ('Table2'), /* ... */;


/* ===== SECTION 1: every existing index on target tables ===== */
PRINT '=== SECTION 1: existing indexes ===';

SELECT
    t.TableName,
    ISNULL(i.name, '<HEAP>')                                AS IndexName,
    CASE i.type WHEN 1 THEN 'CLUSTERED' WHEN 2 THEN 'NONCLUSTERED' WHEN 0 THEN 'HEAP' END AS IndexType,
    CAST(i.is_unique AS INT)                                AS IsUnique,
    CAST(i.is_primary_key AS INT)                           AS IsPrimaryKey,
    i.filter_definition                                     AS FilterDefinition,
    KeyCols.KeyColumns,
    IncCols.IncludeColumns
FROM @TargetTables  t
JOIN sys.tables     st ON st.name = t.TableName AND st.schema_id = SCHEMA_ID('dbo')
LEFT JOIN sys.indexes i ON i.object_id = st.object_id
OUTER APPLY (
    SELECT STUFF((SELECT ', ' + c.name + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE '' END
                  FROM sys.index_columns ic
                  JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                  WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
                  ORDER BY ic.key_ordinal
                  FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 2, '')
) KeyCols(KeyColumns)
OUTER APPLY (
    SELECT STUFF((SELECT ', ' + c.name
                  FROM sys.index_columns ic
                  JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                  WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
                  ORDER BY c.name
                  FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 2, '')
) IncCols(IncludeColumns)
ORDER BY t.TableName, i.index_id;


/* ===== SECTION 2: proposed indexes catalogue ===== */
WITH Proposed AS (
    SELECT * FROM (VALUES
        ('Table1', 'IX_Table1_xxx', 'col1, col2', 'col3', NULL),
        -- ... etc for every proposed index
    ) AS p (TableName, ProposedIndexName, ProposedKeyColumns, ProposedIncludes, ProposedFilter)
)
SELECT
    p.TableName,
    p.ProposedIndexName,
    p.ProposedKeyColumns,
    p.ProposedIncludes,
    p.ProposedFilter,
    -- Extract lead column (first item before comma)
    LTRIM(RTRIM(REPLACE(REPLACE(
        CASE WHEN CHARINDEX(',', p.ProposedKeyColumns) > 0
             THEN LEFT(p.ProposedKeyColumns, CHARINDEX(',', p.ProposedKeyColumns) - 1)
             ELSE p.ProposedKeyColumns
        END, ' DESC', ''), ' ASC', '')))                       AS ProposedLeadColumn
FROM Proposed p
ORDER BY p.TableName, p.ProposedIndexName;


/* ===== SECTION 3: actionable overlap report =====
   Lists every existing index whose LEAD KEY matches a proposed lead.
   Each row = potential duplicate, consider ALTER instead of CREATE. */
WITH ProposedLeads AS (
    SELECT * FROM (VALUES
        ('Table1', 'col1'),
        -- ... etc for every proposed lead column
    ) AS p (TableName, ProposedLeadColumn)
)
SELECT
    p.TableName,
    p.ProposedLeadColumn,
    i.name                                              AS ExistingIndexName,
    CASE i.type WHEN 1 THEN 'CLUSTERED' WHEN 2 THEN 'NONCLUSTERED' END AS IndexType,
    CAST(i.is_unique AS INT)                            AS IsUnique,
    i.filter_definition                                 AS ExistingFilter,
    c.name                                              AS ExistingLeadColumn,
    -- Full existing key for context
    STUFF((SELECT ', ' + c2.name + CASE WHEN ic2.is_descending_key = 1 THEN ' DESC' ELSE '' END
           FROM sys.index_columns ic2
           JOIN sys.columns c2 ON c2.object_id = ic2.object_id AND c2.column_id = ic2.column_id
           WHERE ic2.object_id = i.object_id AND ic2.index_id = i.index_id AND ic2.is_included_column = 0
           ORDER BY ic2.key_ordinal
           FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 2, '') AS ExistingKeyColumns,
    'POTENTIAL DUPLICATE - consider ALTER instead of CREATE' AS Recommendation
FROM ProposedLeads p
JOIN sys.tables  t ON t.name = p.TableName AND t.schema_id = SCHEMA_ID('dbo')
JOIN sys.indexes i ON i.object_id = t.object_id AND i.index_id > 0
JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
                          AND ic.key_ordinal = 1 AND ic.is_included_column = 0
JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
WHERE c.name = p.ProposedLeadColumn
ORDER BY p.TableName, p.ProposedLeadColumn, i.name;


/* ===== SECTION 4: DMV missing-index suggestions ===== */
SELECT
    OBJECT_NAME(mid.object_id)  AS TableName,
    mid.equality_columns,
    mid.inequality_columns,
    mid.included_columns,
    migs.user_seeks,
    migs.user_scans,
    migs.avg_total_user_cost,
    migs.avg_user_impact,
    CAST(migs.avg_total_user_cost * migs.avg_user_impact * (migs.user_seeks + migs.user_scans) AS DECIMAL(18, 2)) AS ImpactScore
FROM sys.dm_db_missing_index_details mid
JOIN sys.dm_db_missing_index_groups mig ON mig.index_handle = mid.index_handle
JOIN sys.dm_db_missing_index_group_stats migs ON migs.group_handle = mig.index_group_handle
WHERE mid.database_id = DB_ID()
  AND OBJECT_NAME(mid.object_id) IN (SELECT TableName FROM @TargetTables)
ORDER BY ImpactScore DESC;
```

## 4. Optimized proc files

One per input file, same filename, in the output folder. Always has a header (see SKILL.md "File-header format" section). Body is the rewritten proc preserving every output-affecting element from the original.

For multi-database batches, each output proc keeps any `USE <database>;` it originally had.
