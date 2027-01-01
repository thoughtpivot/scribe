# Scribe (Raku runtime — `scribe-raku`)

Native Raku runtime for [Scribe](https://github.com/thoughtpivot/scribe), built on [Cro::HTTP](https://cro.raku.org/), [DB::Pg](https://github.com/CurtTilmes/raku-db-pg), and [Redis](https://github.com/raku-community-modules/Redis).

`scribe-raku` is a drop-in replacement for the Node (`scribe`) and Bun (`scribe-bun`) servers:

- Identical HTTP API for components and subcomponents, plus `GET /healthz`
- Same `SCRIBE_APP_*` environment variables, `.env` loading, and CLI flags (`--app_home`, `--exclude_paths`, `--schema-base-url`, `--require-schema`, `--db-*`, `--redis-*`, `--payload-limit`, etc.)
- Startup `**/*.schema.json` discovery under `--app_home` and Draft-07 JSON Schema validation
- Same PostgreSQL table layout (`<component>`, `<component>_history`, `scribe_migrations`) and Redis schema cache layout (logical DB 1, keyed by component name) so one database can be served interchangeably by Node, Bun, and Raku
- Built-in version history (`diff-match-patch` wire-compatible with Node/Bun), Time Machine queries, recursive `parents` / `children` and `referenceComponent` relationships, `filter` / `filter2` / `groupBy`, raw `/sql`, and transactional migrations

## Requirements

- [Rakudo](https://rakudo.org/) (`raku` 6.d) and [zef](https://github.com/ugexe/zef)
- `libpq` (`libpq-dev` on Debian/Ubuntu, `libpq` on macOS/Homebrew) and OpenSSL headers (`libssl-dev`)
- PostgreSQL (12+)
- Redis (7+)

## Install and Run

From a clone of `thoughtpivot/scribe`:

```bash
zef install --deps-only ./raku

SCRIBE_APP_DB_HOST=127.0.0.1 \
SCRIBE_APP_DB_USER=postgres \
SCRIBE_APP_DB_PASS=postgres \
SCRIBE_APP_DB_NAME=scribe \
SCRIBE_APP_REDIS_HOST=127.0.0.1 \
raku -I raku/lib raku/bin/scribe-raku --port 1337 --mode development
```

Or install the distribution locally so `scribe-raku` is on your `PATH`:

```bash
zef install ./raku
scribe-raku --port 1337 --mode development
```

On startup, `scribe-raku` calls `try-create-db` to create `SCRIBE_APP_DB_NAME` if it does not yet exist, flushes the Redis schema cache database, scans `--app_home` for `**/*.schema.json`, and binds Cro's HTTP server.

## Migrations

`Scribe::Migrations` shares the exact same `scribe_migrations(filename text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())` table as the Node and Bun runtimes.

It discovers `*.migration.raku`, `*.migration.rakumod` (exporting `sub up($db)`), and `*.migration.sql` files sorted by filename, skips already-recorded filenames, and runs each pending migration inside a PostgreSQL transaction.

```raku
use Scribe::Config;
use Scribe::Core;

my $core = Scribe::Core.new(config => Scribe::Config.from-env-and-args());
my %result = $core.run-migrations('./migrations');
say "Applied: ", %result<applied>;
$core.close;
```

## Testing

Run the Raku-native unit and integration test suite (requires Postgres and Redis running):

```bash
SCRIBE_APP_DB_HOST=127.0.0.1 \
SCRIBE_APP_DB_USER=postgres \
SCRIBE_APP_DB_PASS=postgres \
SCRIBE_APP_REDIS_HOST=127.0.0.1 \
zef test ./raku
```

Run the shared language-neutral HTTP conformance suite from the repository root:

```bash
npm run test:conformance:raku
npm run test:conformance:cross
```

## Publishing to the Raku Ecosystem (Manual)

This distribution is versioned alongside `@thoughtpivot/scribe` (`version` in `raku/META6.json`). Publishing to the Raku ecosystem via `fez` is performed manually by a maintainer with a `fez` account (no automated publishing secrets are configured in CI):

1. Ensure `raku/META6.json` `"version"` matches the release version in root `package.json`.
2. Run the full test suite (`zef test ./raku` and `npm run test:conformance:raku`).
3. Install `fez` if needed (`zef install fez`) and authenticate (`fez login`).
4. Verify the distribution metadata and upload from the `raku/` directory:

```bash
cd raku
fez checkbuild
fez upload
```

## Known Differences vs Node (`scribe`)

- **Process model**: `scribe-raku` runs as a single Cro asynchronous process on MoarVM's thread pool (like `scribe-bun`), rather than `node:cluster` multi-process forking.
- **Production file logging**: Like `scribe-bun`, `scribe-raku` logs startup and diagnostic output to stdout/stderr rather than writing `express-bunyan-logger` rotating JSON log files under `{home}/logs/`.
- **AWS RDS IAM signing (`--use-iam-connection`)**: Enables Postgres SSL (`sslmode=require`), but does not currently bundle an AWS SDK SigV4 RDS token signer; supply a pre-generated token via `SCRIBE_APP_DB_PASS` or connect with standard Postgres credentials/SSL.
- **Health endpoint**: Like `scribe-bun`, `scribe-raku` exposes `GET /healthz` returning `200` when both Postgres and Redis respond and `503` otherwise.
- **Conflict responses on relationship queries**: Rejecting mutually exclusive `parents` + `children` or `parents`/`children` + `referenceComponent` returns HTTP `400` cleanly without crashing a worker (matching `scribe-bun`).

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
