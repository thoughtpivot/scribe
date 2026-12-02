# Glossary

**Component.** A named kind of record, such as `Widget`. It has a schema, a component table and a history table. `Widget/Part` is a subcomponent and uses the table `Widget_Part`.

**Component table.** The Postgres table that holds a component's current records. Scribe creates it on the first write.

**History table.** The table `<component>_history`. It holds one row per record with the patches that rebuild earlier versions.

**Declared index.** An index a component schema asks for with `x-scribe-index`.

**Automatic path.** The step that runs on a component's first write in each process and builds its declared indexes.

**Migration.** A `*.migration.ts`, `.js` or `.mjs` file with an `up(db)` function. The runner applies each filename once and records it in `scribe_migrations`.

**Reference.** A record id held in an array under `data` in another component's record. The key that holds the array is the reference path. It defaults to the plural of the referenced component's name. A single parent id read with `parents` or `children` is not a reference.

**Reference lookup.** A read that returns the records of one component whose reference path contains a given record's id.
