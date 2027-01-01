[![CI](https://github.com/thoughtpivot/scribe/actions/workflows/ci.yml/badge.svg)](https://github.com/thoughtpivot/scribe/actions/workflows/ci.yml)
[![Known Vulnerabilities](https://snyk.io/test/github/thoughtpivot/scribe/badge.svg)](https://snyk.io/test/github/thoughtpivot/scribe)
[![npm (scoped)](https://img.shields.io/npm/v/@thoughtpivot/scribe.svg)](https://www.npmjs.com/package/@thoughtpivot/scribe)
[![NpmLicense](https://img.shields.io/npm/l/@thoughtpivot/scribe.svg)](https://github.com/thoughtpivot/scribe/blob/master/LICENSE)

# Scribe

Scribe is a data modeling service built around a component-based architecture paradigm, designed to bring structure, reusability, and modularity to backend data systems in the same way that modern frontend frameworks like React or Vue do for UI. While it exposes a RESTful API interface, Scribe is more than just an API server—it’s a flexible framework for modeling domain logic as discrete components and subcomponents, each defined by JSON Schema. These components encapsulate their own validation rules, version history, and relational structure, enabling composable data models that can scale with application complexity. With built-in support for PostgreSQL, Redis caching, dynamic querying, time-based data introspection, and SQL passthroughs, Scribe offers a powerful foundation for building maintainable, schema-driven backends that are easy to reason about and evolve over time.

## ⚡ Now on Bun

`scribe-bun` runs Scribe's shared core on `Bun.serve`. On a single pinned core, at the same commit, compared with the Node `scribe` binary (one notes schema):

| | Node (`scribe`) | Bun (`scribe-bun`) |
|---|---|---|
| Reads/s | 4,998 | **21,349** (4.3x) |
| Read p99 | 52-65 ms | **~12 ms** |
| Writes/s | 1,273 | **2,327** (1.8x) |
| Start to first response | 1.21 s | **319 ms** |
| Idle RSS | 258 MB (primary + 1 worker) | **68 MB** |
| Test cycle | 10.6 s (tsc + node --test) | **0.87 s** (bun test) |

**What changed:**
- core logic split from the Express transport
- a thin `Bun.serve` transport with `GET /healthz`
- one route suite that runs on both runtimes in CI

Writes are still limited by per-insert schema DDL. Moving it out of the request path is the next item on the roadmap. At 4 cores, reads tie with a 4-worker Node cluster (22.8k vs 21.5k) at about 1/7 the memory. Method and raw data: https://github.com/thoughtpivot/scribe/blob/master/bench/BENCHMARKS.md (scripts in [`bench/`](https://github.com/thoughtpivot/scribe/tree/master/bench)).

`scribe-bun --port 1337`

Early Bun research and benchmarks for Flight and Scribe by Vasilen Lyubomirov ([github.com/VasilenL](https://github.com/VasilenL)), whose work helped start this.

Setup, environment variables and the backend contract: [Bun runtime](#bun-runtime).

#thoughtpivot

## Project Structure

Scribe assumes your application follows a component-based directory structure:

```
my-app/
├── components/           # Application components
│   ├── Users/          # User component directory
│   │   ├── Users.schema.json    # Component schema definition
│   │   └── Users.backend.ts     # Backend routes and logic
│   ├── Products/       # Product component directory
│   │   ├── Products.schema.json # Component schema definition
│   │   └── Products.backend.ts  # Backend routes and logic
│   └── Orders/         # Order component directory
│       ├── Orders.schema.json   # Component schema definition
│       └── Orders.backend.ts    # Backend routes and logic
├── assets/             # Static assets
└── dist/              # Production build output
```

`scribe`, `scribe-bun`, and `scribe-raku` discover each `*.schema.json` under `--app_home` at startup and use that file as the component schema. A subcomponent keeps the parent path: `components/Users/Profile/Profile.schema.json` is `Users/Profile`.

## How Data Components Work

In Scribe, a component represents a distinct data model with its own schema, validation rules, and history tracking. Components are defined using JSON Schema definitions, providing a powerful and flexible way to validate and structure your data on a per component basis.

### Component Schema Definition

Each component in Scribe is defined by a JSON Schema definition that specifies:

-   Required fields
-   Data types
-   Validation rules
-   Default values
-   Custom formats

For example, a Users component and its Profile subcomponent might be defined as:

```json
// components/Users/Users.schema.json
{
    "$schema": "http://json-schema.org/draft-07/schema",
    "type": "object",
    "required": ["name", "email", "status"],
    "properties": {
        "name": {
            "type": "string",
            "minLength": 2,
            "maxLength": 100
        },
        "email": {
            "type": "string",
            "format": "email"
        },
        "status": {
            "type": "string",
            "enum": ["active", "inactive", "suspended"]
        },
        "role": {
            "type": "string",
            "enum": ["admin", "user", "guest"]
        },
        "last_login": {
            "type": "string",
            "format": "date-time"
        }
    }
}

// components/Users/Profile/Profile.schema.json
{
    "$schema": "http://json-schema.org/draft-07/schema",
    "type": "object",
    "required": ["user_id", "avatar_url"],
    "properties": {
        "user_id": {
            "type": "integer",
            "description": "Reference to the parent Users component"
        },
        "avatar_url": {
            "type": "string",
            "format": "uri"
        },
        "bio": {
            "type": "string",
            "maxLength": 500
        },
        "location": {
            "type": "object",
            "properties": {
                "city": {
                    "type": "string"
                },
                "country": {
                    "type": "string"
                },
                "timezone": {
                    "type": "string"
                }
            }
        },
        "preferences": {
            "type": "object",
            "properties": {
                "theme": {
                    "type": "string",
                    "enum": ["light", "dark", "system"]
                },
                "notifications": {
                    "type": "object",
                    "properties": {
                        "email": {
                            "type": "boolean"
                        },
                        "push": {
                            "type": "boolean"
                        }
                    }
                }
            }
        }
    }
}
```

When creating records, the data is automatically wrapped in the default schema structure:

```typescript
// Creating a user
POST /users
{
    "data": {
        "name": "John Doe",
        "email": "john@example.com",
        "status": "active",
        "role": "user"
    }
}

// Creating a user profile
POST /users/profile
{
    "data": {
        "user_id": 1,
        "avatar_url": "https://example.com/avatars/john.jpg",
        "bio": "Software engineer and coffee enthusiast",
        "location": {
            "city": "San Francisco",
            "country": "USA",
            "timezone": "America/Los_Angeles"
        },
        "preferences": {
            "theme": "dark",
            "notifications": {
                "email": true,
                "push": false
            }
        }
    }
}
```

Components can be:

-   **Base Components**: Like `Users` or `Products`
-   **Subcomponents**: Extensions of base components like `Users/Profile` or `Products/Inventory`
-   **Related**: Through parent-child relationships or references

For example, an e-commerce system might be modeled as:

```json
// components/Products/Products.schema.json
{
    "$schema": "http://json-schema.org/draft-07/schema",
    "type": "object",
    "required": ["name", "price", "category"],
    "properties": {
        "name": {
            "type": "string",
            "minLength": 3,
            "maxLength": 100
        },
        "price": {
            "type": "number",
            "minimum": 0
        },
        "category": {
            "type": "string",
            "enum": ["electronics", "clothing", "books"]
        },
        "description": {
            "type": "string",
            "maxLength": 1000
        },
        "tags": {
            "type": "array",
            "items": {
                "type": "string"
            }
        }
    }
}

// components/Products/Inventory/Inventory.schema.json
{
    "$schema": "http://json-schema.org/draft-07/schema",
    "type": "object",
    "required": ["product_id", "sku", "stock_level"],
    "properties": {
        "product_id": {
            "type": "integer",
            "description": "Reference to the parent Product component"
        },
        "sku": {
            "type": "string",
            "pattern": "^[A-Z0-9-]+$"
        },
        "stock_level": {
            "type": "integer",
            "minimum": 0
        },
        "warehouse": {
            "type": "object",
            "properties": {
                "location": {
                    "type": "string"
                },
                "section": {
                    "type": "string"
                },
                "bin": {
                    "type": "string"
                }
            }
        },
        "reorder_point": {
            "type": "integer",
            "minimum": 0
        }
    }
}
```

Each component and subcomponent automatically gets:

-   Schema validation
-   Version history tracking
-   Relationship querying
-   Time machine capabilities

This component-based approach makes it natural to:

-   Organize complex data models
-   Maintain data integrity
-   Track changes over time
-   Scale your data architecture

### Default Schema Fields

Every component in Scribe automatically includes these base fields:

-   `data`: The main component data object
-   `date_created`: Timestamp of creation
-   `date_modified`: Timestamp of last modification
-   `created_by`: ID of the user who created the record
-   `modified_by`: ID of the user who last modified the record

## Indexes

`filter` and `filter2` read columns and JSON paths inside `data`. Without an index, every filtered read scans the whole component table. Mark a property in the component schema with `"x-scribe-index"`, set to `"gin"` or `"btree"`, and Scribe builds the index for you:

```json
{
    "properties": {
        "nickname": { "type": "string", "x-scribe-index": "btree" },
        "data": {
            "type": "object",
            "properties": {
                "owner": { "type": "object", "properties": { "name": { "type": "string", "x-scribe-index": "btree" } } },
                "tags": { "type": "array", "x-scribe-index": "gin" }
            }
        }
    }
}
```

Scribe builds the declared indexes on the component's first write in each process, right after it adds missing columns. A schema from a file, from the schema server, or the default schema all work the same. `scribe` and `scribe-bun` build the same indexes. A flag you add later is built on the first write after the process loads the new schema. A component you drop through Scribe and recreate gets its indexes again without a restart.

### What each flag builds

| Flag                | Where                    | Index                                            | Serves                                     |
| ------------------- | ------------------------ | ------------------------------------------------ | ------------------------------------------ |
| `btree`             | top-level property       | the column                                       | `filter` on the column                     |
| `btree`             | nested, `data.owner.name` | `(data->'owner'->>'name')`                      | `filter` on `data.owner.name`              |
| `gin`               | nested, `data.tags`      | `(data->'tags')` with `jsonb_path_ops`           | `filter2` `contains` on `data.tags`        |
| `gin`               | top-level `jsonb` column | the column with `jsonb_path_ops`                 | `@>` queries sent through `POST /sql`      |
| `gin`               | nested, `data.users`     | `(data->'users')` with `jsonb_path_ops`          | [reference lookups](#reference-lookups)    |

The index expressions are the ones `filter`, `filter2` and reference lookups generate, so existing requests use the indexes with no client change.

Flags count on top-level properties and on properties reached through a chain of `properties`. Flags under `items`, `$ref`, `oneOf`, `anyOf`, `allOf` and `definitions` are ignored without a warning. `filter2` `is one of` on a nested path compares `jsonb` with `IN`, which neither index kind serves.

Scribe logs a warning and skips a flag when the value is not `gin` or `btree`, or when `btree` sits on a property of type `object` or `array`. The warning names the component table and the dotted property path. A `gin` on a top-level column that is not `jsonb` is rejected by Postgres, and that counts as a failed build.

Top-level string columns store JSON-quoted values, `"Ada"` with the quotes. A `btree` on such a column indexes the quoted form.

A top-level `gin` mostly helps raw SQL. `filter2` `contains` on the bare column only matches when the column holds an array.

### Index names

The name is `<table>_<path joined by _>_<method>_idx`, lower-cased, with every character outside `a-z`, `0-9` and `_` replaced by `_`. For example `widget_data_tags_gin_idx` and `widget_nickname_btree_idx`. Look them up in `pg_indexes`.

Scribe warns and skips an index whose name is over 63 bytes, because Postgres would cut it short. When two flags land on one name, the second one warns and is skipped. The method is part of the name, so changing a flag from `gin` to `btree` builds a second index and leaves the first.

### Limits

-   A write never fails because of an index. If a build fails, Scribe logs a warning that names the index and the write goes on.
-   Each build runs in its own transaction with a 5 second `statement_timeout`. On a timeout Scribe logs a warning and skips the remaining indexes on that table until the process restarts, so writes don't pay 5 seconds again. [Schema apply](#schema-apply) builds the same indexes with no time limit.
-   Scribe never drops a valid index. An index the schema no longer declares stays, with no warning. Drop it yourself with `DROP INDEX`. The only index Scribe drops is an invalid one under a name schema apply is building.
-   A `btree` rejects a write once one entry passes about 2.7 kB. Don't flag long text columns.
-   Two workers that build the same index at the same moment can log one harmless "already exists" warning.
-   A table dropped outside Scribe's drop route keeps a stale record in the process. Its indexes come back after a restart.

### Large tables

A build on a big table can pass the 5 second limit and Scribe will skip it. Run [schema apply](#schema-apply) for the component instead. It builds every declared index without blocking writes and with no time limit:

```bash
scribe component Widget schema apply
```

To build one index by hand, use the name Scribe generates, through `psql` or as one statement per `POST /sql` request:

```sql
CREATE INDEX CONCURRENTLY IF NOT EXISTS widget_data_owner_name_btree_idx ON widget USING btree ((data->'owner'->>'name'));
CREATE INDEX CONCURRENTLY IF NOT EXISTS widget_data_tags_gin_idx ON widget USING gin ((data->'tags') jsonb_path_ops);
```

Scribe finds the index under that name and skips it. A failed concurrent build leaves an invalid index behind. Drop it before you retry by hand. Schema apply drops it for you.

### History index

Every history table has one row per record, and Scribe finds that row by `foreignKey` when it reads a record's history, updates or deletes a record, and serves a `timeMachine` read. Postgres doesn't index that side of a foreign key. Scribe builds a plain B-tree on `foreignKey` in every history table, with no flag, on the component's first write in each process. It is not unique, so the build can't fail on a record that has two history rows.

The name is `<table>_history_foreignkey_idx`, lower-cased. For example `widget_history_foreignkey_idx`. The 5 second limit counts per table, so a timeout on the history table doesn't stop the declared indexes on the component table, and the other way round.

Upgrading an existing install builds the index on the first write after the restart. On a large history table that build can pass 5 seconds, and the first write in each worker waits that long after every restart until someone builds the index. After you install the new version and before you restart the servers, run [schema apply](#schema-apply) for each component. It builds the index without blocking writes, and it works on the default schema too:

```bash
scribe component Widget schema apply
```

Or build it by hand:

```sql
CREATE INDEX CONCURRENTLY IF NOT EXISTS widget_history_foreignkey_idx ON widget_history USING btree (foreignKey);
```

### Schema apply

Schema apply creates what a component's schema asks for without waiting for a write. Both binaries have it:

```bash
scribe component Widget schema apply
scribe-bun component Widget/Part schema apply
```

It takes the same options and environment variables as the server, and it finds the schema the way a write does: schema file, then Redis, then the schema server. `Widget/Part` uses the table `Widget_Part`, as the write route does. A name with anything other than letters, digits, `_` and one `/` is rejected before any SQL runs. The command never creates the database. A missing database fails the run.

It works in this order:

1. It creates the component table and the history table if they are missing, then adds missing columns. These are the statements the first write runs. If one fails, the command stops.
2. It reads from the catalog which of the wanted indexes exist and whether they are valid. An invalid index under a wanted name is logged and dropped with `DROP INDEX CONCURRENTLY`.
3. It builds each declared index and the history index with `CREATE INDEX CONCURRENTLY IF NOT EXISTS`, one at a time, with no statement timeout. Writes keep going while an index builds. A valid index is skipped. A build that fails is logged, the invalid index it left is dropped, and the command moves on to the next index.

It prints one line per step, with errors and warnings on stderr. A skipped flag prints the same warning the server logs. The exit code is 0 only when every wanted index exists and is valid. A run that finds everything in place builds nothing and exits 0, so the command is safe in a deploy script.

When the lookup ends at the built-in default schema, no schema was found, and the command creates no table. If the component table exists, it builds the history index and nothing else. If it doesn't, the command exits 1. With `--require-schema`, a failed lookup prints the error and exits 1. A schema server that answers for every name makes every name count as found, so on that install a typo creates two empty tables, as a write would.

The command never changes or drops a table, a column or a valid index. An invalid index under any other name stays, including one you made by hand.

Before you run it:

-   Run the command before you restart the servers. Running servers read schema files at start, so they need a restart to see a new flag. A server that already knows the flag starts its own 5 second build on the first write. If that collides with the command's build, the server waits out its limit and skips that table until restart.
-   Don't run a hand-written concurrent build on the same component while the command runs.
-   If a run is killed and you then remove the flag, the invalid index it left has a name the command no longer builds. Drop it by hand with `DROP INDEX CONCURRENTLY`.
-   A `btree` entry over about 2.7 kB, or a `gin` flag on a top-level `array` or `boolean` property, which gets no column, fails its build. The command exits 1 on every run until the flag or the data changes.

Only one run per component goes at a time. The command holds a Postgres advisory lock for the whole run, keyed on `hashtext('scribe schema apply <table>')` with the table lower-cased, for example `hashtext('scribe schema apply widget_part')`. A second run for the same component prints `another schema apply run for Widget is in progress` and exits 1 without running DDL. Runs on different components don't wait for each other. A killed run releases the lock when its connection closes. To find the session that holds it:

```sql
SELECT pid FROM pg_locks
WHERE locktype = 'advisory' AND objsubid = 1
  AND ((classid::bigint << 32) | objid::bigint) = hashtext('scribe schema apply widget');
```

## Features

-   **Schema Validation**: Automatic validation of data against JSON schemas
-   **History Tracking**: Built-in version history for all records
-   **Redis Caching**: Schema caching for improved performance
-   **PostgreSQL Storage**: Reliable and scalable data storage
-   **Complex Queries**: Support for filtering, grouping, and relationships
-   **Time Machine**: Ability to view data as it existed at any point in time
-   **Multi-language Support**: Easy to use from any programming language
-   **Flexible SQL Queries**: Support for complex SQL operations including joins, aggregations, and subqueries
-   **Query Parameter Support**: Easy filtering, sorting, and pagination through URL parameters
-   **Transaction Support**: Atomic operations for data integrity
-   **Dynamic Query Building**: API for constructing complex queries programmatically
-   **Raw SQL Access**: Direct SQL execution for advanced use cases

## Installation

```bash
npm install @thoughtpivot/scribe
# or
yarn add @thoughtpivot/scribe
```

This package was previously published as `@spytech/scribe`.

`@thoughtpivot/scribe` is the published npm package (shipping `scribe` and `scribe-bun`), and `raku/` contains the standalone Raku distribution (`scribe-raku`). Together Scribe ships three runtimes:

-   **`scribe`** — Node server. Cluster mode: the primary creates the database, then forks one worker per CPU and replaces a worker that exits.
-   **`scribe-bun`** — one Bun process (`#!/usr/bin/env bun`). `Bun.serve` handles the same core routes and adds `GET /healthz`.
-   **`scribe-raku`** — native Raku server (`raku/bin/scribe-raku`, built on Cro::HTTP, DB::Pg, and Redis). Drop-in replacement serving the same HTTP API, `GET /healthz`, Postgres tables, and Redis schema cache.

How to run each, and the shared environment variables and options, are in [Three runtimes](#three-runtimes), [Bun runtime](#bun-runtime), and [Raku runtime](#raku-runtime). The same split in [Flight](https://github.com/thoughtpivot/flight#bun-runtime) is the model for these docs.

## Requirements

-   **Node.js** `^20.19 || >=22.12` (the `scribe` binary; this matches `engines` in `package.json`)
-   **[Bun](https://bun.sh)** (the `scribe-bun` binary and `npm run test:bun`)
-   **[Rakudo](https://rakudo.org)** (`raku` 6.d), `zef`, and `libpq` (the `scribe-raku` binary in `raku/` and `zef test ./raku`)
-   **PostgreSQL**
-   **Redis** (schema cache on all runtimes; `GET /healthz` on Bun and Raku requires Postgres and Redis)

## Three runtimes

`scribe` (Node/Express) and `scribe-bun` (Bun) share `src/core.ts` in the npm package. `scribe-raku` is a native Raku distribution under [`raku/`](raku/) built on Cro::HTTP, DB::Pg, and Redis. All three load the same `SCRIBE_APP_*` environment variables and CLI flags and talk to the same Postgres tables and Redis schema cache, so one database can be served by any runtime.

| | `scribe` | `scribe-bun` | `scribe-raku` |
| --- | --- | --- | --- |
| Runtime | Node, `node:cluster` | Single Bun process | Single Raku (Rakudo / MoarVM) process |
| HTTP | Express | `Bun.serve` | `Cro::HTTP::Server` |
| Postgres / Redis | `pg-promise`, `redis` | `pg-promise`, `redis` | `DB::Pg`, `Redis` |
| Process model | Primary plus one worker per CPU; a worker that exits is forked again | One process, no cluster | One async Cro process |
| Production logs | `--mode production` writes `{home}/logs/{name}.{pid}.json` | Startup line on stdout | Startup line on stdout |
| Health | Workers accept traffic on `--port` | `GET /healthz` | `GET /healthz` |

### Run `scribe`

After `npm install @thoughtpivot/scribe`, the binary is `node_modules/.bin/scribe` (`dist/scribe.cli.js`):

```bash
SCRIBE_APP_DB_HOST=localhost \
SCRIBE_APP_DB_USER=your_user \
SCRIBE_APP_DB_PASS=your_password \
SCRIBE_APP_DB_NAME=your_database \
npx scribe --port 1337 --mode development
```

`package.json` scripts:

```json
{
    "scripts": {
        "start": "scribe"
    }
}
```

One-shot, without adding the dependency to the app:

```bash
npx --yes --package=@thoughtpivot/scribe -- scribe --mode development
```

Global install (optional): `npm install -g @thoughtpivot/scribe`, then run `scribe` from your PATH.

From a clone of this repo, the published `scribe` bin is the TypeScript build. `npm start` runs `src/scribe.cli.ts` under `ts-node`. `npm run build` writes `dist/`, and `node dist/scribe.cli.js` is the same binary the package publishes.

### Run `scribe-bun`

Bun must be on your PATH. The installed bin is `scribe-bun`:

```bash
SCRIBE_APP_DB_HOST=localhost \
SCRIBE_APP_DB_USER=your_user \
SCRIBE_APP_DB_PASS=your_password \
SCRIBE_APP_DB_NAME=your_database \
scribe-bun --port 1337 --mode development
```

`npx` works when Bun is installed, because the bin's shebang is `#!/usr/bin/env bun`:

```bash
npx --yes --package=@thoughtpivot/scribe -- scribe-bun --mode development
```

From a clone of this repo:

```bash
bun src/bun/server.ts --port 1337 --mode development
```

### Run `scribe-raku`

Rakudo (`raku`), `zef`, and `libpq` must be installed. From a clone of this repo:

```bash
zef install --deps-only ./raku

SCRIBE_APP_DB_HOST=localhost \
SCRIBE_APP_DB_USER=your_user \
SCRIBE_APP_DB_PASS=your_password \
SCRIBE_APP_DB_NAME=your_database \
raku -I raku/lib raku/bin/scribe-raku --port 1337 --mode development
```

Or install locally so `scribe-raku` is on your PATH:

```bash
zef install ./raku
scribe-raku --port 1337 --mode development
```

All three commands create `SCRIBE_APP_DB_NAME` at startup when the database is not already there.

`npm test` builds, then runs the shared route suite, schema discovery tests, and migration runner tests with `node --test` against the Express `scribe` server. `npm run test:bun` runs those same files with `bun test` against `scribe-bun`, plus the Bun-only checks in `src/bun`. `zef test ./raku` runs the Raku-native unit and integration tests.

A language-neutral HTTP conformance suite (`test/conformance/http-conformance.test.mjs`) runs the same HTTP cases against all three runtimes:

```bash
npm run test:conformance:node
npm run test:conformance:bun
npm run test:conformance:raku
npm run test:conformance:cross
```

### Environment variables and options

Scribe loads a `.env` file from the current working directory (`dotenv`). The option parser reads variables prefixed with `SCRIBE_APP_` (yargs `.env("SCRIBE_APP")`). A command-line flag overrides the matching variable. The default applies when neither is set.

| CLI | Environment variable | Default | Use |
| --- | --- | --- | --- |
| `--name`, `-n` | `SCRIBE_APP_NAME` | `HOSTNAME`, or `localhost` | Process name. In production, Node log files use this name. |
| `--mode`, `-m` | `SCRIBE_APP_MODE` | `NODE_ENV`, or `development` | `production` enables the Node file logger. |
| `--home`, `-h` | `SCRIBE_APP_HOME` | current working directory | Root for `logs/` and `cache/` on the Node server. |
| `--app_home`, `--app-home` | `SCRIBE_APP_APP_HOME` | `.` | Application root scanned for `**/*.schema.json`. This is separate from `--home`. |
| `--exclude_paths`, `--exclude-paths` | `SCRIBE_EXCLUDE_PATHS` | empty | Directories under `--app_home` to skip while discovering schemas. Repeat the flag, or separate entries with commas. |
| `--port`, `-p` | `SCRIBE_APP_PORT` | `1337` | HTTP listen port. |
| `--db-host` | `SCRIBE_APP_DB_HOST` | `localhost` | Postgres host. |
| `--db-port` | `SCRIBE_APP_DB_PORT` | `5432` | Postgres port. |
| `--db-user` | `SCRIBE_APP_DB_USER` | empty | Postgres user. |
| `--db-pass` | `SCRIBE_APP_DB_PASS` | empty | Postgres password. |
| `--db-name` | `SCRIBE_APP_DB_NAME` | `scribe` | Database name. Created at startup when it is missing. |
| `--use-ssl` | `SCRIBE_APP_USE_SSL` | `false` | Postgres SSL (`rejectUnauthorized: false`). |
| `--use-iam-connection` | `SCRIBE_APP_USE_IAM_CONNECTION` | `false` | RDS IAM auth token as the password, with SSL. |
| `--redis-host` | `SCRIBE_APP_REDIS_HOST` | `127.0.0.1` | Redis host for the schema cache. |
| `--redis-port` | `SCRIBE_APP_REDIS_PORT` | `6379` | Redis port. |
| `--redis-schema-db` | `SCRIBE_APP_REDIS_SCHEMA_DB` | `1` | Redis logical database for schemas. |
| `--redis-reconnect-timeout` | `SCRIBE_APP_REDIS_RECONNECT_TIMEOUT` | `5000` | Redis connect timeout, in milliseconds. |
| `--payload-limit` | `SCRIBE_APP_PAYLOAD_LIMIT` | `50mb` | JSON body limit (`b`, `kb`, `mb`, `gb`). |
| `--schema-base-url` | `SCRIBE_APP_SCHEMA_BASE_URL` | unset | Base URL for schema lookup. |
| `--require-schema` | `SCRIBE_APP_REQUIRE_SCHEMA` | `false` | Fail a write when a schema cannot be loaded. |

Camel-case flags (`--dbHost`, `--schemaBaseUrl`, and the rest) are the same options as the kebab-case names above. `--app_home` and `--exclude_paths` are the Flight-style names; `--app-home` and `--exclude-paths` are the kebab-case aliases.

The option parser also maps `SCRIBE_APP_EXCLUDE_PATHS` onto `--exclude_paths`. `SCRIBE_EXCLUDE_PATHS` is merged with that list, CLI values first. Both accept a comma-separated list.

### Schema lookup

Schema lookup is part of either server. Pass the same flags to `scribe` and to `scribe-bun`. On a write, both do this:

1. If a discovered `*.schema.json` matches the component key, use that file. Discovery runs at startup from `--app_home` (default `.`) with fast-glob `**/*.schema.json`. `node_modules` and `.git` are skipped. `--exclude_paths` / `SCRIBE_EXCLUDE_PATHS` skip more directories under that root.
2. Otherwise read the component key from Redis (`--redis-host`, `--redis-port`, `--redis-schema-db`).
3. On a cache miss, if `--schema-base-url` is set, request `{schemaBaseUrl}/{component}/schema`.
4. When no schema is found and `--require-schema` is false, use the built-in default schema.

The component key comes from the schema path. A file named the same as its parent directory drops that repeated segment. When the path contains a `components` directory, the key is everything after the last one, so subcomponents stay nested. Casing is unchanged, and it matches the schema name on the write route (`POST /Users`, `POST /Users/Profile`).

| File under `--app_home` | Component key |
| --- | --- |
| `components/Users/Users.schema.json` | `Users` |
| `components/Users/Profile/Profile.schema.json` | `Users/Profile` |
| `components/Users/Profile.schema.json` | `Users/Profile` |

Example, either binary:

```bash
scribe --app_home . --exclude_paths vendor --exclude_paths tmp --schema-base-url http://your-schema-server
scribe-bun --app_home . --exclude_paths vendor,tmp --schema-base-url http://your-schema-server
```

`SCRIBE_EXCLUDE_PATHS` is the same exclude list:

```bash
SCRIBE_EXCLUDE_PATHS=vendor,tmp scribe --app_home /path/to/app
SCRIBE_EXCLUDE_PATHS=vendor,tmp scribe-bun --app_home /path/to/app
```

A discovered file wins over `--schema-base-url`. Components with no schema file still use the remote lookup, then the built-in default, as before.

### Migrations

Both servers share one runner, `runMigrations`, from core. It does not import Express.

The runner scans a directory for `*.migration.ts`, `*.migration.js`, and `*.migration.mjs`. It applies pending files in filename order. Each file exports `up(db)`. After `up` succeeds, the runner records that filename in `scribe_migrations`. The filename is the primary key. A later run skips every filename already stored, so it applies zero of those migrations. The table does not store a package version.

Or with the environment variable:

```bash
SCRIBE_APP_SCHEMA_BASE_URL=http://your-schema-server SCRIBE_APP_REQUIRE_SCHEMA=true scribe
SCRIBE_APP_SCHEMA_BASE_URL=http://your-schema-server SCRIBE_APP_REQUIRE_SCHEMA=true scribe-bun
```

## Bun runtime

`scribe-bun` is the Bun entry. `npx scribe` stays the Node server. From an installed package:

```bash
scribe-bun
```

From a clone of this repo:

```bash
bun src/bun/server.ts
```

The Bun server uses `Bun.serve` and loads that TypeScript file directly. It serves the same core routes as the Express transport, in one process, and adds `GET /healthz`.

`GET /healthz` checks Postgres and Redis. Both have to accept a command. A healthy process returns HTTP 200:

```json
{ "status": "healthy", "db": "up", "redis": "up" }
```

If either check fails, the response is HTTP 503. `status` is `unhealthy`, and `db` and `redis` are each `up` or `down`.

Every `SCRIBE_APP_*` variable and CLI flag in [Three runtimes](#three-runtimes) applies here, including schema lookup. Bun does not read a second configuration file.

`npm run test:bun` runs `bun test` on `src/routes.test.ts`, `src/schema-discovery.test.ts`, `src/migrations.test.ts`, and `src/bun`. `npm test` runs the route, schema discovery, and migration files on Node after the TypeScript build.

## Raku runtime

`scribe-raku` is a self-contained Raku distribution under [`raku/`](raku/) with its own `META6.json` (`Scribe`, versioned alongside `@thoughtpivot/scribe`). It is built on `Cro::HTTP`, `DB::Pg`, `Redis`, and `JSON::Fast`.

From a clone of this repo:

```bash
zef install --deps-only ./raku
raku -I raku/lib raku/bin/scribe-raku --port 1337
```

Every `SCRIBE_APP_*` variable, `.env` setting, and CLI flag in [Three runtimes](#three-runtimes) applies here, including `--app_home` schema discovery, `--exclude_paths`, `--schema-base-url`, `--require-schema`, and `--payload-limit`.

-   Serves the same component and subcomponent HTTP API, `POST /sql`, version history (`/history`), Time Machine, and recursive relationships (`parents`, `children`, `referenceComponent`).
-   Exposes `GET /healthz` with the same `200` / `503` Postgres + Redis contract as `scribe-bun`.
-   Uses the same PostgreSQL tables (`<component>`, `<component>_history`, `scribe_migrations`) and Redis logical DB (`SCRIBE_APP_REDIS_SCHEMA_DB`, default `1`), with wire-compatible `diff-match-patch` history patches so records and history can be read and updated across Node, Bun, and Raku.
-   Includes `Scribe::Migrations` supporting `.migration.raku`, `.migration.rakumod`, and `.migration.sql` files recorded in `scribe_migrations`.

See [`raku/README.md`](raku/README.md) for Raku-specific details, testing, known differences, and manual `fez` publishing instructions.

## Usage Examples

### TypeScript with Axios

```typescript
import axios from "axios"

const scribeClient = axios.create({
    baseURL: "http://localhost:1337"
})

// Create a new record
const createUser = async () => {
    const response = await scribeClient.post("/users", {
        name: "John Doe",
        email: "john@example.com",
        age: 30
    })
    return response.data
}

// Get a record by ID
const getUser = async (id: string) => {
    const response = await scribeClient.get(`/users/${id}`)
    return response.data
}

// Get all records with filtering
const getUsers = async () => {
    const response = await scribeClient.get("/users/all", {
        params: {
            filter: JSON.stringify({
                age: [25, 30, 35]
            })
        }
    })
    return response.data
}

// Update a record
const updateUser = async (id: string, data: any) => {
    const response = await scribeClient.put(`/users/${id}`, data)
    return response.data
}

// Get history of a record
const getUserHistory = async (id: string) => {
    const response = await scribeClient.get(`/users/${id}/history`)
    return response.data
}
```

### Go with net/http

```go
package main

import (
    "bytes"
    "encoding/json"
    "fmt"
    "io"
    "net/http"
)

type User struct {
    Name  string `json:"name"`
    Email string `json:"email"`
    Age   int    `json:"age"`
}

func createUser(user User) (*User, error) {
    data, err := json.Marshal(user)
    if err != nil {
        return nil, err
    }

    resp, err := http.Post("http://localhost:1337/users", "application/json", bytes.NewBuffer(data))
    if err != nil {
        return nil, err
    }
    defer resp.Body.Close()

    var result User
    if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
        return nil, err
    }

    return &result, nil
}

func getUser(id string) (*User, error) {
    resp, err := http.Get(fmt.Sprintf("http://localhost:1337/users/%s", id))
    if err != nil {
        return nil, err
    }
    defer resp.Body.Close()

    var result []User
    if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
        return nil, err
    }

    if len(result) == 0 {
        return nil, fmt.Errorf("user not found")
    }

    return &result[0], nil
}

func getUsers() ([]User, error) {
    filter := map[string][]int{"age": {25, 30, 35}}
    filterJSON, err := json.Marshal(filter)
    if err != nil {
        return nil, err
    }

    resp, err := http.Get(fmt.Sprintf("http://localhost:1337/users/all?filter=%s", string(filterJSON)))
    if err != nil {
        return nil, err
    }
    defer resp.Body.Close()

    var result []User
    if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
        return nil, err
    }

    return result, nil
}
```

### Python with requests

```python
import requests
import json

class ScribeClient:
    def __init__(self, base_url="http://localhost:1337"):
        self.base_url = base_url

    def create_user(self, user_data):
        response = requests.post(
            f"{self.base_url}/users",
            json=user_data
        )
        return response.json()

    def get_user(self, user_id):
        response = requests.get(f"{self.base_url}/users/{user_id}")
        return response.json()

    def get_users(self, filter_data=None):
        params = {}
        if filter_data:
            params['filter'] = json.dumps(filter_data)

        response = requests.get(
            f"{self.base_url}/users/all",
            params=params
        )
        return response.json()

    def update_user(self, user_id, user_data):
        response = requests.put(
            f"{self.base_url}/users/{user_id}",
            json=user_data
        )
        return response.json()

    def get_user_history(self, user_id):
        response = requests.get(f"{self.base_url}/users/{user_id}/history")
        return response.json()

# Usage example
client = ScribeClient()

# Create a user
user = client.create_user({
    "name": "John Doe",
    "email": "john@example.com",
    "age": 30
})

# Get user by ID
user_data = client.get_user(user[0]["id"])

# Get users with filter
users = client.get_users({"age": [25, 30, 35]})

# Update user
updated_user = client.update_user(user[0]["id"], {
    "name": "John Doe",
    "email": "john@example.com",
    "age": 31
})

# Get user history
history = client.get_user_history(user[0]["id"])
```

## Advanced Features

### Time Machine

Scribe supports viewing data as it existed at any point in time:

```typescript
// Get data as it existed at a specific timestamp
const getHistoricalData = async (id: string, timestamp: string) => {
    const response = await scribeClient.get(`/users/${id}`, {
        params: {
            timeMachine: JSON.stringify({
                key: "updatedAt",
                timestamp: timestamp
            })
        }
    })
    return response.data
}
```

### Relationships

Scribe supports querying related data:

```typescript
// Get parent records
const getParentRecords = async (id: string) => {
    const response = await scribeClient.get(`/users/${id}`, {
        params: {
            parents: "parentId"
        }
    })
    return response.data
}

// Get child records
const getChildRecords = async (id: string) => {
    const response = await scribeClient.get(`/users/${id}`, {
        params: {
            children: "parentId"
        }
    })
    return response.data
}
```

### Reference lookups

A reference is a record id held in an array under `data` in another component's record. A reference lookup returns the records of one component that hold a given record's id. Read the referenced record with `referenceComponent`, and optionally `referencePath`:

```typescript
// Which Team records list user 5 in data.users?
const getTeamsOfUser = async (id: string) => {
    const response = await scribeClient.get(`/user/${id}`, {
        params: {
            referenceComponent: "Team"
        }
    })
    return response.data
}
```

-   `referenceComponent` is the component whose records hold the references.
-   `referencePath` is the key that holds the array, below `data`. A dotted path such as `meta.notes` reads `data.meta.notes`. It defaults to the plural of the looked-up component's name, so `/user/5` reads `data.users`.
-   The id matches as a string, and also as a number when it is all digits. A record that stores `5` and one that stores `"5"` both match.
-   A record where the path holds a scalar or an object doesn't match. It doesn't fail the request.
-   Each matching record comes back once, with only its own columns, ordered by `id`.
-   `referenceComponent` can't be combined with `parents` or `children`. Scribe answers 400.

Without an index the lookup scans the whole component table. Flag the reference path in the referencing component's schema with `"x-scribe-index": "gin"` (see [Indexes](#indexes)) and the lookup uses the index. For a `Team` whose `data.users` holds user ids, the index is `team_data_users_gin_idx`. A top-level `gin` on `data` doesn't serve this lookup, because the expressions differ.

Upgrading from an earlier version changes these responses:

-   A record that lists the same id twice is returned once. It used to come back once per match.
-   The extra `value` column is gone.
-   Rows are ordered by `id`.
-   A scalar or an object at the reference path no longer returns a 500.
-   Ids stored as strings now match, and a non-numeric id no longer returns a 500.

Check your clients before you upgrade, especially any that read `value` or rely on a record repeating.

### SQL Queries

Scribe provides a direct SQL endpoint for advanced querying capabilities. All queries are executed against PostgreSQL 9.x and above:

```typescript
// Execute a custom SQL query
const executeSqlQuery = async (query: string) => {
    const response = await scribeClient.post("/sql", {
        query: query
    })
    return response.data
}

// Example: Basic JOIN query (compatible with all PostgreSQL versions)
const getUsersWithOrders = async () => {
    const query = `
        SELECT u.*, o.*
        FROM users u
        LEFT JOIN orders o ON u.id = o.user_id
        WHERE o.status = 'completed'
        ORDER BY u.created_at DESC
    `
    return executeSqlQuery(query)
}

// Example: Aggregation with GROUP BY (compatible with all PostgreSQL versions)
const getOrderStats = async () => {
    const query = `
        SELECT 
            user_id,
            COUNT(*) as total_orders,
            SUM(amount) as total_amount,
            AVG(amount) as average_order_value
        FROM orders
        WHERE status = 'completed'
        GROUP BY user_id
        HAVING COUNT(*) > 5
        ORDER BY total_amount DESC
    `
    return executeSqlQuery(query)
}

// Example: Window functions (available in PostgreSQL 9.0+)
const getTopCustomers = async () => {
    const query = `
        SELECT 
            u.name,
            u.email,
            COUNT(o.id) as order_count,
            SUM(o.amount) as total_spent,
            ROW_NUMBER() OVER (ORDER BY SUM(o.amount) DESC) as rank
        FROM users u
        JOIN orders o ON u.id = o.user_id
        WHERE o.status = 'completed'
        GROUP BY u.id, u.name, u.email
        ORDER BY total_spent DESC
        LIMIT 10
    `
    return executeSqlQuery(query)
}

// Example: Common Table Expression (CTE) with recursive query (available in PostgreSQL 8.4+)
const getOrderHierarchy = async (orderId: string) => {
    const query = `
        WITH RECURSIVE order_tree AS (
            -- Base case: get the initial order
            SELECT 
                id,
                parent_order_id,
                amount,
                1 as level
            FROM orders
            WHERE id = $1
            
            UNION ALL
            
            -- Recursive case: get child orders
            SELECT 
                o.id,
                o.parent_order_id,
                o.amount,
                ot.level + 1
            FROM orders o
            JOIN order_tree ot ON o.parent_order_id = ot.id
        )
        SELECT * FROM order_tree
        ORDER BY level, id
    `
    return executeSqlQuery(query)
}

// Example: JSON operations (available in PostgreSQL 9.2+)
const getProductDetails = async () => {
    const query = `
        SELECT 
            p.id,
            p.name,
            p.price,
            p.metadata->>'category' as category,
            p.metadata->>'brand' as brand,
            (p.metadata->>'rating')::float as rating
        FROM products p
        WHERE p.metadata->>'category' = 'electronics'
        AND (p.metadata->>'rating')::float >= 4.5
        ORDER BY rating DESC
    `
    return executeSqlQuery(query)
}

// Example: Date/Time operations (compatible with all PostgreSQL versions)
const getRecentActivity = async () => {
    const query = `
        SELECT 
            u.name,
            o.id as order_id,
            o.created_at,
            EXTRACT(EPOCH FROM (o.created_at - NOW())) / 3600 as hours_ago
        FROM users u
        JOIN orders o ON u.id = o.user_id
        WHERE o.created_at >= NOW() - INTERVAL '7 days'
        ORDER BY o.created_at DESC
    `
    return executeSqlQuery(query)
}
```

> **Note**: The SQL endpoint should only be used in trusted environments as it provides direct database access. Make sure to:
>
> -   Properly validate and sanitize any user input before using it in queries
> -   Use parameterized queries to prevent SQL injection
> -   Consider query performance and add appropriate indexes
> -   Test queries against your specific PostgreSQL version

## API Endpoints

-   `GET /healthz` - Bun (`scribe-bun`) and Raku (`scribe-raku`) servers. `200` when Postgres and Redis are up; `503` otherwise. See [Bun runtime](#bun-runtime) and [Raku runtime](#raku-runtime).
-   `POST /:component` - Create a new record
-   `GET /:component/:id` - Get a record by ID
-   `GET /:component/all` - Get all records
-   `PUT /:component/:id` - Update a record
-   `DELETE /:component/:id` - Delete a record
-   `GET /:component/:id/history` - Get record history
-   `DELETE /:component/all` - Delete all records
-   `DELETE /:component` - Drop the component table

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
