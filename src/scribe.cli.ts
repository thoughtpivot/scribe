#!/usr/bin/env node
import cluster from "node:cluster"
import os from "os"

import { argv, componentCommand } from "./core.js"
import { createServer, tryCreateDb } from "./scribe.js"

if (argv._[0] === "component") {
    componentCommand(argv._.map(String)).then((code) => {
        process.exitCode = code
    })
} else if (cluster.isPrimary) {
    tryCreateDb()
        .then(() => {
            const cores = os.cpus()

            for (let i = 0; i < cores.length; i++) cluster.fork()

            cluster.on("exit", (worker) => {
                cluster.fork()
            })
        })
        .catch((error) => {
            throw error
        })
} else {
    createServer()
}
