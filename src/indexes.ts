import pgPromise from "pg-promise"

const METHODS = ["btree", "gin"] as const
const MAX_NAME_BYTES = 63

type IndexMethod = typeof METHODS[number]

export interface SchemaProperty {
    type?: unknown
    "x-scribe-index"?: unknown
    properties?: Record<string, SchemaProperty>
}

export interface IndexableSchema {
    properties?: Record<string, SchemaProperty>
}

export interface IndexSpec {
    name: string
    table: string
    statement: string
}

/**
 * Build the `->` chain below a column. `filter` ends it in text (`->>`), `filter2` keeps `jsonb`.
 *
 * @param keys keys below the column
 * @param endsInText whether the last arrow is `->>`
 */
export function jsonPath(keys: string[], endsInText: boolean): string {
    return keys.map((key, i) => `${endsInText && i === keys.length - 1 ? "->>" : "->"}${pgPromise.as.text(key)}`).join("")
}

/**
 * The index on `foreignKey` in a component's history table. Every history lookup filters on that column.
 * It is plain and not unique, so the build cannot fail on a record that has two history rows.
 *
 * @param table component table
 */
export function historyIndexSpec(table: string): IndexSpec {
    const historyTable = `${table}_history`
    const name = `${historyTable}_foreignkey_idx`.toLowerCase()

    return { name, table: historyTable, statement: `CREATE INDEX IF NOT EXISTS ${name} ON ${historyTable} USING btree (foreignKey)` }
}

/**
 * Collect one index per valid `x-scribe-index` flag in a component schema.
 * Flags are read on top-level properties and on properties reached through `properties` only.
 *
 * @param table component table
 * @param schema component schema
 * @param warn receives one message per skipped flag
 */
export function collectIndexSpecs(table: string, schema: IndexableSchema, warn: (message: string) => void = (m) => console.warn(m)): IndexSpec[] {
    const specs: IndexSpec[] = []
    const names = new Set<string>()

    const visit = (properties: Record<string, SchemaProperty> | undefined, path: string[]) => {
        for (const [key, property] of Object.entries(properties ?? {})) {
            const here = [...path, key]
            const flag = property["x-scribe-index"]

            if (flag !== undefined) add(here, property, flag)
            visit(property.properties, here)
        }
    }

    const add = (path: string[], property: SchemaProperty, flag: unknown) => {
        const label = `${table} ${path.join(".")}`

        if (!METHODS.includes(flag as IndexMethod)) {
            warn(`Scribe: ignoring x-scribe-index ${JSON.stringify(flag)} on ${label}. Use "gin" or "btree".`)
            return
        }

        const method = flag as IndexMethod

        if (method === "btree" && (property.type === "object" || property.type === "array")) {
            warn(`Scribe: ignoring x-scribe-index "btree" on ${label}. A btree cannot serve a property of type ${property.type}.`)
            return
        }

        const name = `${table}_${path.join("_")}_${method}_idx`.toLowerCase().replace(/[^a-z0-9_]/g, "_")

        if (Buffer.byteLength(name) > MAX_NAME_BYTES) {
            warn(`Scribe: ignoring x-scribe-index on ${label}. The index name ${name} is over ${MAX_NAME_BYTES} bytes.`)
            return
        }

        if (names.has(name)) {
            warn(`Scribe: ignoring x-scribe-index on ${label}. Another flag already uses the index name ${name}.`)
            return
        }

        names.add(name)
        const [column, ...keys] = path
        const target = keys.length === 0 ? column : `(${column}${jsonPath(keys, method === "btree")})`
        const opclass = method === "gin" ? " jsonb_path_ops" : ""

        specs.push({
            name,
            table,
            statement: `CREATE INDEX IF NOT EXISTS ${name} ON ${table} USING ${method} (${target}${opclass})`
        })
    }

    visit(schema.properties, [])

    return specs
}
