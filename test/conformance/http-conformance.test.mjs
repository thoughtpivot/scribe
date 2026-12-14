/**
 * Language-neutral HTTP conformance suite for all Scribe runtimes:
 *   - node (`scribe`)
 *   - bun  (`scribe-bun`)
 *   - raku (`scribe-raku`)
 *
 * Run against a specific runtime:
 *   SCRIBE_CONFORMANCE_RUNTIME=node node --test test/conformance/http-conformance.test.mjs
 *   SCRIBE_CONFORMANCE_RUNTIME=bun  node --test test/conformance/http-conformance.test.mjs
 *   SCRIBE_CONFORMANCE_RUNTIME=raku node --test test/conformance/http-conformance.test.mjs
 */
import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import http from "node:http"
import net from "node:net"
import { tmpdir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { after, before, describe, it } from "node:test"
import { fileURLToPath } from "node:url"

const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, "..", "..")
const defaultSchemaPath = join(repoRoot, "src", "default.table.schema.json")

const runtime = (process.env.SCRIBE_CONFORMANCE_RUNTIME || "node").toLowerCase()
if (!["node", "bun", "raku"].includes(runtime)) {
    throw new Error(`Unsupported SCRIBE_CONFORMANCE_RUNTIME: ${runtime} (expected node, bun, or raku)`)
}

const dbHost = process.env.SCRIBE_APP_DB_HOST || "127.0.0.1"
const dbPort = process.env.SCRIBE_APP_DB_PORT || "5432"
const dbUser = process.env.SCRIBE_APP_DB_USER || "postgres"
const dbPass = process.env.SCRIBE_APP_DB_PASS || "postgres"
const dbName = process.env.SCRIBE_APP_DB_NAME || `scribe_conformance_${runtime}`
const redisHost = process.env.SCRIBE_APP_REDIS_HOST || "127.0.0.1"
const redisPort = process.env.SCRIBE_APP_REDIS_PORT || "6379"

const skipGetBody = runtime === "bun" ? "Bun.serve does not expose a GET body" : false
const skipHealthz = runtime === "node" ? "Express transport does not expose GET /healthz" : false

const t1 = "2026-12-12T10:00:00.000Z"
const t2 = "2026-12-13T10:00:00.000Z"
const tMid = "2026-12-12T12:00:00.000Z"
const tAfter = "2026-12-13T12:00:00.000Z"

const original = {
    data: {
        something: "somethingstring",
        ids: [1, 3, 5]
    },
    date_created: t1,
    date_modified: t1,
    created_by: 2,
    modified_by: 2
}

const updatedData = {
    something: "we changed this",
    ids: [1, 3, 5],
    data2: "new thing"
}

function row(data, extra = {}) {
    return [
        {
            id: 1,
            data,
            date_created: t1,
            date_modified: t1,
            created_by: 2,
            modified_by: 2,
            ...extra
        }
    ]
}

function getFreePort() {
    return new Promise((resolvePort, reject) => {
        const srv = net.createServer()
        srv.once("error", reject)
        srv.listen(0, "127.0.0.1", () => {
            const addr = srv.address()
            if (!addr || typeof addr === "string") {
                srv.close(() => reject(new Error("Failed to allocate port")))
                return
            }
            const port = addr.port
            srv.close((err) => (err ? reject(err) : resolvePort(port)))
        })
    })
}

function parseBody(text) {
    if (text.length === 0) return text
    try {
        return JSON.parse(text)
    } catch {
        return text
    }
}

function spawnSpec(port, extraArgs) {
    const commonArgs = ["--port", String(port), ...extraArgs]
    if (runtime === "node") {
        return {
            cmd: process.execPath,
            args: ["-r", join(repoRoot, "bench", "cpus1.cjs"), join(repoRoot, "dist", "scribe.cli.js"), ...commonArgs]
        }
    }
    if (runtime === "bun") {
        return {
            cmd: process.env.BUN_BIN || "bun",
            args: [join(repoRoot, "src", "bun", "server.ts"), ...commonArgs]
        }
    }
    return {
        cmd: process.env.RAKU_BIN || "raku",
        args: ["-I", join(repoRoot, "raku", "lib"), join(repoRoot, "raku", "bin", "scribe-raku"), "--host", "127.0.0.1", ...commonArgs]
    }
}

async function waitForReady(url, proc, logs, timeoutMs = 20000) {
    const deadline = Date.now() + timeoutMs
    while (Date.now() < deadline) {
        if (proc.exitCode !== null) {
            throw new Error(`Server (${runtime}) exited early with code ${proc.exitCode}\n${logs.join("")}`)
        }
        try {
            const res = await fetch(`${url}/`)
            if (res.status === 200) return
        } catch {
            // retry until listening
        }
        await new Promise((r) => setTimeout(r, 100))
    }
    throw new Error(`Timed out waiting for ${runtime} server at ${url}\n${logs.join("")}`)
}

async function startRuntimeServer(extraArgs = [], extraEnv = {}) {
    const port = await getFreePort()
    const url = `http://127.0.0.1:${port}`
    const { cmd, args } = spawnSpec(port, extraArgs)
    const logs = []

    const env = {
        ...process.env,
        SCRIBE_APP_DB_HOST: dbHost,
        SCRIBE_APP_DB_PORT: dbPort,
        SCRIBE_APP_DB_USER: dbUser,
        SCRIBE_APP_DB_PASS: dbPass,
        SCRIBE_APP_DB_NAME: dbName,
        SCRIBE_APP_REDIS_HOST: redisHost,
        SCRIBE_APP_REDIS_PORT: redisPort,
        ...extraEnv
    }

    const proc = spawn(cmd, args, {
        cwd: repoRoot,
        env,
        stdio: ["ignore", "pipe", "pipe"]
    })

    proc.stdout.on("data", (chunk) => logs.push(chunk.toString("utf8")))
    proc.stderr.on("data", (chunk) => logs.push(chunk.toString("utf8")))

    try {
        await waitForReady(url, proc, logs)
    } catch (err) {
        proc.kill("SIGKILL")
        throw err
    }

    const stop = async () => {
        if (proc.exitCode !== null) return
        const exited = new Promise((resolveExit) => {
            proc.once("exit", resolveExit)
        })
        proc.kill("SIGTERM")
        const timer = setTimeout(() => {
            if (proc.exitCode === null) proc.kill("SIGKILL")
        }, 3000)
        await exited
        clearTimeout(timer)
    }

    return { url, stop }
}

function callGetWithBody(endpoint, path, body) {
    const payload = JSON.stringify(body)
    const url = new URL(path, endpoint)

    return new Promise((resolveRes, reject) => {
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
                const chunks = []
                response.on("data", (chunk) => chunks.push(chunk))
                response.on("end", () => {
                    const text = Buffer.concat(chunks).toString("utf8")
                    resolveRes({ status: response.statusCode ?? 0, json: parseBody(text), text })
                })
            }
        )
        req.on("error", reject)
        req.end(payload)
    })
}

async function call(endpoint, method, path, body) {
    if (body !== undefined && method === "GET") return callGetWithBody(endpoint, path, body)

    const response = await fetch(`${endpoint}${path}`, {
        method,
        headers: body === undefined ? undefined : { "content-type": "application/json" },
        body: body === undefined ? undefined : JSON.stringify(body)
    })
    const text = await response.text()
    return { status: response.status, json: parseBody(text), text }
}

function writeSchema(root, rel, schema) {
    const abs = join(root, rel)
    mkdirSync(dirname(abs), { recursive: true })
    writeFileSync(abs, JSON.stringify(schema))
}

function listenMockServer(server) {
    return new Promise((resolvePort, reject) => {
        server.once("error", reject)
        server.listen(0, "127.0.0.1", () => {
            const addr = server.address()
            if (!addr || typeof addr === "string") {
                reject(new Error("mock schema server did not bind"))
                return
            }
            resolvePort(addr.port)
        })
    })
}

describe(`Scribe HTTP conformance (${runtime})`, { concurrency: false }, () => {
    let endpoint = ""
    let stopServer

    async function boot(extraArgs = [], extraEnv = {}) {
        if (stopServer) {
            await stopServer()
            stopServer = undefined
        }
        const started = await startRuntimeServer(extraArgs, extraEnv)
        endpoint = started.url
        stopServer = started.stop
    }

    before(async () => {
        const emptyHome = mkdtempSync(join(tmpdir(), "scribe-conf-empty-"))
        try {
            await boot(["--app_home", emptyHome])
        } finally {
            rmSync(emptyHome, { recursive: true, force: true })
        }
    })

    after(async () => {
        await stopServer?.()
        stopServer = undefined
    })

    it("GET / returns 200", async () => {
        const res = await call(endpoint, "GET", "/")
        assert.equal(res.status, 200)
    })

    it("GET /healthz reports Postgres and Redis up", { skip: skipHealthz }, async () => {
        const res = await call(endpoint, "GET", "/healthz")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, { status: "healthy", db: "up", redis: "up" })
    })

    it("returns 400 Unhandled Route for unknown paths", async () => {
        const res = await call(endpoint, "GET", "/nope/not/a/route")
        assert.equal(res.status, 400)
        assert.equal(res.text, "Unhandled Route")
    })

    it("DELETE /:component drops component table", async () => {
        const res = await call(endpoint, "DELETE", "/testComponent")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, [])
    })

    it("DELETE /:component/:subcomponent drops subcomponent table", async () => {
        const res = await call(endpoint, "DELETE", "/testComponent/sub")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, [])
    })

    it("POST /:component creates a record", async () => {
        const res = await call(endpoint, "POST", "/testComponent", original)
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET /:component/all returns all entries", async () => {
        const res = await call(endpoint, "GET", "/testComponent/all")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET /:component/:id returns a single entry", async () => {
        const res = await call(endpoint, "GET", "/testComponent/1")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET /:component/all supports query filter", async () => {
        const matched = await call(endpoint, "GET", "/testComponent/all?filter[created_by][0]=2")
        assert.equal(matched.status, 200)
        assert.deepStrictEqual(matched.json, row(original.data))

        const empty = await call(endpoint, "GET", "/testComponent/all?filter[created_by][0]=3")
        assert.equal(empty.status, 200)
        assert.deepStrictEqual(empty.json, [])
    })

    it("GET /:component/all supports filter2 is one of", async () => {
        const res = await call(endpoint, "GET", "/testComponent/all?filter2[id][0]=is%20one%20of&filter2[id][1][0]=1")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET /:component/all supports filter2 is one of nested", async () => {
        const res = await call(
            endpoint,
            "GET",
            "/testComponent/all?filter2[data.something][0]=is%20one%20of&filter2[data.something][1]=somethingstring"
        )
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET /:component/all supports filter2 contains", async () => {
        const res = await call(endpoint, "GET", "/testComponent/all?filter2[data.ids][0]=contains&filter2[data.ids][1][0]=3")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, row(original.data))
    })

    it("GET /:component/all rejects unknown filter2 operator with 400", async () => {
        const res = await call(endpoint, "GET", "/testComponent/all?filter2[id][0]=unsupported&filter2[id][1]=1")
        assert.equal(res.status, 400)
    })

    it("POST /:component/all supports body filters including nested keys", async () => {
        const none = await call(endpoint, "POST", "/testComponent/all", { filter: { created_by: [3] } })
        assert.equal(none.status, 200)
        assert.deepStrictEqual(none.json, [])

        const hit = await call(endpoint, "POST", "/testComponent/all", { filter: { created_by: [2] } })
        assert.equal(hit.status, 200)
        assert.deepStrictEqual(hit.json, row(original.data))

        const nested = await call(endpoint, "POST", "/testComponent/all", { filter: { "data.something": "somethingstring" } })
        assert.equal(nested.status, 200)
        assert.deepStrictEqual(nested.json, row(original.data))
    })

    it("GET /:component/all supports JSON body filter", { skip: skipGetBody }, async () => {
        const none = await call(endpoint, "GET", "/testComponent/all", { filter: { created_by: [3] } })
        assert.equal(none.status, 200)
        assert.deepStrictEqual(none.json, [])

        const hit = await call(endpoint, "GET", "/testComponent/all", { filter: { created_by: [2] } })
        assert.equal(hit.status, 200)
        assert.deepStrictEqual(hit.json, row(original.data))

        const nested = await call(endpoint, "GET", "/testComponent/all", { filter: { "data.something": "somethingstring" } })
        assert.equal(nested.status, 200)
        assert.deepStrictEqual(nested.json, row(original.data))
    })

    it("GET /:component/all supports groupBy", async () => {
        const res = await call(endpoint, "GET", "/testComponent/all?groupBy=data.something")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, { somethingstring: row(original.data) })
    })

    it("GET from missing table returns empty array", async () => {
        const res = await call(endpoint, "GET", "/someTableThatDoesntExist/all")
        assert.equal(res.status, 200)
        assert.deepStrictEqual(res.json, [])
    })

    it("PUT /:component/:id updates entry and GET /:component/:id/history returns versions", async () => {
        const updated = await call(endpoint, "PUT", "/testComponent/1", {
            data: updatedData,
            date_created: t1,
            date_modified: t2,
            created_by: 2,
            modified_by: 2
        })
        assert.equal(updated.status, 200)
        assert.deepStrictEqual(updated.json, row(updatedData, { date_modified: t2 }))

        const hist = await call(endpoint, "GET", "/testComponent/1/history")
        assert.equal(hist.status, 200)
        assert.equal(hist.json.length, 2)
        assert.deepStrictEqual(hist.json[0], row(updatedData, { date_modified: t2 })[0])
        assert.deepStrictEqual(hist.json[1], row(original.data)[0])
    })

    it("Time Machine returns historical state at requested timestamp", async () => {
        const earlier = encodeURIComponent(JSON.stringify({ key: "date_modified", timestamp: tMid }))
        const resOld = await call(endpoint, "GET", `/testComponent/all?timeMachine=${earlier}`)
        assert.equal(resOld.status, 200)
        assert.deepStrictEqual(resOld.json, row(original.data))

        const later = encodeURIComponent(JSON.stringify({ key: "date_modified", timestamp: tAfter }))
        const resNew = await call(endpoint, "GET", `/testComponent/all?timeMachine=${later}`)
        assert.equal(resNew.status, 200)
        assert.deepStrictEqual(resNew.json, row(updatedData, { date_modified: t2 }))
    })

    it("supports full subcomponent CRUD, history, and deletes", async () => {
        const created = await call(endpoint, "POST", "/testComponent/sub", original)
        assert.equal(created.status, 200)
        assert.deepStrictEqual(created.json, row(original.data))

        const all = await call(endpoint, "GET", "/testComponent/sub/all")
        assert.equal(all.status, 200)
        assert.deepStrictEqual(all.json, row(original.data))

        const one = await call(endpoint, "GET", "/testComponent/sub/1")
        assert.equal(one.status, 200)
        assert.deepStrictEqual(one.json, row(original.data))

        const upd = await call(endpoint, "PUT", "/testComponent/sub/1", {
            ...original,
            data: updatedData,
            date_modified: t2
        })
        assert.equal(upd.status, 200)
        assert.deepStrictEqual(upd.json, row(updatedData, { date_modified: t2 }))

        const hist = await call(endpoint, "GET", "/testComponent/sub/1/history")
        assert.equal(hist.status, 200)
        assert.equal(hist.json.length, 2)

        const delOne = await call(endpoint, "DELETE", "/testComponent/sub/1")
        assert.equal(delOne.status, 200)
        assert.deepStrictEqual((await call(endpoint, "GET", "/testComponent/sub/all")).json, [])

        await call(endpoint, "POST", "/testComponent/sub", original)
        const delAll = await call(endpoint, "DELETE", "/testComponent/sub/all")
        assert.equal(delAll.status, 200)
        assert.deepStrictEqual((await call(endpoint, "GET", "/testComponent/sub/all")).json, [])
    })

    it("supports relationship queries: parents, children, references, and conflict errors", async () => {
        await call(endpoint, "DELETE", "/relNode")
        await call(endpoint, "DELETE", "/relOrder")

        await call(endpoint, "POST", "/relNode", { ...original, data: { name: "root" } })
        await call(endpoint, "POST", "/relNode", { ...original, data: { name: "child", parentId: 1 } })
        await call(endpoint, "POST", "/relNode", { ...original, data: { name: "grandchild", parentId: 2 } })

        const parents = await call(endpoint, "GET", "/relNode/3?parents=parentId")
        assert.equal(parents.status, 200)
        assert.deepStrictEqual(
            parents.json.map((r) => r.id),
            [3, 2, 1]
        )

        const children = await call(endpoint, "GET", "/relNode/1?children=parentId")
        assert.equal(children.status, 200)
        assert.deepStrictEqual(
            children.json.map((r) => r.id),
            [1, 2, 3]
        )

        await call(endpoint, "POST", "/relOrder", { ...original, data: { label: "order-1", relNodes: [1, 2] } })
        const refs = await call(endpoint, "GET", "/relNode/2?referenceComponent=relOrder&referencePath=relNodes")
        assert.equal(refs.status, 200)
        assert.equal(refs.json.length, 1)
        assert.equal(refs.json[0].data.label, "order-1")

        if (runtime !== "node") {
            const conflict1 = await call(endpoint, "GET", "/relNode/1?parents=parentId&children=parentId")
            assert.equal(conflict1.status, 400)

            const conflict2 = await call(endpoint, "GET", "/relNode/1?parents=parentId&referenceComponent=relOrder")
            assert.equal(conflict2.status, 400)
        }

        const delSingle = await call(endpoint, "DELETE", "/relNode/3")
        assert.equal(delSingle.status, 200)
        assert.equal((await call(endpoint, "GET", "/relNode/all")).json.length, 2)

        const delAll = await call(endpoint, "DELETE", "/relNode/all")
        assert.equal(delAll.status, 200)
        assert.equal((await call(endpoint, "GET", "/relNode/all")).json.length, 0)

        await call(endpoint, "DELETE", "/relNode")
        await call(endpoint, "DELETE", "/relOrder")
    })

    it("POST /sql runs raw SQL, rejects missing query, and returns 500 on SQL error", async () => {
        const ok = await call(endpoint, "POST", "/sql", { query: "SELECT 1 AS ok" })
        assert.equal(ok.status, 200)
        assert.deepStrictEqual(ok.json, [{ ok: 1 }])

        const missing = await call(endpoint, "POST", "/sql", {})
        assert.equal(missing.status, 400)
        assert.equal(missing.text, "Missing query property.")

        const bad = await call(endpoint, "POST", "/sql", { query: "SELECT * FROM nonexistent_conformance_table_xyz" })
        assert.equal(bad.status, 500)
    })

    it("PUT with schema change adds new column automatically", async () => {
        const evolvedHome = mkdtempSync(join(tmpdir(), "scribe-conf-evolve-"))
        try {
            const schema = JSON.parse(readFileSync(defaultSchemaPath, "utf8"))
            schema.required.push("new_column")
            schema.properties.new_column = { type: "string" }
            writeSchema(evolvedHome, "components/testComponent/testComponent.schema.json", schema)

            await boot(["--app_home", evolvedHome])

            const res = await call(endpoint, "PUT", "/testComponent/1", {
                data: original.data,
                date_created: t1,
                date_modified: t1,
                created_by: 2,
                modified_by: 2,
                new_column: "woot"
            })
            assert.equal(res.status, 200)
            assert.deepStrictEqual(res.json, row(original.data, { new_column: '"woot"' }))
        } finally {
            rmSync(evolvedHome, { recursive: true, force: true })
        }
    })

    describe("discovered component schemas", () => {
        let appHome = ""
        let remote
        let hits = []

        before(async () => {
            appHome = mkdtempSync(join(tmpdir(), "scribe-conf-app-"))
            writeSchema(appHome, "components/Widget/Widget.schema.json", {
                type: "object",
                additionalProperties: false,
                required: ["data", "nickname"],
                properties: {
                    data: { type: "object" },
                    nickname: { type: "string" }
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
            writeSchema(appHome, "components/Hidden/Hidden.schema.json", {
                type: "object",
                additionalProperties: false,
                required: ["secret"],
                properties: {
                    secret: { type: "string" }
                }
            })

            hits = []
            const fallbackSchema = readFileSync(defaultSchemaPath, "utf8")
            remote = http.createServer((req, res) => {
                hits.push(req.url ?? "")
                res.writeHead(200, { "content-type": "application/json" })
                res.end(fallbackSchema)
            })
            const mockPort = await listenMockServer(remote)

            await boot([
                "--app_home",
                appHome,
                "--exclude_paths",
                "components/Hidden",
                "--schema-base-url",
                `http://127.0.0.1:${mockPort}`
            ])

            await call(endpoint, "DELETE", "/Widget")
            await call(endpoint, "DELETE", "/Widget/Part")
            await call(endpoint, "DELETE", "/Hidden")
        })

        after(async () => {
            if (remote) {
                const closing = remote
                remote = undefined
                await new Promise((resolveClose, reject) => {
                    closing.close((err) => (err ? reject(err) : resolveClose()))
                })
            }
            if (appHome) rmSync(appHome, { recursive: true, force: true })
        })

        it("uses a discovered schema instead of schemaBaseUrl", async () => {
            const rejected = await call(endpoint, "POST", "/Widget", { data: { a: 1 } })
            assert.equal(rejected.status, 400)
            assert.match(JSON.stringify(rejected.json), /nickname/)

            const createdRow = await call(endpoint, "POST", "/Widget", { data: { a: 1 }, nickname: "Ada" })
            assert.equal(createdRow.status, 200)
            assert.equal(createdRow.json[0].nickname, '"Ada"')
            assert.deepStrictEqual(createdRow.json[0].data, { a: 1 })
            assert.deepStrictEqual(hits, [])
        })

        it("uses a discovered subcomponent schema", async () => {
            const rejected = await call(endpoint, "POST", "/Widget/Part", { data: { a: 1 } })
            assert.equal(rejected.status, 400)
            assert.match(JSON.stringify(rejected.json), /sku/)

            const createdRow = await call(endpoint, "POST", "/Widget/Part", { data: { a: 1 }, sku: "A-1" })
            assert.equal(createdRow.status, 200)
            assert.equal(createdRow.json[0].sku, '"A-1"')
            assert.deepStrictEqual(hits, [])
        })

        it("falls back to schemaBaseUrl when the schema file is excluded", async () => {
            const res = await call(endpoint, "POST", "/Hidden", original)
            assert.equal(res.status, 200)
            assert.equal(res.json.length, 1)
            assert.deepStrictEqual(res.json[0].data, original.data)
            assert.equal(res.json[0].created_by, 2)
            assert.equal(res.json[0].modified_by, 2)
            assert.equal(hits.length, 1)
            assert.match(hits[0], /\/Hidden\/schema$/)
        })
    })
})
