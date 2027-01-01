/**
 * Shared route suite for both Scribe servers.
 *
 * `npm test` runs the compiled file on Node against the Express `scribe` server.
 * `npm run test:bun` runs this source on Bun against `scribe-bun`.
 * Cases here are transport-agnostic (core CRUD, filters, schema reload, schema discovery, schema apply, and `SCRIBE_APP` options).
 * Bun-only coverage stays in `src/bun`: `GET /healthz` and dependency probes.
 * GET requests that carry a JSON body are Express-only. `Bun.serve` does not expose that body.
 */
import { DateTime } from "luxon"
import assert from "node:assert/strict"
import { randomBytes } from "node:crypto"
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import http, { type Server } from "node:http"
import { tmpdir } from "node:os"
import { dirname, join } from "node:path"
import { after, before, describe, it } from "node:test"
import { fileURLToPath } from "node:url"
import pgPromise from "pg-promise"

import { collectIndexSpecs, jsonPath } from "./indexes.js"

process.env.SCRIBE_APP_DB_HOST ??= "127.0.0.1"
process.env.SCRIBE_APP_DB_PORT ??= "5432"
process.env.SCRIBE_APP_DB_USER ??= "postgres"
process.env.SCRIBE_APP_DB_PASS ??= "postgres"
process.env.SCRIBE_APP_DB_NAME ??= "scribe_routes_test"
process.env.SCRIBE_APP_REDIS_HOST ??= "127.0.0.1"
process.env.SCRIBE_APP_REDIS_PORT ??= "6379"
process.env.SCRIBE_APP_PORT ??= "0"

const schemaPath = join(dirname(fileURLToPath(import.meta.url)), "default.table.schema.json")
const created = DateTime.utc().minus({ days: 1 }).toISO()
const modified = DateTime.utc().toISO()
const transport = runningOnBun() ? "scribe-bun" : "scribe"
const expressOnlyGetBody = runningOnBun() ? "Express only: Bun.serve does not expose a GET body" : false
const original = {
    data: {
        something: "somethingstring",
        ids: [1, 3, 5]
    },
    date_created: created,
    date_modified: modified,
    created_by: 2,
    modified_by: 2
}

let endpoint = ""
let stop: (() => Promise<void>) | undefined

interface TableSchema {
    required: string[]
    properties: Record<string, { type: string }>
}

interface Started {
    url: string
    close: () => Promise<void>
}

/**
 *
 * @param data
 * @param extra
 */
function row(data: Record<string, unknown>, extra: Record<string, unknown> = {}): Array<Record<string, unknown>> {
    return [
        {
            id: 1,
            data,
            date_created: created,
            date_modified: modified,
            created_by: 2,
            modified_by: 2,
            ...extra
        }
    ]
}

/**
 *
 */
function runningOnBun(): boolean {
    return "Bun" in globalThis
}

/**
 *
 * @param schema
 */
async function start(schema?: TableSchema): Promise<Started> {
    if (runningOnBun()) {
        const specifier = "./bun/server.js"
        const { openScribe } = (await import(specifier)) as {
            openScribe: (
                schemaOverride?: TableSchema,
                listen?: { port?: number; hostname?: string }
            ) => Promise<{ port: number; stop: (closeActiveConnections?: boolean) => Promise<void> }>
        }

        const server = await openScribe(schema, { port: 0, hostname: "127.0.0.1" })

        return {
            url: `http://127.0.0.1:${server.port}`,
            close: () => server.stop(true)
        }
    }

    const { createServer } = await import("./scribe.js")
    const server = await createServer(schema)
    await waitUntilListening(server)
    const address = server.address()

    if (address === null || typeof address === "string") throw new Error("scribe did not bind a TCP port")

    const host = address.address === "::" || address.address === "0.0.0.0" ? "127.0.0.1" : address.address

    return {
        url: `http://${host}:${address.port}`,
        close: () =>
            new Promise((resolve, reject) => {
                server.close((err) => (err ? reject(err) : resolve()))
            })
    }
}

/**
 *
 * @param server
 */
function waitUntilListening(server: Server): Promise<void> {
    if (server.listening) return Promise.resolve()

    return new Promise((resolve) => {
        server.once("listening", () => resolve())
    })
}

/**
 *
 * @param schema
 */
async function boot(schema?: TableSchema): Promise<void> {
    if (stop) {
        await stop()
        stop = undefined
    }

    const started = await start(schema)
    endpoint = started.url
    stop = started.close
}

/**
 *
 * @param text
 */
function parseBody(text: string): unknown {
    if (text.length === 0) return text

    try {
        return JSON.parse(text)
    } catch {
        return text
    }
}

/**
 *
 * @param method
 * @param path
 * @param body
 */
async function call(method: string, path: string, body?: unknown): Promise<{ status: number; json: unknown }> {
    // Node and Bun fetch both reject a GET body. The suite still sends one, matching the old chai-http cases.
    if (body !== undefined && method === "GET") return callGetWithBody(path, body)

    const response = await fetch(`${endpoint}${path}`, {
        method,
        headers: body === undefined ? undefined : { "content-type": "application/json" },
        body: body === undefined ? undefined : JSON.stringify(body)
    })

    const text = await response.text()

    return { status: response.status, json: parseBody(text) }
}

/**
 *
 * @param path
 * @param body
 */
function callGetWithBody(path: string, body: unknown): Promise<{ status: number; json: unknown }> {
    const payload = JSON.stringify(body)
    const url = new URL(path, endpoint)

    return new Promise((resolve, reject) => {
        const req = http.request(
            {
                hostname: url.hostname,
                port: url.port,
                path: `${url.pathname}${url.search}`,
                method: "GET",
                headers: {
                    "content-type": "application/json",
                    "content-length": Buffer.byteLength(payload)
                }
            },
            (response) => {
                const chunks: Buffer[] = []
                response.on("data", (chunk: Buffer) => chunks.push(chunk))
                response.on("end", () => {
                    const text = Buffer.concat(chunks).toString("utf8")
                    resolve({ status: response.statusCode ?? 0, json: parseBody(text) })
                })
            }
        )

        req.on("error", reject)
        req.end(payload)
    })
}

describe(`Scribe routes (${transport})`, { concurrency: false }, () => {
    before(async () => {
        const { tryCreateDb } = await import("./core.js")
        await tryCreateDb()
        await boot()
    })

    after(async () => {
        await stop?.()
        stop = undefined
    })

    it("reads SCRIBE_APP database and Redis options", async () => {
        const { argv } = await import("./core.js")
        assert.equal(argv.dbHost, process.env.SCRIBE_APP_DB_HOST)
        assert.equal(Number(argv.dbPort), Number(process.env.SCRIBE_APP_DB_PORT))
        assert.equal(argv.dbUser, process.env.SCRIBE_APP_DB_USER)
        assert.equal(argv.dbName, process.env.SCRIBE_APP_DB_NAME)
        assert.equal(argv.redisHost, process.env.SCRIBE_APP_REDIS_HOST)
        assert.equal(Number(argv.redisPort), Number(process.env.SCRIBE_APP_REDIS_PORT))
    })

    it("Checks that server is running", async () => {
        const res = await call("GET", "/")
        assert.equal(res.status, 200)
    })

    it("DEL component table", async () => {
        const res = await call("DELETE", "/testComponent")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, [])
    })

    it("DEL subcomponent table", async () => {
        const res = await call("DELETE", "/testComponent/sub")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, [])
    })

    it("POST to component", async () => {
        const res = await call("POST", "/testComponent", original)
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("indexes history foreignKey on the first write", async () => {
        const res = await call("POST", "/sql", {
            query: "SELECT indexname, indexdef FROM pg_indexes WHERE tablename = 'testcomponent_history' AND indexname = 'testcomponent_history_foreignkey_idx'"
        })
        const rows = res.json as Array<{ indexname: string; indexdef: string }>

        assert.equal(rows.length, 1)
        assert.match(rows[0].indexdef, /USING btree \(foreignkey\)/)
        assert.doesNotMatch(rows[0].indexdef, /UNIQUE/)
    })

    it("GET all entries", async () => {
        const res = await call("GET", "/testComponent/all")
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET all entries with query filter", async () => {
        const res = await call("GET", "/testComponent/all?filter[created_by][0]=2")
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET all entries with query filter2 is one of", async () => {
        const res = await call("GET", "/testComponent/all?filter2[id][0]=is%20one%20of&filter2[id][1][0]=1")
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET all entries with query filter2 is one of nested", async () => {
        const res = await call("GET", "/testComponent/all?filter2[data.something][0]=is%20one%20of&filter2[data.something][1]=somethingstring")
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET all entries with query filter2 contains", async () => {
        const res = await call("GET", "/testComponent/all?filter2[data.ids][0]=contains&filter2[data.ids][1][0]=3")
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET all entries with query filter expect none", { skip: expressOnlyGetBody }, async () => {
        const res = await call("GET", "/testComponent/all", { filter: { created_by: [3] } })
        assert.deepStrictEqual(res.json, [])
    })

    it("GET all entries with body filter", { skip: expressOnlyGetBody }, async () => {
        const res = await call("GET", "/testComponent/all", { filter: { created_by: [2] } })
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET all entries with body filter nested", { skip: expressOnlyGetBody }, async () => {
        const res = await call("GET", "/testComponent/all", { filter: { "data.something": "somethingstring" } })
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET all entries with body filter expect none", async () => {
        const res = await call("GET", "/testComponent/all?filter[created_by][0]=3")
        assert.deepStrictEqual(res.json, [])
    })

    it("GET from table that doesn't exist should return empty array", async () => {
        const res = await call("GET", "/someTableThatDoesntExist/all")
        assert.deepStrictEqual(res.json, [])
    })

    it("PUT entry", async () => {
        const data = {
            something: "we changed this",
            ids: [1, 3, 5],
            data2: "new thing"
        }

        const res = await call("PUT", "/testComponent/1", {
            data,
            date_created: created,
            date_modified: modified,
            created_by: 2,
            modified_by: 2
        })

        assert.deepStrictEqual(res.json, row(data))
    })

    it("PUT with schema change", async () => {
        const schema = JSON.parse(readFileSync(schemaPath, "utf8")) as TableSchema
        schema.required.push("new_column")
        schema.properties.new_column = { type: "string" }
        await boot(schema)

        const res = await call("PUT", "/testComponent/1", {
            data: original.data,
            date_created: created,
            date_modified: modified,
            created_by: 2,
            modified_by: 2,
            new_column: "woot"
        })

        assert.deepStrictEqual(res.json, row(original.data, { new_column: '"woot"' }))
    })

    describe("schema apply without a schema", () => {
        before(async () => {
            await call("DELETE", "/Bare")
        })

        after(async () => {
            await call("DELETE", "/Bare")
        })

        it("reports failure and creates nothing when the component table is missing", async () => {
            assert.equal(await applySchema("Bare"), false)

            const found = await withDb((db) =>
                db.one("SELECT to_regclass('bare') IS NOT NULL AS bare, to_regclass('bare_history') IS NOT NULL AS history")
            )

            assert.deepStrictEqual(found, { bare: false, history: false })
        })

        it("builds only the history index on an existing component table", async () => {
            await withDb(async (db) => {
                await db.none("CREATE TABLE bare (id serial PRIMARY KEY, data jsonb)")
                await db.none(
                    "CREATE TABLE bare_history (id serial PRIMARY KEY, foreignKey integer REFERENCES bare (id) ON DELETE CASCADE, patches json)"
                )
            })

            assert.equal(await applySchema("Bare"), true)
            assert.deepStrictEqual(
                (await indexCatalog(["bare", "bare_history"])).map(({ name, valid }) => ({ name, valid })),
                [{ name: "bare_history_foreignkey_idx", valid: true }]
            )
        })
    })

    describe("discovered component schemas", () => {
        const saved: {
            appHome: unknown
            excludePaths: unknown
            schemaBaseUrl: unknown
            requireSchema: unknown
        } = {
            appHome: undefined,
            excludePaths: undefined,
            schemaBaseUrl: undefined,
            requireSchema: undefined
        }

        let appHome = ""
        let remote: Server | undefined
        let hits: string[] = []

        before(async () => {
            const { argv } = await import("./core.js")

            saved.appHome = argv.app_home
            saved.excludePaths = argv.exclude_paths
            saved.schemaBaseUrl = argv.schemaBaseUrl
            saved.requireSchema = argv.requireSchema
            appHome = mkdtempSync(join(tmpdir(), "scribe-app-"))
            writeSchema(appHome, "components/Widget/Widget.schema.json", {
                type: "object",
                additionalProperties: false,
                required: ["data", "nickname"],
                properties: {
                    data: {
                        type: "object",
                        properties: {
                            owner: {
                                type: "object",
                                "x-scribe-index": "btree",
                                properties: { name: { type: "string", "x-scribe-index": "btree" } }
                            },
                            tags: { type: "array", "x-scribe-index": "gin" },
                            note: { type: "string", "x-scribe-index": "hash" }
                        }
                    },
                    nickname: { type: "string", "x-scribe-index": "btree" }
                }
            })
            writeSchema(appHome, "components/Widget/Part/Part.schema.json", {
                type: "object",
                additionalProperties: false,
                required: ["data", "sku"],
                properties: {
                    data: { type: "object" },
                    sku: { type: "string" }
                }
            })
            writeSchema(appHome, "components/Team/Team.schema.json", {
                type: "object",
                additionalProperties: false,
                required: ["data"],
                properties: {
                    data: {
                        type: "object",
                        properties: { users: { "x-scribe-index": "gin" } }
                    }
                }
            })
            writeSchema(appHome, "components/Hidden/Hidden.schema.json", {
                type: "object",
                additionalProperties: false,
                required: ["secret"],
                properties: {
                    secret: { type: "string" }
                }
            })
            hits = []
            const fallbackSchema = readFileSync(schemaPath, "utf8")

            remote = http.createServer((req, res) => {
                hits.push(req.url ?? "")
                res.writeHead(200, { "content-type": "application/json" })
                res.end(fallbackSchema)
            })
            const port = await listen(remote)

            argv.app_home = appHome
            argv.exclude_paths = ["components/Hidden"]
            argv.schemaBaseUrl = `http://127.0.0.1:${port}`
            argv.requireSchema = false
            await boot()
            await call("DELETE", "/Widget")
            await call("DELETE", "/Team")
        })

        after(async () => {
            const { argv } = await import("./core.js")

            argv.app_home = saved.appHome as typeof argv.app_home
            argv.exclude_paths = saved.excludePaths as typeof argv.exclude_paths
            argv.schemaBaseUrl = saved.schemaBaseUrl as typeof argv.schemaBaseUrl
            argv.requireSchema = saved.requireSchema as typeof argv.requireSchema

            if (remote) {
                const closing = remote

                remote = undefined
                await new Promise<void>((resolve, reject) => {
                    closing.close((err) => (err ? reject(err) : resolve()))
                })
            }

            if (appHome) rmSync(appHome, { recursive: true, force: true })
        })

        it("uses a discovered schema instead of schemaBaseUrl", async () => {
            const rejected = await call("POST", "/Widget", { data: { a: 1 } })

            assert.equal(rejected.status, 400)
            assert.match(JSON.stringify(rejected.json), /nickname/)

            const createdRow = await call("POST", "/Widget", { data: { a: 1 }, nickname: "Ada" })

            assert.equal(createdRow.status, 200)
            const body = createdRow.json as Array<{ nickname: string; data: { a: number } }>

            assert.equal(body[0].nickname, '"Ada"')
            assert.deepStrictEqual(body[0].data, { a: 1 })
            assert.deepStrictEqual(hits, [])
        })

        it("builds exactly the valid declared indexes on the first write", async () => {
            assert.deepStrictEqual(await widgetIndexes(), [
                "widget_data_owner_name_btree_idx",
                "widget_data_tags_gin_idx",
                "widget_nickname_btree_idx"
            ])
        })

        it("serves filter and filter2 contains from the declared indexes", async () => {
            const data = { owner: { name: "Ada" }, tags: ["x"] }
            const written = await call("POST", "/Widget", { data, nickname: "Bo" })

            assert.equal(written.status, 200)

            const byName = await call("GET", "/Widget/all?filter[data.owner.name][0]=Ada")
            const byTag = await call("GET", "/Widget/all?filter2[data.tags][0]=contains&filter2[data.tags][1][0]=x")

            assert.equal((byName.json as unknown[]).length, 1)
            assert.equal((byTag.json as unknown[]).length, 1)

            const nameOwner = `data${jsonPath(["owner", "name"], true)}`
            const tags = `data${jsonPath(["tags"], false)}`

            const [namePlan, tagPlan] = await plans([
                `SELECT * FROM widget WHERE ${nameOwner} IN ('Ada')`,
                `SELECT * FROM widget WHERE ${tags} @> '["x"]'`
            ])

            assert.match(namePlan, /widget_data_owner_name_btree_idx/)
            assert.match(tagPlan, /widget_data_tags_gin_idx/)
        })

        describe("reference lookups", () => {
            const ids: Record<string, number> = {}

            before(async () => {
                const records: Record<string, unknown> = {
                    number: { users: [5, 7] },
                    string: { users: ["5"] },
                    twice: { users: [5, 5, "5"] },
                    object: { users: { id: 5 } },
                    scalar: { users: 5 },
                    other: { users: [6] },
                    nested: { meta: { notes: [5] } },
                    word: { users: ["abc"] }
                }

                for (const [name, data] of Object.entries(records)) {
                    const res = await call("POST", "/Team", { data })

                    assert.equal(res.status, 200)
                    ids[name] = (res.json as Array<{ id: number }>)[0].id
                }
            })

            it("matches ids stored as numbers and as strings, each record once", async () => {
                const res = await call("GET", "/user/5?referenceComponent=Team")
                const rows = res.json as Array<Record<string, unknown>>

                assert.equal(res.status, 200)
                assert.deepStrictEqual(
                    rows.map((r) => r.id),
                    [ids.number, ids.string, ids.twice]
                )
                assert.ok(rows.every((r) => !("value" in r)))
                assert.deepStrictEqual(Object.keys(rows[0]).sort(), ["data", "id"])
            })

            it("does not match a scalar or an object at the reference path", async () => {
                const res = await call("GET", "/user/5?referenceComponent=Team")
                const found = (res.json as Array<{ id: number }>).map((r) => r.id)

                assert.equal(res.status, 200)
                assert.ok(!found.includes(ids.object))
                assert.ok(!found.includes(ids.scalar))
            })

            it("reads a dotted referencePath", async () => {
                const res = await call("GET", "/user/5?referenceComponent=Team&referencePath=meta.notes")

                assert.equal(res.status, 200)
                assert.deepStrictEqual(
                    (res.json as Array<{ id: number }>).map((r) => r.id),
                    [ids.nested]
                )
            })

            it("answers a non-numeric id with its string matches and treats it as a value, not SQL", async () => {
                const word = await call("GET", "/user/abc?referenceComponent=Team")
                const injected = await call("GET", `/user/${encodeURIComponent("x' OR '1'='1")}?referenceComponent=Team`)

                assert.equal(word.status, 200)
                assert.deepStrictEqual(
                    (word.json as Array<{ id: number }>).map((r) => r.id),
                    [ids.word]
                )
                assert.equal(injected.status, 200)
                assert.deepStrictEqual(injected.json, [])
            })

            it("serves the lookup from the nested gin index", async () => {
                const { referenceLookupQuery } = await import("./core.js")
                const [plan] = await plans([referenceLookupQuery("team", "users", "5")])

                assert.match(plan, /team_data_users_gin_idx/)
            })
        })

        it("uses a discovered subcomponent schema", async () => {
            const rejected = await call("POST", "/Widget/Part", { data: { a: 1 } })

            assert.equal(rejected.status, 400)
            assert.match(JSON.stringify(rejected.json), /sku/)

            const createdRow = await call("POST", "/Widget/Part", { data: { a: 1 }, sku: "A-1" })

            assert.equal(createdRow.status, 200)
            const body = createdRow.json as Array<{ sku: string }>

            assert.equal(body[0].sku, '"A-1"')
            assert.deepStrictEqual(hits, [])
        })

        it("falls back to schemaBaseUrl when the schema file is excluded", async () => {
            const res = await call("POST", "/Hidden", original)
            const body = res.json as Array<Record<string, unknown>>

            assert.equal(res.status, 200)
            assert.equal(body.length, 1)
            assert.deepStrictEqual(body[0].data, original.data)
            assert.equal(body[0].created_by, 2)
            assert.equal(body[0].modified_by, 2)
            assert.equal(hits.length, 1)
            assert.match(hits[0], /\/Hidden\/schema$/)
        })

        describe("schema apply", () => {
            const wanted = [
                "widget_data_owner_name_btree_idx",
                "widget_data_tags_gin_idx",
                "widget_history_foreignkey_idx",
                "widget_nickname_btree_idx"
            ]
            const widgetCatalog = async () => (await indexCatalog(["widget", "widget_history"])).map(({ name, valid }) => ({ name, valid }))
            const allValid = (names: string[]) => names.map((name) => ({ name, valid: true }))

            before(async () => {
                await call("DELETE", "/Widget")
            })

            it("creates both tables and builds every wanted index on a component with no tables", async () => {
                assert.equal(await applySchema("Widget"), true)

                const counts = await withDb((db) =>
                    db.one("SELECT (SELECT count(*) FROM widget)::int AS records, (SELECT count(*) FROM widget_history)::int AS history")
                )

                assert.deepStrictEqual(counts, { records: 0, history: 0 })
                assert.deepStrictEqual(await widgetCatalog(), allValid(wanted))
            })

            it("builds nothing new on a second run", async () => {
                assert.equal(await applySchema("Widget"), true)
                assert.deepStrictEqual(await widgetCatalog(), allValid(wanted))
            })

            it("drops and rebuilds an invalid index under a wanted name", async () => {
                await withDb(async (db) => {
                    await db.none(`INSERT INTO widget (data, nickname) VALUES ('{}', '"Dup"'), ('{}', '"Dup"')`)
                    await db.none("DROP INDEX widget_nickname_btree_idx")
                    await assert.rejects(db.none("CREATE UNIQUE INDEX CONCURRENTLY widget_nickname_btree_idx ON widget (nickname)"))
                })

                assert.deepStrictEqual(
                    (await widgetCatalog()).find(({ name }) => name === "widget_nickname_btree_idx"),
                    { name: "widget_nickname_btree_idx", valid: false }
                )
                assert.equal(await applySchema("Widget"), true)

                const nickname = (await indexCatalog(["widget"])).find(({ name }) => name === "widget_nickname_btree_idx")

                assert.equal(nickname?.valid, true)
                assert.match(nickname?.definition ?? "", /^CREATE INDEX widget_nickname_btree_idx ON \S*widget USING btree \(nickname\)$/)
            })

            it("leaves an invalid index under a name it is not building", async () => {
                await withDb((db) => assert.rejects(db.none("CREATE UNIQUE INDEX CONCURRENTLY widget_stray ON widget (nickname)")))

                assert.equal(await applySchema("Widget"), true)
                assert.deepStrictEqual(
                    (await widgetCatalog()).find(({ name }) => name === "widget_stray"),
                    { name: "widget_stray", valid: false }
                )

                await withDb((db) => db.none("DROP INDEX widget_stray"))
            })

            it("drops what a failed build leaves, builds the other indexes and reports failure", async () => {
                // Random base64 does not compress below the B-tree entry limit of about 2.7 kB.
                const long = randomBytes(6000).toString("base64")

                await withDb(async (db) => {
                    await db.none("DROP INDEX widget_data_owner_name_btree_idx, widget_data_tags_gin_idx, widget_nickname_btree_idx")
                    await db.none(`INSERT INTO widget (data, nickname) VALUES ($1, '"Long"')`, [{ owner: { name: long } }])
                })

                assert.equal(await applySchema("Widget"), false)
                assert.deepStrictEqual(await widgetCatalog(), allValid(wanted.filter((name) => name !== "widget_data_owner_name_btree_idx")))

                await withDb((db) => db.none(`DELETE FROM widget WHERE nickname = '"Long"'`))
                assert.equal(await applySchema("Widget"), true)
            })

            it("builds nothing while another run holds the lock", async () => {
                await withDb((db) => db.none("DROP INDEX widget_nickname_btree_idx"))

                const result = await withDb((db) =>
                    db.task(async (t) => {
                        await t.one("SELECT pg_advisory_lock(hashtext('scribe schema apply widget'))")

                        try {
                            return await applySchema("Widget")
                        } finally {
                            await t.one("SELECT pg_advisory_unlock(hashtext('scribe schema apply widget'))")
                        }
                    })
                )

                assert.equal(result, false)
                assert.deepStrictEqual(await widgetCatalog(), allValid(wanted.filter((name) => name !== "widget_nickname_btree_idx")))
                assert.equal(await applySchema("Widget"), true)
            })

            it("rejects a name that is not a component name", async () => {
                assert.equal(await applySchema("Widget;x"), false)
            })
        })

        it("builds a newly declared index after a reboot and keeps the one no longer declared", async () => {
            writeSchema(appHome, "components/Widget/Widget.schema.json", {
                type: "object",
                additionalProperties: false,
                required: ["data", "nickname"],
                properties: {
                    data: {
                        type: "object",
                        properties: { code: { type: "string", "x-scribe-index": "btree" } }
                    },
                    nickname: { type: "string" }
                }
            })
            await boot()

            const res = await call("POST", "/Widget", { data: { code: "A1" }, nickname: "Cy" })

            assert.equal(res.status, 200)
            assert.deepStrictEqual(await widgetIndexes(), [
                "widget_data_code_btree_idx",
                "widget_data_owner_name_btree_idx",
                "widget_data_tags_gin_idx",
                "widget_nickname_btree_idx"
            ])
        })
    })
})

describe("declared index specs", () => {
    it("skips a name over 63 bytes and warns", () => {
        const warnings: string[] = []
        const schema = { properties: { data: { type: "object", properties: { [`${"a".repeat(60)}`]: { "x-scribe-index": "gin" } } } } }

        assert.deepStrictEqual(
            collectIndexSpecs("widget", schema, (m) => warnings.push(m)),
            []
        )
        assert.equal(warnings.length, 1)
        assert.match(warnings[0], /widget data\.a+/)
    })

    it("keeps one index when two flags sanitise to the same name and warns", () => {
        const warnings: string[] = []
        const schema = { properties: { "a-b": { type: "string", "x-scribe-index": "btree" }, a_b: { type: "string", "x-scribe-index": "btree" } } }
        const specs = collectIndexSpecs("widget", schema, (m) => warnings.push(m))

        assert.deepStrictEqual(
            specs.map((spec) => spec.name),
            ["widget_a_b_btree_idx"]
        )
        assert.equal(warnings.length, 1)
        assert.match(warnings[0], /widget a_b/)
    })
})

/**
 * Names of the declared indexes on the Widget table, read through `POST /sql`.
 */
async function widgetIndexes(): Promise<string[]> {
    const res = await call("POST", "/sql", {
        query: "SELECT indexname FROM pg_indexes WHERE tablename = 'widget' AND indexname LIKE '%\\_idx' ORDER BY indexname"
    })

    return (res.json as Array<{ indexname: string }>).map((x) => x.indexname)
}

/**
 * Query plans with sequential scans off, because the fixture tables are too small for the planner to pick an index.
 *
 * @param queries
 */
async function plans(queries: string[]): Promise<string[]> {
    return withDb((db) =>
        db.tx(async (t) => {
            await t.none("SET LOCAL enable_seqscan = off")
            const out: string[] = []

            for (const query of queries) {
                const rows = await t.any<Record<string, string>>(`EXPLAIN ${query}`)
                out.push(rows.map((r) => r["QUERY PLAN"]).join("\n"))
            }

            return out
        })
    )
}

/**
 * Run against the test database on a connection of its own, next to the HTTP calls.
 *
 * @param run
 */
async function withDb<T>(run: (db: pgPromise.IDatabase<Record<string, never>>) => Promise<T>): Promise<T> {
    const db = pgPromise({ noWarnings: true })({
        host: process.env.SCRIBE_APP_DB_HOST,
        port: Number(process.env.SCRIBE_APP_DB_PORT),
        user: process.env.SCRIBE_APP_DB_USER,
        password: process.env.SCRIBE_APP_DB_PASS,
        database: process.env.SCRIBE_APP_DB_NAME
    })

    try {
        return await run(db)
    } finally {
        await db.$pool.end()
    }
}

/**
 * Indexes other than the primary keys on the given tables, ordered by name.
 *
 * @param tables lower-case table names
 */
function indexCatalog(tables: string[]): Promise<Array<{ name: string; valid: boolean; definition: string }>> {
    return withDb((db) =>
        db.any(
            `SELECT c.relname AS name, i.indisvalid AS valid, pg_get_indexdef(i.indexrelid) AS definition
             FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_class t ON t.oid = i.indrelid
             WHERE t.relname IN ($1:csv) AND NOT i.indisprimary ORDER BY c.relname`,
            [tables]
        )
    )
}

/**
 * Run schema apply the way the binaries do: a fresh core, one run, then close.
 *
 * @param component
 */
async function applySchema(component: string): Promise<boolean> {
    const { createCore } = await import("./core.js")
    const core = await createCore()

    try {
        return await core.schemaApply(component)
    } finally {
        await core.close()
    }
}

/**
 * @param root
 * @param rel
 * @param schema
 */
function writeSchema(root: string, rel: string, schema: object): void {
    const abs = join(root, rel)

    mkdirSync(dirname(abs), { recursive: true })
    writeFileSync(abs, JSON.stringify(schema))
}

/**
 * @param server
 */
function listen(server: Server): Promise<number> {
    return new Promise((resolve, reject) => {
        server.once("error", reject)
        server.listen(0, "127.0.0.1", () => {
            const address = server.address()

            if (address === null || typeof address === "string") {
                reject(new Error("schema server did not bind"))
                return
            }

            resolve(address.port)
        })
    })
}
