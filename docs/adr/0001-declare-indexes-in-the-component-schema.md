# 0001. Declare indexes in the component schema

## Status

Accepted.

## Context

`filter` and `filter2` read columns and JSON paths inside `data`. Scribe created no index besides the primary key, so every filtered read scanned the whole component table.

A migration fits this badly. It fails when it runs before the component table exists, because Scribe creates that table on the first write. It also runs once per filename, so a component added later never gets the index.

## Decision

A property in the component schema carries `"x-scribe-index"`, set to `"gin"` or `"btree"`. Scribe builds the declared index on the component's first write in each process, in the step that already adds missing columns.

- The flag counts on top-level properties and on properties reached through `properties`. Flags under `items`, `$ref`, `oneOf`, `anyOf`, `allOf` and `definitions` are ignored.
- The index expressions are the ones `filter` and `filter2` generate. One path builder produces both, so they cannot drift apart. Every `gin` uses `jsonb_path_ops`, because Scribe only emits `@>` on `jsonb`.
- The index name is `<table>_<path joined by _>_<method>_idx`, lower-cased and sanitised, so it can be predicted and built by hand. The method is in the name, so changing it builds a second index.
- Scribe never drops a valid index. Removing a flag by mistake cannot slow production down. The automatic path drops nothing. The only index Scribe drops is an invalid one under a name schema apply is building, as ADR 0002 describes.
- Each build runs in its own transaction with a 5 second `statement_timeout`. A timeout skips the remaining indexes on that table until the process restarts. Any other failure logs a warning. The step never fails a write.
- A memo per component table holds what the step last ran. A warm write runs no extra statements, and a changed schema runs the step again. Dropping a component through Scribe clears its memo.
- Every history table gets a plain B-tree on `foreignKey`, named `<table>_history_foreignkey_idx`, with no flag. It goes through the same step and is part of the memo. It is not unique, because a history table may already hold two rows for one record. The 5 second guard counts per table.
- A reference lookup is a containment check on the reference path, with the id matched as a string and, when it is all digits, as a number. It uses the same path builder, so a nested `gin` flag on the reference path serves it, for example `team_data_users_gin_idx`. Without the flag it scans the table. A top-level `gin` on `data` does not serve it.
- There is no startup scan and no catalog query.
- Large tables are indexed by hand with `CREATE INDEX CONCURRENTLY IF NOT EXISTS` under the generated name. Scribe then skips the index.

## Consequences

- No command or migration is needed, and a new component is indexed from its first record.
- A flag on a large existing table can hit the 5 second limit. ADR 0002 adds schema apply, which builds the index with no time limit and without blocking writes.
- An index the schema stops declaring stays until someone drops it.
- A table dropped outside Scribe's drop route keeps a stale memo. Its indexes come back after a restart.
