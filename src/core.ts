import { Signer } from "@aws-sdk/rds-signer"
import { RedisClientType } from "@redis/client"
import Ajv from "ajv"
import { diff_match_patch } from "diff-match-patch"
import dotenv from "dotenv"
import { DateTime } from "luxon"
import { createRequire } from "module"
import pgPromise from "pg-promise"
import pgtools, { PgtoolsError } from "pgtools"
import pluralize from "pluralize"
import { createClient } from "redis"
import urlJoin from "url-join"
import yargs from "yargs"
import { hideBin } from "yargs/helpers"

import { getErrorMessage, isPgPromiseError } from "./errors.js"
import { collectIndexSpecs, historyIndexSpec, IndexableSchema, jsonPath } from "./indexes.js"
import { appliedMigrationFilenames, ensureMigrationsTable, runMigrations } from "./migrations.js"
import { configuredExcludePaths, discoverComponentSchemas, resolveAppHome } from "./schema-discovery.js"

export { appliedMigrationFilenames, ensureMigrationsTable, runMigrations }

dotenv.config()

const get = (p: string, o: any): any => p.split(".").reduce((xs: any, x: any) => (xs && xs[x] ? xs[x] : null), o)
const require = createRequire(import.meta.url)

export const argv = yargs(hideBin(process.argv))
    .env("SCRIBE_APP")
    .option("n", {
        alias: "name",
        default: process.env.HOSTNAME || "localhost"
    })
    .option("m", {
        alias: "mode",
        default: process.env.NODE_ENV || "development"
    })
    .option("h", {
        alias: "home",
        default: process.cwd()
    })
    .option("p", {
        alias: "port",
        default: 1337
    })
    .option("useIamConnection", {
        default: false
    })
    .option("dbHost", {
        default: "localhost"
    })
    .option("dbPass", {
        default: ""
    })
    .option("dbUser", {
        default: ""
    })
    .option("dbPort", {
        default: 5432
    })
    .option("dbName", {
        default: "scribe"
    })
    .option("useSSL", {
        default: false
    })
    .option("requireSchema", {
        default: false
    })
    .option("redisHost", {
        default: "127.0.0.1"
    })
    .option("redisPort", {
        default: 6379
    })
    .option("redisSchemaDb", {
        default: 1
    })
    .option("redisReconnectTimeout", {
        default: 5000
    })
    .option("payloadLimit", {
        default: "50mb"
    })
    .option("schemaBaseUrl", {
        type: "string"
    })
    .option("app_home", {
        alias: "app-home",
        type: "string",
        default: ".",
        describe: "Application root scanned for **/*.schema.json"
    })
    .option("exclude_paths", {
        alias: "exclude-paths",
        type: "array",
        string: true,
        default: [] as string[],
        describe: "Directories under app_home to skip when discovering **/*.schema.json (repeat the flag or pass a comma-separated list)"
    })
    .parseSync()

interface ComponentSchema {
    schema: object
    validator: Ajv.ValidateFunction
}

const dbConnectionConfig = async () => {
    let pass: string | (() => Promise<string>) = argv.dbPass
    // NOTE: If you want strict cert checking this should be updated to take paths to ca certs
    // https://node-postgres.com/features/ssl#self-signed-cert
    let ssl = argv.useSSL
        ? {
              rejectUnauthorized: false
          }
        : undefined

    if (argv.useIamConnection) {
        try {
            const signer = new Signer({
                hostname: argv.dbHost,
                port: argv.dbPort,
                username: argv.dbUser
            })

            pass = () => signer.getAuthToken()
            // NOTE: https://github.com/brianc/node-postgres/issues/1843
            // NOTE: https://github.com/brianc/node-postgres/issues/2009
            ssl = {
                rejectUnauthorized: false
            }
        } catch (e) {
            console.log(e)
        }
    }

    return {
        user: argv.dbUser,
        password: pass,
        port: argv.dbPort,
        host: argv.dbHost,
        ssl
    }
}

/**
 *
 */
export async function tryCreateDb(): Promise<void> {
    try {
        const res = await pgtools.createdb(await dbConnectionConfig(), argv.dbName)
        console.log(res)
    } catch (err) {
        const error = err as PgtoolsError
        if (error.name !== "duplicate_database") throw err
    }
}

export type CoreEffect = { op: "status"; code: number } | { op: "send"; body?: unknown } | { op: "sendStatus"; code: number }

export interface CoreResponse {
    effects: CoreEffect[]
    sendValue: boolean
    value?: unknown
}

class Reply {
    public effects: CoreEffect[] = []

    public status(code: number): this {
        this.effects.push({ op: "status", code })
        return this
    }

    public send(body?: unknown): this {
        this.effects.push({ op: "send", body })
        return this
    }

    public sendStatus(code: number): this {
        this.effects.push({ op: "sendStatus", code })
        return this
    }
}

/**
 *
 * @param reply
 * @param value
 * @param sendValue
 */
function coreResponse(reply: Reply, value: unknown, sendValue: boolean): CoreResponse {
    return {
        effects: reply.effects,
        sendValue,
        value
    }
}

/**
 * Reject a /sql body that has no string query. A missing body still throws, matching the Express route.
 *
 * @param body
 */
export function rejectSqlBody(body: any): CoreResponse | undefined {
    if (typeof body.query !== "string") {
        return {
            effects: [
                { op: "status", code: 400 },
                { op: "send", body: "Missing query property." }
            ],
            sendValue: false
        }
    }

    return undefined
}

/**
 * Select the records of `table` whose `data` holds `id` in the array at `path`.
 * The id matches as a string, and also as a number when it is all digits. A scalar or an object at the path matches nothing.
 * The `WHERE` side is the expression a nested `gin` flag on the path indexes.
 *
 * @param table referencing component table
 * @param path dotted reference path below `data`
 * @param id id of the referenced record
 */
export function referenceLookupQuery(table: string, path: string, id: string): string {
    const column = `data${jsonPath(path.split("."), false)}`
    const forms = [JSON.stringify([id])]

    // BigInt drops leading zeros, because the number 05 is not valid JSON.
    if (/^\d+$/.test(id)) forms.push(`[${BigInt(id)}]`)

    const contains = forms.map((form) => pgPromise.as.format("$1:raw @> $2::jsonb", [column, form]))

    return `SELECT * FROM ${table} WHERE ${contains.join(" OR ")} ORDER BY id`
}

/**
 * The column a top-level schema property gets, or `undefined` for a type with no column.
 *
 * @param key property name
 * @param property property schema
 */
export function columnDefinition(key: string, property: { type?: unknown; format?: unknown }): string | undefined {
    switch (property.type) {
        case "integer":
            return `${key} integer`

        case "string":
            return property.format === "date-time" ? `${key} timestamptz` : `${key} text`

        case "object":
            return `${key} jsonb`

        case "number":
            return `${key} float8`

        default:
            return undefined
    }
}

/**
 * The statements that create a component table and its history table and add missing columns.
 *
 * @param component component table
 * @param columns column definitions from `columnDefinition`
 */
function tableStatements(component: string, columns: string[]): { table: string; history: string; columns: string } {
    return {
        table: `CREATE TABLE IF NOT EXISTS ${component}(id serial PRIMARY KEY, ${columns.join(",")})`,
        history: `CREATE TABLE IF NOT EXISTS ${component}_history(id serial PRIMARY KEY, foreignKey integer REFERENCES ${component} (id) ON DELETE CASCADE, patches json)`,
        columns: `ALTER TABLE ${component} ADD COLUMN IF NOT EXISTS ${columns.join(", ADD COLUMN IF NOT EXISTS ")}`
    }
}

/**
 * Read `indisvalid` for the named indexes in the current schema. A name with no index is missing from the map.
 *
 * @param db connection to read with
 * @param names index names
 */
async function indexValidity(db: pgPromise.IBaseProtocol<Record<string, never>>, names: string[]): Promise<Map<string, boolean>> {
    const rows = await db.any<{ name: string; valid: boolean }>(
        `SELECT c.relname AS name, i.indisvalid AS valid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
         WHERE c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema()) AND c.relname IN ($1:csv)`,
        [names]
    )

    return new Map(rows.map((row) => [row.name, row.valid]))
}

/**
 * Drop the named index only when the catalog says it is invalid.
 *
 * @param db connection outside a transaction
 * @param name index name
 */
async function dropInvalidIndex(db: pgPromise.IBaseProtocol<Record<string, never>>, name: string): Promise<void> {
    if ((await indexValidity(db, [name])).get(name) !== false) return

    await db.none(`DROP INDEX CONCURRENTLY IF EXISTS ${name}`)
    console.warn(`Scribe: dropped invalid index ${name}`)
}

const COMPONENT_NAME = /^[A-Za-z0-9_]+(\/[A-Za-z0-9_]+)?$/
const COMMAND_USAGE = "Usage: component <Component> schema apply"

/**
 * Run `component <Component> schema apply` for either binary.
 *
 * @param words positional command line words, starting with `component`
 * @returns process exit code
 */
export async function componentCommand(words: string[]): Promise<number> {
    if (words.length !== 4 || words[2] !== "schema" || words[3] !== "apply") {
        console.error(COMMAND_USAGE)
        return 1
    }

    const core = await createCore()

    try {
        return (await core.schemaApply(words[1])) ? 0 : 1
    } finally {
        await core.close()
    }
}

/**
 * @param schemaOverride
 */
export async function createCore(schemaOverride: any = undefined): Promise<ScribeCore> {
    const dbConnectConfig = Object.assign({}, await dbConnectionConfig(), {
        database: argv.dbName
    })

    const pgp: pgPromise.IMain = pgPromise({})
    const postgresDb: pgPromise.IDatabase<Record<string, never>> = pgp(dbConnectConfig)
    return new ScribeCore(postgresDb, schemaOverride)
}

export class ScribeCore {
    private db: pgPromise.IDatabase<Record<string, never>>
    private defaultSchema: object
    private discoveredSchemas: Map<string, object>
    private discoveredValidators: Map<string, ComponentSchema>
    private indexMemo = new Map<string, string>()
    private indexTimedOut = new Set<string>()
    private redisError = false
    private redisStartup: Promise<void> = Promise.resolve()
    private schemaCache: RedisClientType

    constructor(db: pgPromise.IDatabase<Record<string, never>>, schemaOverride: any = undefined) {
        this.db = db
        this.defaultSchema = schemaOverride ?? require("./default.table.schema.json")
        this.discoveredSchemas = discoverComponentSchemas(resolveAppHome(argv.app_home), configuredExcludePaths(argv.exclude_paths))
        this.discoveredValidators = new Map()
        // @ts-ignore this type sucks
        this.schemaCache = createClient({
            url: `redis://${argv.redisHost}:${argv.redisPort}/${argv.redisSchemaDb}`,
            socket: {
                connectTimeout: argv.redisReconnectTimeout,
                reconnectStrategy: (attempts) => {
                    return Math.min(attempts * 100, 3000)
                }
            }
        })

        this.schemaCache.on("error", (error) => {
            console.log("Failed to connect to Redis database")
            this.redisError = true
        })

        this.redisStartup = this.schemaCache.connect().then(
            () => undefined,
            () => undefined
        )

        // flush the schema cache upon startup; queued until the socket is up
        void this.schemaCache.flushDb().catch(() => undefined)
        this.schemaCache.unref()
    }

    public close(): Promise<void> {
        const tasks: Array<Promise<unknown>> = [this.db.$pool.end()]
        if (this.schemaCache.isOpen) tasks.push(this.schemaCache.quit())

        return Promise.all(tasks).then(
            () => undefined,
            (err) => {
                console.error(err)
            }
        )
    }

    /**
     * Apply pending migration files with the core database connection.
     *
     * @param directory root that contains migration files
     */
    public runMigrations(directory: string): ReturnType<typeof runMigrations> {
        return runMigrations(this.db, directory)
    }

    /**
     * Postgres is always required. Redis is required as well: every process uses it for the schema cache, and nothing turns that off.
     *
     * @returns whether each dependency accepted a command
     */
    public async health(): Promise<{ db: boolean; redis: boolean }> {
        const [db, redis] = await Promise.all([this.dbUp(), this.redisUp()])
        return { db, redis }
    }

    /**
     * @param query
     */
    public async runSql(query: string): Promise<CoreResponse> {
        const reply = new Reply()
        await this.executeSqlQuery(query, reply)
        return coreResponse(reply, undefined, false)
    }

    /**
     * @param table
     * @param schemaName
     * @param data
     */
    public async createRecord(table: string, schemaName: string, data: any): Promise<CoreResponse> {
        const reply = new Reply()
        const schema = await this.validatedSchema(schemaName, data, reply)
        if (!schema) return coreResponse(reply, undefined, false)

        const value = await this.createSingle(table, data, schema)
        return coreResponse(reply, value, true)
    }

    /**
     * @param table
     * @param query
     * @param body
     */
    public async readAll(table: string, query: any, body: any): Promise<CoreResponse> {
        const reply = new Reply()
        const value = await this.getAll(table, query, body, reply)
        return coreResponse(reply, value, true)
    }

    /**
     * @param table
     * @param id
     * @param query
     * @param body
     */
    public async readOne(table: string, id: string, query: any, body: any): Promise<CoreResponse> {
        const reply = new Reply()
        const value = await this.getSingle(table, id, query, body, reply)
        return coreResponse(reply, value, true)
    }

    /**
     * @param table
     * @param id
     */
    public async readHistory(table: string, id: string): Promise<CoreResponse> {
        const reply = new Reply()
        const value = await this.getSingleHistory(table, id, reply)
        return coreResponse(reply, value, true)
    }

    /**
     * @param table
     * @param schemaName
     * @param id
     * @param data
     */
    public async updateRecord(table: string, schemaName: string, id: string, data: any): Promise<CoreResponse> {
        const reply = new Reply()
        const schema = await this.validatedSchema(schemaName, data, reply)
        if (!schema) return coreResponse(reply, undefined, false)

        const value = await this.updateSingle(table, id, data, schema, reply)
        return coreResponse(reply, value, true)
    }

    /**
     * @param table
     */
    public async deleteAllRecords(table: string): Promise<CoreResponse> {
        const reply = new Reply()
        const value = await this.deleteAll(table, reply)
        return coreResponse(reply, value, true)
    }

    /**
     * @param table
     * @param id
     */
    public async deleteRecord(table: string, id: string): Promise<CoreResponse> {
        const reply = new Reply()
        const value = await this.deleteSingle(table, id, reply)
        return coreResponse(reply, value, true)
    }

    /**
     * @param table
     */
    public async dropComponent(table: string): Promise<CoreResponse> {
        const reply = new Reply()
        const value = await this.dropTable(table, reply)
        return coreResponse(reply, value, true)
    }

    private async validatedSchema(schemaName: string, data: any, reply: Reply): Promise<object | undefined> {
        const componentSchema = await this.getComponentSchema(schemaName)

        if (typeof componentSchema === "string") {
            reply.status(500).send(componentSchema)
            return undefined
        }

        if (componentSchema.validator(data) === false) {
            reply.status(400).send(componentSchema.validator.errors)
            return undefined
        }

        return componentSchema.schema
    }

    public async getComponentSchema(component: string): Promise<ComponentSchema | string> {
        const ajv = new Ajv({
            loadSchema: async (uri: string): Promise<any> => {
                try {
                    const res = await fetch(uri)
                    return res.json()
                } catch (error) {
                    throw new Error("Loading error: " + error)
                }
            }
        })

        const discovered = this.discoveredValidators.get(component)

        if (discovered) return discovered

        const rawSchema = this.discoveredSchemas.get(component)

        if (rawSchema) {
            try {
                const validator = await ajv.compileAsync(rawSchema)
                const compiled = {
                    schema: rawSchema,
                    validator
                }

                this.discoveredValidators.set(component, compiled)
                if (!this.redisError) this.schemaCache.set(component, JSON.stringify(rawSchema))

                return compiled
            } catch (err) {
                console.error(err)
                this.discoveredSchemas.delete(component)
            }
        }

        if (!this.redisError) {
            const storedSchemaString = await this.schemaCache.get(component)

            if (storedSchemaString) {
                try {
                    const schemaObject = JSON.parse(storedSchemaString)
                    const validator = await ajv.compileAsync(schemaObject)
                    return {
                        schema: schemaObject,
                        validator
                    }
                } catch (error) {
                    console.log(`Cached schema for ${component} is corrupt, querying for it again`)
                }
            } else {
                console.log(`No cache entry for ${component} schema, requesting schema from server`)
            }
        } else {
            console.log("Schema cache is unavailable")
        }

        const defaultSchema = {
            schema: this.defaultSchema,
            validator: ajv.compile(this.defaultSchema)
        }

        if (argv.schemaBaseUrl === undefined) {
            if (!argv.requireSchema) return defaultSchema

            return "Missing Schema Base Url"
        }

        // TODO should this fall back or error? If scribe can't contact the server then should we be allowing random data in?
        try {
            const schemaUrl = urlJoin(argv.schemaBaseUrl, component, "schema")
            const data = await (await fetch(schemaUrl)).json()

            if (data === null || data === undefined || typeof data !== "object") {
                if (!argv.requireSchema) {
                    console.warn("No schema found, falling back to default schema")
                    return defaultSchema
                }

                return "Failed to get schema at " + schemaUrl
            }

            const validator = await ajv.compileAsync(data)
            if (!this.redisError) this.schemaCache.set(component, JSON.stringify(data))

            return {
                schema: data,
                validator
            }
        } catch (err) {
            console.error(err)
        }

        if (!argv.requireSchema) {
            console.warn("Falling back to default schema")
            return defaultSchema
        }

        return "Failed to look up schema"
    }

    private formatQueryData(data: any, schema: any) {
        const queryData = {
            sqlColumnSchemas: [] as string[],
            sqlColumnNames: [] as string[],
            sqlColumnIndexes: [] as string[],
            dataArray: [] as string[]
        }

        let ignoredKeyCount = 0
        Object.keys(schema.properties).forEach(function (key, index) {
            if (key !== "id") {
                queryData.sqlColumnNames.push(key)
                queryData.sqlColumnIndexes.push(`$${index - ignoredKeyCount + 1}`)
                // TODO sanitize data input
                queryData.dataArray.push(JSON.stringify(data[key]))
                const column = columnDefinition(key, schema.properties[key])

                if (column) queryData.sqlColumnSchemas.push(column)
            } else {
                ignoredKeyCount++
            }
        })

        return queryData
    }

    public async executeSqlQuery(query: string, reply: Reply) {
        try {
            return reply.status(200).send(await this.db.query(query))
        } catch (err) {
            return reply.status(500).send(getErrorMessage(err))
        }
    }

    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    public async createSingle(component: string, data: JSON, schema: object): Promise<any> {
        // make table and record for info sent
        const queryData = this.formatQueryData(data, schema)
        const statements = tableStatements(component, queryData.sqlColumnSchemas)

        const insertQuery = `INSERT INTO ${component}(${queryData.sqlColumnNames.join(",")}) values(${queryData.sqlColumnIndexes.join(
            ","
        )}) RETURNING *`

        const insertHistoryQuery = `INSERT INTO ${component}_history(foreignKey, patches) values($1, CAST ($2 AS JSON)) RETURNING *`
        // TODO do individual try catches so we can roll back the parts that did succeed if needed and so we can res.send error messages
        try {
            await this.db.query(statements.table)
            await this.db.query(statements.history)
            await this.db.query(statements.columns)
            await this.ensureIndexes(component, schema)
            const result = await this.db.query(insertQuery, queryData.dataArray)
            const resultString = JSON.stringify(result[0])
            const dmp = new diff_match_patch()
            const diff = dmp.patch_make(resultString, "")
            const diffValues = [result[0].id, JSON.stringify([dmp.patch_toText(diff)])]

            // TODO what to do with this history result? Nothing?
            await this.db.query(insertHistoryQuery, diffValues)
            return result
        } catch (err) {
            console.log(err)
            return []
        }
    }
    public async getAll(component: string, query: any, body: any, reply: Reply, parentQuery?: string) {
        try {
            let getQuery = `SELECT * FROM ${component}`
            if (!parentQuery) {
                const userFilter = query.filter ? query.filter : body.filter
                const userFilter2 = query.filter2 ? query.filter2 : body.filter2
                const filter2: string[] = []
                if (userFilter2) {
                    for (const filterKey of Object.keys(userFilter2)) {
                        const queryParts = userFilter2[filterKey]
                        if (!Array.isArray(queryParts) || queryParts.length !== 2) {
                            reply.sendStatus(400)
                            return
                        }

                        const [operator, value] = queryParts
                        if (typeof operator !== "string") {
                            reply.sendStatus(400)
                            return
                        }

                        const [column, ...keys] = filterKey.split(".")
                        const columnIdentifier = column + jsonPath(keys, false)

                        let filterValue
                        try {
                            filterValue = JSON.parse(value)
                        } catch (error) {
                            filterValue = value
                        }

                        if (operator === "contains") {
                            if (!Array.isArray(filterValue)) filterValue = [filterValue]

                            // if filter is an empty array the query will return nothing
                            // short circuiting and returning empty array premetively
                            if (filterValue.length === 0) return []
                            filter2.push(pgPromise.as.format("$1:raw @> $2:json", [columnIdentifier, filterValue]))
                        } else if (operator === "is one of") {
                            if (!Array.isArray(filterValue)) {
                                filterValue = filterValue
                            } else {
                                // if filter is an empty array the query will return nothing
                                // short circuiting and returning empty array premetively
                                if (filterValue.length === 0) return []
                                filterValue = filterValue.join(",")
                            }

                            filter2.push(pgPromise.as.format("$1:raw IN ($2:json)", [columnIdentifier, filterValue]))
                        } else {
                            reply.sendStatus(400)
                            return
                        }
                    }
                }

                let rawFilter = undefined
                try {
                    rawFilter = typeof userFilter === "string" ? JSON.parse(userFilter) : userFilter
                } catch (error) {
                    reply.status(400)
                    return "Failed to parse filter"
                }

                const filters: string[] = []
                if (rawFilter) {
                    for (const key of Object.keys(rawFilter)) {
                        const [column, ...keys] = key.split(".")
                        let filterArray: Array<any>
                        if (rawFilter[key] instanceof Array) filterArray = rawFilter[key] as Array<any>
                        else filterArray = [rawFilter[key]]

                        const filterString = pgPromise.as.value(column) + jsonPath(keys, true)

                        // if filter is an empty array the query will return nothing
                        // short circuiting and returning empty array premetively
                        if (filterArray.length === 0) return []
                        const stringifiedFilterArray = filterArray.map((x) => {
                            if (typeof x !== "string") return `${pgPromise.as.json(x)}`

                            return `${pgPromise.as.text(x)}`
                        })

                        filters.push(`${filterString} IN (${stringifiedFilterArray.join(",")})`)
                    }
                }

                if (filters.length > 0 || filter2.length > 0) getQuery += " WHERE " + [...filters, ...filter2].join(" AND ")

                getQuery += " ORDER BY id"
            } else {
                getQuery = parentQuery
            }

            let filteredResponse: any[] = await this.db.query(getQuery)

            const timeMachineQuery = query.timeMachine ? query.timeMachine : body.timeMachine

            if (timeMachineQuery) {
                let timeMachine: any
                try {
                    timeMachine = JSON.parse(timeMachineQuery)
                } catch (error) {
                    timeMachine = timeMachineQuery
                }

                if (timeMachine.key && timeMachine.timestamp) {
                    const allHistory = await this.getAllHistory(component, filteredResponse, reply)

                    if (typeof allHistory !== "string") {
                        const timestamp = DateTime.fromISO(timeMachine.timestamp)

                        filteredResponse = allHistory.map((history) => {
                            history.history.sort((a: any, b: any) => {
                                const aDate = DateTime.fromISO(get(timeMachine.key, a))
                                const bDate = DateTime.fromISO(get(timeMachine.key, b))
                                return aDate >= bDate ? -1 : 1
                            })

                            return history.history.find((x: any) => {
                                const xDate = DateTime.fromISO(get(timeMachine.key, x))
                                return xDate <= timestamp
                            })
                        })
                    }
                }
            }

            if (query.groupBy && typeof query.groupBy === "string") {
                filteredResponse = filteredResponse.reduce((grouped, item) => {
                    const key = get(query.groupBy, item)
                    grouped[key] = grouped[key] || []
                    grouped[key].push(item)
                    return grouped
                }, {})
            }

            return filteredResponse
        } catch (err) {
            // relation does not exist so get request is going to return nothing
            if (isPgPromiseError(err) && err.code === "42P01") return []

            console.error(err)
            reply.status(500)
            return "Failed to get record"
        }
    }

    public async getSingle(component: string, id: string, query: any, body: any, reply: Reply): Promise<any[] | string | undefined> {
        query.filter = JSON.stringify({
            id
        })

        const parents = query.parents ? query.parents : body.parents
        const parentQuery = parents
            ? `
                with RECURSIVE c as (
                    Select *, 0 as depth from ${component} where id = ${id}
                
                    Union All
                
                    select ${component}.*, c.depth + 1
                    from ${component}
                    JOIN c ON ${component}.id = CAST(c.data ->> '${parents}' as integer)
                )
                
                Select * from c
                ORDER BY depth 
            `
            : undefined

        const children = query.children ? query.children : body.children
        const childQuery = children
            ? `
                with RECURSIVE c as (
                    Select *, 0 as depth from ${component} where id = ${id}
                
                    Union All
                
                    select ${component}.*, c.depth + 1
                    from ${component}
                    JOIN c ON CAST(${component}.data ->> '${children}' as integer) = c.id
                )
                
                Select * from c
                ORDER BY depth 
            `
            : undefined

        const referenceComponent = query.referenceComponent ? query.referenceComponent : body.referenceComponent
        const referencePath = query.referencePath ? query.referencePath : body.referencePath
        const referenceQuery = referenceComponent
            ? referenceLookupQuery(referenceComponent, String(referencePath ?? pluralize(component)), id)
            : undefined

        if (childQuery && parentQuery) {
            reply.status(400).send("Cannot query for parents and children at the same time.")
            return "Bad Request"
        }

        if ((childQuery || parentQuery) && referenceQuery) {
            reply.status(400).send("Cannot query for parents/children and references at the same time.")
            return "Bad Request"
        }

        try {
            const response = await this.getAll(component, query, body, reply, parentQuery ?? childQuery ?? referenceQuery)
            return response
        } catch (err) {
            // relation does not exist so get request is going to return nothing
            if (isPgPromiseError(err) && err.code === "42P01") return []

            console.error(err)
            reply.status(500)
            return "Failed to get record"
        }
    }

    public async getSingleHistory(component: string, id: string, reply: Reply): Promise<any[] | string> {
        try {
            let rawHistory = await this.getSingleHistoryRaw(component, id)
            rawHistory = rawHistory[0]
            let currentVersion: any = await this.getSingle(component, id, {}, {}, reply)

            currentVersion = JSON.stringify(currentVersion[0])
            const dmp = new diff_match_patch()
            const oldVersions = []
            oldVersions.push(JSON.parse(currentVersion))
            if (rawHistory) {
                // ignore original empty object hence >= 1
                for (let i = rawHistory.patches.length - 1; i >= 1; i--) {
                    try {
                        const nextVersion = dmp.patch_apply(dmp.patch_fromText(rawHistory.patches[i]), currentVersion)[0]
                        oldVersions.push(JSON.parse(nextVersion))
                        currentVersion = nextVersion
                    } catch (err) {
                        continue
                    }
                }
            }

            return oldVersions
        } catch (err) {
            // relation does not exist so get request is going to return nothing
            if (isPgPromiseError(err) && err.code === "42P01") return []

            console.error(err)
            reply.status(500)
            return "Failed to get record"
        }
    }

    public async getAllHistory(component: string, entries: any[], reply: Reply): Promise<string | Array<{ id: string; history: any }>> {
        try {
            const allHistory = []
            for (const entry of entries) {
                // TODO speed this up by hitting the db only once
                const history = await this.getSingleHistory(component, entry.id, reply)
                if (typeof history !== "string") {
                    allHistory.push({
                        id: entry.id,
                        history: history
                    })
                }
            }

            return allHistory
        } catch (err) {
            // relation does not exist so get request is going to return nothing
            if (isPgPromiseError(err) && err.code === "42P01") return []

            console.error(err)
            reply.status(500)
            return "Failed to get records"
        }
    }

    public async updateSingle(component: string, id: string, data: JSON, schema: object, reply: Reply): Promise<any> {
        const queryData = this.formatQueryData(data, schema)

        const updateQuery = `UPDATE ${component} SET (${queryData.sqlColumnNames.join(",")}) = (${queryData.sqlColumnIndexes.join(
            ","
        )}) WHERE id = ${id} RETURNING *`

        const updateHistoryQuery = `UPDATE ${component}_history SET patches = $1 WHERE foreignKey = ${id} RETURNING *`
        const ensureAllColumnsExistQuery = tableStatements(component, queryData.sqlColumnSchemas).columns

        const insertHistoryQuery = `INSERT INTO ${component}_history(foreignKey, patches) values($1, CAST ($2 AS JSON)) RETURNING *`
        try {
            const oldVersion = await this.getSingle(component, id, {}, {}, reply)
            if (!oldVersion) {
                reply.sendStatus(500)
                return
            }

            const oldHistory = await this.getSingleHistoryRaw(component, id)
            await this.db.query(ensureAllColumnsExistQuery)
            await this.ensureIndexes(component, schema)
            const result = await this.db.query(updateQuery, queryData.dataArray)
            const dmp = new diff_match_patch()
            const diff = dmp.patch_make(JSON.stringify(result[0]), JSON.stringify(oldVersion[0]))

            if (!oldHistory || oldHistory.length === 0) {
                const diffValues = [result[0].id, JSON.stringify([dmp.patch_toText(diff)])]

                // TODO what to do with this history result? Nothing?
                await this.db.query(insertHistoryQuery, diffValues)
            } else {
                oldHistory[0].patches.push(dmp.patch_toText(diff))
                // TODO what to do with this history result? Nothing?
                await this.db.query(updateHistoryQuery, JSON.stringify(oldHistory[0].patches))
            }

            return result
        } catch (err) {
            console.error(err)
            reply.status(500)
            return "Failed to update record"
        }
    }

    public async deleteSingle(component: string, id: string, reply: Reply): Promise<any> {
        const deleteQuery = `DELETE FROM ${component} WHERE id=$1`
        try {
            const response = await this.db.query(deleteQuery, id)
            return response
        } catch (err) {
            console.error(err)
            reply.status(500)
            return "Failed to delete record"
        }
    }

    public async deleteAll(component: string, reply: Reply): Promise<any> {
        const deleteQuery = `TRUNCATE ${component} RESTART IDENTITY CASCADE`
        try {
            const response = await this.db.query(deleteQuery)
            return response
        } catch (err) {
            console.error(err)
            reply.status(500)
            return "Failed to delete records"
        }
    }

    public async dropTable(component: string, reply: Reply) {
        const deleteAllQuery = `DROP TABLE IF EXISTS ${component}, ${component}_history`
        try {
            const response = await this.db.query(deleteAllQuery)
            this.indexMemo.delete(component.toLowerCase())
            return response
        } catch (err) {
            console.error(err)
            reply.status(500)
            return "Failed to drop table"
        }
    }

    /**
     * Build the history index and the indexes a component schema declares with `x-scribe-index`.
     * Runs once per process and component until the set changes. Never throws and never drops an index.
     *
     * @param component component table
     * @param schema component schema
     */
    private async ensureIndexes(component: string, schema: object): Promise<void> {
        const warnings: string[] = []
        const specs = [historyIndexSpec(component), ...collectIndexSpecs(component, schema as IndexableSchema, (message) => warnings.push(message))]
        // Warnings go in the signature so a bad flag logs once, not on every write.
        const signature = [...warnings, ...specs.map((spec) => spec.statement)].join("\n")
        const key = component.toLowerCase()

        if (this.indexMemo.get(key) === signature) return

        // Written before the builds start so concurrent writes do not start a second round.
        this.indexMemo.set(key, signature)
        warnings.forEach((message) => console.warn(message))

        for (const spec of specs) {
            // The guard counts per table, so a timeout on the history table leaves the component table's indexes alone.
            const tableKey = spec.table.toLowerCase()

            if (this.indexTimedOut.has(tableKey)) continue

            try {
                await this.db.tx(async (t) => {
                    await t.none("SET LOCAL statement_timeout = 5000")
                    await t.none(spec.statement)
                })
            } catch (err) {
                if (isPgPromiseError(err) && err.code === "57014") {
                    this.indexTimedOut.add(tableKey)
                    console.warn(
                        `Scribe: building index ${spec.name} took over 5 seconds and was cancelled. Skipping the remaining indexes on ${spec.table} until restart. See the Indexes section of the README to build it without blocking writes.`
                    )
                } else {
                    console.warn(`Scribe: failed to build index ${spec.name}: ${getErrorMessage(err)}`)
                }
            }
        }
    }

    /**
     * Create what a component's schema asks for without waiting for a write: the tables, missing columns, the declared indexes and the history index.
     * Indexes are built one at a time with `CREATE INDEX CONCURRENTLY` and no statement timeout.
     * The only index this drops is an invalid one under a name it is building. Tables, columns and valid indexes are never changed or dropped.
     *
     * @param component `Widget` or `Widget/Part`
     * @returns whether every wanted index exists and is valid at the end
     */
    public async schemaApply(component: string): Promise<boolean> {
        if (!COMPONENT_NAME.test(component)) {
            console.error(`Scribe: ${JSON.stringify(component)} is not a component name. Use Name or Name/Name with letters, digits and _.`)
            return false
        }

        const componentSchema = await this.getComponentSchema(component)

        if (typeof componentSchema === "string") {
            console.error(`Scribe: schema lookup for ${component} failed: ${componentSchema}`)
            return false
        }

        const table = component.replace("/", "_")
        const schema = componentSchema.schema === this.defaultSchema ? undefined : (componentSchema.schema as IndexableSchema)
        const lockKey = `scribe schema apply ${table.toLowerCase()}`

        try {
            // A session lock, so the whole run stays on this one connection and outside a transaction.
            return await this.db.task(async (t) => {
                const { locked } = await t.one("SELECT pg_try_advisory_lock(hashtext($1)) AS locked", [lockKey])

                if (!locked) {
                    console.error(`Scribe: another schema apply run for ${component} is in progress`)
                    return false
                }

                try {
                    await t.none("SET statement_timeout = 0")
                    return await this.applySchemaOn(t, component, table, schema)
                } finally {
                    await t.none("RESET statement_timeout")
                    await t.one("SELECT pg_advisory_unlock(hashtext($1))", [lockKey])
                }
            })
        } catch (err) {
            console.error(`Scribe: schema apply for ${component} failed: ${getErrorMessage(err)}`)
            return false
        }
    }

    private async applySchemaOn(
        t: pgPromise.ITask<Record<string, never>>,
        component: string,
        table: string,
        schema?: IndexableSchema
    ): Promise<boolean> {
        const lower = table.toLowerCase()

        if (schema) {
            const columns = Object.entries(schema.properties ?? {})
                .filter(([key]) => key !== "id")
                .map(([key, property]) => columnDefinition(key, property))
                .filter((column): column is string => column !== undefined)

            const statements = tableStatements(table, columns)

            await t.none(statements.table)
            console.log(`Scribe: table ${lower} is in place`)
            await t.none(statements.history)
            console.log(`Scribe: table ${lower}_history is in place`)

            if (columns.length > 0) {
                await t.none(statements.columns)
                console.log(`Scribe: columns on ${lower} are in place`)
            }
        } else {
            const { found } = await t.one("SELECT to_regclass($1) IS NOT NULL AS found", [table])

            if (!found) {
                console.error(`Scribe: no schema found for ${component} and no table ${lower}. Nothing to apply.`)
                return false
            }

            console.log(`Scribe: no schema found for ${component}. Building the history index only.`)
        }

        const specs = [...(schema ? collectIndexSpecs(table, schema) : []), historyIndexSpec(table)]
        const names = specs.map((spec) => spec.name)
        const before = await indexValidity(t, names)

        for (const spec of specs) {
            const valid = before.get(spec.name)

            if (valid) {
                console.log(`Scribe: index ${spec.name} already exists`)
                continue
            }

            try {
                if (valid === false) {
                    console.warn(`Scribe: index ${spec.name} is invalid, left by a failed or killed build`)
                    await dropInvalidIndex(t, spec.name)
                }

                await t.none(spec.statement.replace("CREATE INDEX", "CREATE INDEX CONCURRENTLY"))
                console.log(`Scribe: built index ${spec.name}`)
            } catch (err) {
                console.error(`Scribe: failed to build index ${spec.name}: ${getErrorMessage(err)}`)
                await dropInvalidIndex(t, spec.name).catch((dropErr) =>
                    console.error(`Scribe: failed to drop invalid index ${spec.name}: ${getErrorMessage(dropErr)}`)
                )
            }
        }

        const after = await indexValidity(t, names)
        return names.every((name) => after.get(name) === true)
    }

    private async dbUp(): Promise<boolean> {
        try {
            await this.db.one("SELECT 1 AS ok")
            return true
        } catch (err) {
            console.error(err)
            return false
        }
    }

    private async redisUp(): Promise<boolean> {
        try {
            await this.redisStartup
            if (!this.schemaCache.isOpen) return false

            const pong = await this.schemaCache.ping()
            return String(pong) === "PONG"
        } catch (err) {
            console.error(err)
            return false
        }
    }

    private async getSingleHistoryRaw(component: string, id: string) {
        const getQuery = `SELECT * FROM ${component}_history WHERE foreignKey=$1`
        try {
            const response = await this.db.query(getQuery, id)
            return response
        } catch (err) {
            return err
        }
    }
}
