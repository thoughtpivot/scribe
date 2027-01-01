# 0002. Apply a component schema with a command

## Status

Accepted. Amends the drop rule and the large-table consequence of ADR 0001.

## Context

ADR 0001 builds declared indexes on a component's first write in each process and says no command is needed. Running it on real installs showed three gaps.

- Nothing exists before the first write. A new component can't be prepared before traffic arrives.
- Each automatic build has a 5 second limit and blocks writes to the table while it runs. On a large table the build times out and Scribe skips that table until the process restarts. The history index hits the same limit when an existing install upgrades.
- The way around the limit was to copy `CREATE INDEX CONCURRENTLY` statements from the README under the exact names Scribe generates. A typo builds an index Scribe doesn't recognise. A failed concurrent build leaves an invalid index, and the operator has to find it and drop it.

## Decision

Both binaries take `component <Component> schema apply`. It creates the component table and the history table, adds missing columns, then builds the declared indexes and the history index with `CREATE INDEX CONCURRENTLY IF NOT EXISTS`. It builds one index at a time, outside any transaction, with no statement timeout. The automatic path doesn't change, so the command is optional and small tables still need no manual step.

- It runs outside the migration runner. The runner wraps each file in a transaction, and Postgres refuses a concurrent build inside one. The runner also applies each file once, while schema apply is meant to run on every deploy and work out what is missing each time. It writes nothing to `scribe_migrations`.
- It uses the same lookup as a write: schema file, then the Redis cache, then the schema server. It also runs the table statements, column mapping and index statements the write path runs. A schema from a file and one from the schema server behave the same, and the command can't create a different table than a write would.
- When the lookup ends at the built-in default schema, no schema was found, and the command creates no table. A typo such as `Widgt` would otherwise leave two empty tables. If the component table already exists, it builds the history index and nothing else, so installs without schema files can still prepare for an upgrade. If the table doesn't exist, it exits non-zero.
- "Scribe never drops an index" becomes "Scribe never drops a valid index". The only index Scribe drops is an invalid one under a name schema apply is building for that component. A drop only follows a catalog check that came back invalid, and it runs with `DROP INDEX CONCURRENTLY`. That lets a killed or failed run fix itself on the next run. An invalid index under any other name stays, because the command can't tell a hand-made index or a removed flag from a leftover it should own. The automatic path still drops nothing.
- Each run holds a Postgres advisory lock keyed on `hashtext('scribe schema apply <table>')`, with the table lower-cased. Without it, two operators running the command on one component could drop and rebuild each other's half-built indexes. A second run for the same component exits non-zero before any DDL. Runs on different components don't block each other. The lock is held on the session, so the whole run uses one connection, and a killed run releases it when that connection closes.
- A failed table or column statement stops the run, so no index is built on a table in an unexpected shape. A failed index build drops what it left and moves on to the next index. Exit code 0 means every wanted index exists and is valid at the end.

## Consequences

- An operator can prepare a new component, a new flag or an upgrade on a table of any size before traffic arrives, without blocking writes.
- Running servers read schema files at start. The command has to run before the servers restart. Otherwise a server that already knows a new flag can collide with the command's build, wait out its 5 second limit and skip that table until restart.
- An invalid index left by a killed run whose flag was then removed is not dropped. Someone has to drop it by hand.
- A schema server that answers for every component name makes every name count as found. On such an install a typo creates two empty tables, as a write to that name would.
- A B-tree entry over about 2.7 kB, or a `gin` flag on a top-level `array` or `boolean` property, which gets no column, fails its build on every run until the flag or the data changes.
