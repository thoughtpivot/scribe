/**
 * Cross-runtime interoperability test: proves Node (`scribe`) and Raku (`scribe-raku`)
 * share the exact same Postgres tables, history patches, and Redis schema cache.
 */
import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { mkdtempSync, rmSync } from "node:fs"
import net from "node:net"
import { tmpdir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { describe, it } from "node:test"
import { fileURLToPath } from "node:url"

const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, "..", "..")

const dbHost = process.env.SCRIBE_APP_DB_HOST || "127.0.0.1"
const dbPort = process.env.SCRIBE_APP_DB_PORT || "5432"
const dbUser = process.env.SCRIBE_APP_DB_USER || "postgres"
const dbPass = process.env.SCRIBE_APP_DB_PASS || "postgres"
const dbName = process.env.SCRIBE_APP_DB_NAME || "scribe_cross_runtime_test"
const redisHost = process.env.SCRIBE_APP_REDIS_HOST || "127.0.0.1"
const redisPort = process.env.SCRIBE_APP_REDIS_PORT || "6379"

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

async function startRuntime(runtime, appHome) {
    const port = await getFreePort()
    const url = `http://127.0.0.1:${port}`
    const cmd = runtime === "node" ? process.execPath : process.env.RAKU_BIN || "raku"
    const args =
        runtime === "node"
            ? ["-r", join(repoRoot, "bench", "cpus1.cjs"), join(repoRoot, "dist", "scribe.cli.js"), "--port", String(port), "--app_home", appHome]
            : ["-I", join(repoRoot, "raku", "lib"), join(repoRoot, "raku", "bin", "scribe-raku"), "--host", "127.0.0.1", "--port", String(port), "--app_home", appHome]

    const logs = []
    const proc = spawn(cmd, args, {
        cwd: repoRoot,
        env: {
            ...process.env,
            SCRIBE_APP_DB_HOST: dbHost,
            SCRIBE_APP_DB_PORT: dbPort,
            SCRIBE_APP_DB_USER: dbUser,
            SCRIBE_APP_DB_PASS: dbPass,
            SCRIBE_APP_DB_NAME: dbName,
            SCRIBE_APP_REDIS_HOST: redisHost,
            SCRIBE_APP_REDIS_PORT: redisPort
        },
        stdio: ["ignore", "pipe", "pipe"]
    })
    proc.stdout.on("data", (c) => logs.push(c.toString("utf8")))
    proc.stderr.on("data", (c) => logs.push(c.toString("utf8")))

    const deadline = Date.now() + 20000
    while (Date.now() < deadline) {
        if (proc.exitCode !== null) throw new Error(`${runtime} exited early (${proc.exitCode}):\n${logs.join("")}`)
        try {
            const res = await fetch(`${url}/`)
            if (res.status === 200) break
        } catch {
            // retry
        }
        await new Promise((r) => setTimeout(r, 100))
    }

    const stop = async () => {
        if (proc.exitCode !== null) return
        const exited = new Promise((r) => proc.once("exit", r))
        proc.kill("SIGTERM")
        const timer = setTimeout(() => {
            if (proc.exitCode === null) proc.kill("SIGKILL")
        }, 3000)
        await exited
        clearTimeout(timer)
    }

    return { url, stop }
}

async function reqJson(url, method, path, body) {
    const res = await fetch(`${url}${path}`, {
        method,
        headers: body === undefined ? undefined : { "content-type": "application/json" },
        body: body === undefined ? undefined : JSON.stringify(body)
    })
    return { status: res.status, json: await res.json() }
}

describe("Cross-runtime database and history compatibility (Node <-> Raku)", { concurrency: false }, () => {
    it("shares Postgres tables and replays diff-match-patch history across Node and Raku", async () => {
        const appHome = mkdtempSync(join(tmpdir(), "scribe-cross-"))
        let nodeSrv
        let rakuSrv

        const t1 = "2026-12-10T10:00:00.000Z"
        const t2 = "2026-12-11T10:00:00.000Z"
        const t3 = "2026-12-12T10:00:00.000Z"

        const v1 = { data: { title: "v1-from-node", tags: ["a", "b"], count: 1 }, date_created: t1, date_modified: t1, created_by: 1, modified_by: 1 }
        const v2 = { data: { title: "v2-from-node", tags: ["a", "b", "c"], count: 2 }, date_created: t1, date_modified: t2, created_by: 1, modified_by: 1 }
        const v3 = { data: { title: "v3-from-raku", tags: ["raku", "node"], count: 3 }, date_created: t1, date_modified: t3, created_by: 1, modified_by: 2 }

        try {
            // 1. Node creates v1 and updates to v2
            nodeSrv = await startRuntime("node", appHome)
            await reqJson(nodeSrv.url, "DELETE", "/interop")
            const c1 = await reqJson(nodeSrv.url, "POST", "/interop", v1)
            assert.equal(c1.status, 200)
            const u2 = await reqJson(nodeSrv.url, "PUT", "/interop/1", v2)
            assert.equal(u2.status, 200)
            await nodeSrv.stop()
            nodeSrv = undefined

            // 2. Raku reads Node's record, replays Node's JS history patch, queries Time Machine, and updates to v3
            rakuSrv = await startRuntime("raku", appHome)
            const rRead = await reqJson(rakuSrv.url, "GET", "/interop/1")
            assert.equal(rRead.status, 200)
            assert.deepStrictEqual(rRead.json[0].data, v2.data)

            const rHist2 = await reqJson(rakuSrv.url, "GET", "/interop/1/history")
            assert.equal(rHist2.status, 200)
            assert.equal(rHist2.json.length, 2)
            assert.deepStrictEqual(rHist2.json[0].data, v2.data)
            assert.deepStrictEqual(rHist2.json[1].data, v1.data)

            const tmParam = encodeURIComponent(JSON.stringify({ key: "date_modified", timestamp: "2026-12-10T12:00:00.000Z" }))
            const rTm = await reqJson(rakuSrv.url, "GET", `/interop/all?timeMachine=${tmParam}`)
            assert.equal(rTm.status, 200)
            assert.deepStrictEqual(rTm.json[0].data, v1.data)

            const u3 = await reqJson(rakuSrv.url, "PUT", "/interop/1", v3)
            assert.equal(u3.status, 200)
            assert.deepStrictEqual(u3.json[0].data, v3.data)
            await rakuSrv.stop()
            rakuSrv = undefined

            // 3. Node reads back Raku's v3 and replays BOTH Raku's patch (v3->v2) AND Node's patch (v2->v1)!
            nodeSrv = await startRuntime("node", appHome)
            const nHist3 = await reqJson(nodeSrv.url, "GET", "/interop/1/history")
            assert.equal(nHist3.status, 200)
            assert.equal(nHist3.json.length, 3)
            assert.deepStrictEqual(nHist3.json[0].data, v3.data)
            assert.deepStrictEqual(nHist3.json[1].data, v2.data)
            assert.deepStrictEqual(nHist3.json[2].data, v1.data)

            await reqJson(nodeSrv.url, "DELETE", "/interop")
        } finally {
            await nodeSrv?.stop()
            await rakuSrv?.stop()
            rmSync(appHome, { recursive: true, force: true })
        }
    })
})
