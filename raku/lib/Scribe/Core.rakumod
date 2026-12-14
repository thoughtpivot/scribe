unit class Scribe::Core;

use DB::Pg;
use JSON::Fast;
use Cro::HTTP::Client;

use Scribe::Config;
use Scribe::SchemaDiscovery;
use Scribe::SchemaValidator;
use Scribe::DiffMatchPatch;
use Scribe::Pluralize;
use Scribe::RedisCache;
use Scribe::Migrations;

class Response is export {
    has Int $.status = 200;
    has Str $.content-type = 'application/json; charset=utf-8';
    has $.body;
    has Bool $.is-json = True;
    has Bool $.empty = False;
}

has Scribe::Config $.config is required;
has $.pg is rw;
has %.default-schema;
has %.discovered-schemas;
has %!discovered-validators;
has Scribe::RedisCache $.schema-cache;
has Lock $!schema-lock = Lock.new;

sub pg-quote-conninfo-val(Str $val --> Str) {
    my $escaped = $val.subst('\\', '\\\\', :g).subst("'", "\\'", :g);
    return "'$escaped'";
}

sub build-conninfo(Scribe::Config $cfg, Str :$dbname = $cfg.db-name --> Str) is export {
    my @parts;
    @parts.push("host=" ~ pg-quote-conninfo-val($cfg.db-host)) if $cfg.db-host ne '';
    @parts.push("port=" ~ $cfg.db-port);
    @parts.push("user=" ~ pg-quote-conninfo-val($cfg.db-user)) if $cfg.db-user ne '';
    @parts.push("password=" ~ pg-quote-conninfo-val($cfg.db-pass)) if $cfg.db-pass ne '';
    @parts.push("dbname=" ~ pg-quote-conninfo-val($dbname)) if $dbname ne '';
    @parts.push("sslmode=require") if $cfg.use-ssl || $cfg.use-iam-connection;
    return @parts.join(' ');
}

sub quote-pg-ident(Str $ident --> Str) {
    return '"' ~ $ident.subst('"', '""', :g) ~ '"';
}

sub try-create-db(Scribe::Config $cfg) is export {
    my $admin-pg = DB::Pg.new(conninfo => build-conninfo($cfg, :dbname<postgres>));
    LEAVE { try { $admin-pg.finish } }
    try {
        $admin-pg.execute("CREATE DATABASE " ~ quote-pg-ident($cfg.db-name));
        CATCH {
            when DB::Pg::Error::FatalError {
                # 42P04 = duplicate_database
                return if .state eq '42P04';
                .rethrow;
            }
        }
    }
}

sub load-default-schema(--> Hash) is export {
    my $res = %?RESOURCES<default.table.schema.json>;
    if $res.defined && $res.IO.e {
        return from-json($res.IO.slurp(:enc<utf-8>));
    }
    # Fallback relative to source tree when run without META6 resources
    my $fallback = $?FILE.IO.parent.parent.parent.add('resources').add('default.table.schema.json');
    if $fallback.e {
        return from-json($fallback.slurp(:enc<utf-8>));
    }
    die "Could not locate default.table.schema.json";
}

submethod TWEAK(:$schema-override, :$pg-client, :$redis-cache) {
    %!default-schema = $schema-override.defined ?? %($schema-override) !! load-default-schema();

    my $app-home = resolve-app-home($!config.app-home);
    my @excludes = configured-exclude-paths($!config.exclude-paths);
    %!discovered-schemas = discover-component-schemas($app-home, @excludes);

    $!pg = $pg-client // DB::Pg.new(conninfo => build-conninfo($!config));
    $!schema-cache = $redis-cache // Scribe::RedisCache.new(
        host              => $!config.redis-host,
        port              => $!config.redis-port,
        db                => $!config.redis-schema-db,
        reconnect-timeout => $!config.redis-reconnect-timeout,
    );
}

method close {
    try { $!pg.finish } if $!pg.defined;
    try { $!schema-cache.close } if $!schema-cache.defined;
}

method run-migrations(Str $directory --> Hash) {
    return Scribe::Migrations::run-migrations($!pg, $directory);
}

method health(--> Hash) {
    my Bool $db-ok = self!db-up;
    my Bool $redis-ok = self!redis-up;
    return %(
        db    => $db-ok,
        redis => $redis-ok,
    );
}

method !db-up(--> Bool) {
    try {
        my $res = $!pg.query("SELECT 1 AS ok");
        my @rows = $res.hashes;
        return @rows.elems == 1 && @rows[0]<ok> == 1;
        CATCH {
            default {
                note $_;
                return False;
            }
        }
    }
}

method !redis-up(--> Bool) {
    return $!schema-cache.ping;
}

# --- JSON / Postgres Helpers ---

sub format-pg-datetime(DateTime $dt --> Str) is export {
    my $u = $dt.utc;
    my $sec = $u.second;
    my $whole = $sec.floor;
    my $ms = (($sec - $whole) * 1000).round;
    if $ms >= 1000 {
        return format-pg-datetime(DateTime.new($u.Instant + 1));
    }
    return sprintf('%04d-%02d-%02dT%02d:%02d:%02d.%03dZ',
        $u.year, $u.month, $u.day, $u.hour, $u.minute, $whole, $ms);
}

sub parse-iso-datetime($val --> DateTime) {
    return DateTime unless $val.defined;
    return $val.utc if $val ~~ DateTime;
    my $s = $val.Str.trim;
    return DateTime if $s eq '';
    $s ~~ s/ ' ' /T/;
    return try { DateTime.new($s).utc } // DateTime;
}

sub normalize-pg-results($res --> List) {
    # Returns ($rows-array, $columns-array)
    return ([], []) unless $res ~~ DB::Pg::Results;
    my @cols = $res.columns.list;
    my @rows;

    for $res.arrays -> @vals {
        my %row;
        for ^@cols.elems -> $i {
            my $col = @cols[$i];
            my $v = @vals[$i];
            if !$v.defined {
                %row{$col} = Any;
            } elsif $v ~~ DateTime {
                %row{$col} = format-pg-datetime($v);
            } else {
                %row{$col} = $v;
            }
        }
        @rows.push(%row);
    }

    return (@rows, @cols);
}

sub canonical-json($v --> Str) {
    return 'null' unless $v.defined;
    return ($v ?? 'true' !! 'false') if $v ~~ Bool;
    if $v ~~ Associative {
        # Match Postgres jsonb canonical key order (key length, then lexicographical)
        # so JSON strings match Node/Bun JSON.stringify(pgResult[0]) byte-for-byte.
        my @keys = $v.keys.sort({ $^a.chars <=> $^b.chars || $^a cmp $^b });
        return '{' ~ @keys.map({ to-json($_, :!pretty) ~ ':' ~ canonical-json($v{$_}) }).join(',') ~ '}';
    }
    if $v ~~ Positional {
        return '[' ~ $v.map({ canonical-json($_) }).join(',') ~ ']';
    }
    return to-json($v, :!pretty);
}

sub ordered-row-json(%row, @cols --> Str) {
    my @keys = @cols.elems > 0 ?? @cols !! %row.keys.sort;
    my @pairs;
    for @keys -> $k {
        next unless %row{$k}:exists;
        @pairs.push(to-json($k, :!pretty) ~ ':' ~ canonical-json(%row{$k}));
    }
    return '{' ~ @pairs.join(',') ~ '}';
}

sub dot-get(Str $path, $obj) {
    return Any unless $obj.defined;
    my $cur = $obj;
    for $path.split('.') -> $seg {
        if $cur ~~ Associative && ($cur{$seg}:exists) && $cur{$seg}.defined {
            $cur = $cur{$seg};
        } else {
            return Any;
        }
    }
    return $cur;
}

sub sql-text(Str $s --> Str) {
    return "'" ~ $s.subst("'", "''", :g) ~ "'";
}

sub sql-value(Str $s --> Str) {
    return $s.subst("'", "''", :g);
}

sub sql-json($v --> Str) {
    return sql-text(to-json($v, :!pretty));
}

sub url-join(Str $base, *@parts --> Str) {
    my $url = $base.subst(/ '/' + $ /, '');
    for @parts -> $p {
        my $clean = $p.subst(/^ '/' + /, '').subst(/ '/' + $ /, '');
        $url ~= '/' ~ $clean if $clean ne '';
    }
    return $url;
}

sub is-pg-missing-table($err --> Bool) {
    return $err ~~ DB::Pg::Error::FatalError && $err.state eq '42P01';
}

# --- Schema Resolution ---

method get-component-schema(Str $component) {
    my $cached = $!schema-lock.protect: { %!discovered-validators{$component} };
    return $cached if $cached.defined;

    my $raw-discovered = $!schema-lock.protect: { %!discovered-schemas{$component} };
    if $raw-discovered.defined {
        try {
            my $validator = Scribe::SchemaValidator.new(schema => %($raw-discovered));
            my %compiled = %( schema => $raw-discovered, validator => $validator );
            $!schema-lock.protect: { %!discovered-validators{$component} = %compiled };
            $!schema-cache.set($component, to-json($raw-discovered, :!pretty)) unless $!schema-cache.redis-error;
            return %compiled;
            CATCH {
                default {
                    note $_;
                    $!schema-lock.protect: { %!discovered-schemas{$component}:delete };
                }
            }
        }
    }

    if !$!schema-cache.redis-error {
        my $stored = $!schema-cache.get($component);
        if $stored.defined && $stored ne '' {
            try {
                my $schema-obj = from-json($stored);
                if $schema-obj ~~ Hash {
                    my $validator = Scribe::SchemaValidator.new(schema => %($schema-obj));
                    return %( schema => $schema-obj, validator => $validator );
                }
                CATCH {
                    default {
                        say "Cached schema for $component is corrupt, querying for it again";
                    }
                }
            }
        } else {
            say "No cache entry for $component schema, requesting schema from server";
        }
    } else {
        say "Schema cache is unavailable";
    }

    my %default-entry = %(
        schema    => %!default-schema,
        validator => Scribe::SchemaValidator.new(schema => %!default-schema),
    );

    if !$!config.schema-base-url.defined || $!config.schema-base-url eq '' {
        return %default-entry unless $!config.require-schema;
        return "Missing Schema Base Url";
    }

    my $schema-url = url-join($!config.schema-base-url, $component, 'schema');
    try {
        my $resp = await Cro::HTTP::Client.get($schema-url);
        my $text = await $resp.body-text;
        my $data = from-json($text);

        if !$data.defined || $data !~~ Hash {
            if !$!config.require-schema {
                note "No schema found, falling back to default schema";
                return %default-entry;
            }
            return "Failed to get schema at $schema-url";
        }

        my $validator = Scribe::SchemaValidator.new(schema => %($data));
        $!schema-cache.set($component, to-json($data, :!pretty)) unless $!schema-cache.redis-error;
        return %( schema => $data, validator => $validator );
        CATCH {
            default {
                note $_;
            }
        }
    }

    if !$!config.require-schema {
        note "Falling back to default schema";
        return %default-entry;
    }

    return "Failed to look up schema";
}

method !validated-schema(Str $schema-name, $data) {
    my $component-schema = self.get-component-schema($schema-name);
    if $component-schema ~~ Str {
        return (Nil, Response.new(status => 500, content-type => 'text/html; charset=utf-8', body => $component-schema, is-json => False));
    }

    my %check = $component-schema<validator>.validate($data);
    unless %check<valid> {
        return (Nil, Response.new(status => 400, body => %check<errors>));
    }

    return ($component-schema<schema>, Nil);
}

# --- Column / Query Formatting ---

method !format-query-data($data, %schema --> Hash) {
    my Str @col-schemas;
    my Str @col-names;
    my Str @col-indexes;
    my @data-array;

    my %props = (%schema<properties>:exists && %schema<properties> ~~ Associative) ?? %(%schema<properties>) !! ();
    my $param-idx = 0;

    for %props.keys.sort -> $key {
        next if $key eq 'id';
        $param-idx++;
        @col-names.push($key);
        @col-indexes.push("\$$param-idx");

        my $prop = %props{$key};
        my $type = ($prop ~~ Associative && ($prop<type>:exists)) ?? $prop<type>.Str !! '';
        my $fmt  = ($prop ~~ Associative && ($prop<format>:exists)) ?? $prop<format>.Str !! '';

        if $data ~~ Associative && ($data{$key}:exists) {
            my $val = $data{$key};
            if $type eq 'string' && $fmt ne 'date-time' {
                # Match Node/Bun core.ts which passes JSON.stringify(val) for text columns
                @data-array.push(to-json($val, :!pretty));
            } elsif $type eq 'object' || $type eq 'array' || $type eq 'integer' || $type eq 'number' || $type eq 'boolean' || ($type eq 'string' && $fmt eq 'date-time') {
                @data-array.push($val);
            } else {
                @data-array.push(to-json($val, :!pretty));
            }
        } else {
            @data-array.push(Any);
        }

        given $type {
            when 'integer' {
                @col-schemas.push("$key integer");
            }
            when 'string' {
                if $fmt eq 'date-time' {
                    @col-schemas.push("$key timestamptz");
                } else {
                    @col-schemas.push("$key text");
                }
            }
            when 'object' {
                @col-schemas.push("$key jsonb");
            }
            when 'number' {
                @col-schemas.push("$key float8");
            }
            when 'boolean' {
                @col-schemas.push("$key boolean");
            }
            when 'array' {
                @col-schemas.push("$key jsonb");
            }
            default {
                @col-schemas.push("$key text");
            }
        }
    }

    return %(
        sql-column-schemas => @col-schemas,
        sql-column-names   => @col-names,
        sql-column-indexes => @col-indexes,
        data-array         => @data-array,
    );
}

# --- Public Core Operations ---

method reject-sql-body($body) {
    unless $body ~~ Associative && ($body<query>:exists) && $body<query> ~~ Str {
        return Response.new(
            status       => 400,
            content-type => 'text/html; charset=utf-8',
            body         => 'Missing query property.',
            is-json      => False,
        );
    }
    return Nil;
}

method run-sql(Str $query --> Response) {
    try {
        my $res = $!pg.query($query);
        my ($rows, $) = normalize-pg-results($res);
        return Response.new(status => 200, body => $rows);
        CATCH {
            default {
                return Response.new(
                    status       => 500,
                    content-type => 'text/html; charset=utf-8',
                    body         => .message,
                    is-json      => False,
                );
            }
        }
    }
}

method create-record(Str $table, Str $schema-name, $data --> Response) {
    my ($schema, $err-resp) = self!validated-schema($schema-name, $data);
    return $err-resp if $err-resp.defined;

    my %qd = self!format-query-data($data, %($schema));
    my @col-schemas = @(%qd<sql-column-schemas>);
    my @col-names   = @(%qd<sql-column-names>);
    my @col-indexes = @(%qd<sql-column-indexes>);
    my @data-array  = @(%qd<data-array>);

    my $create-cols = @col-schemas.elems > 0 ?? ', ' ~ @col-schemas.join(',') !! '';
    my $create-sql = "CREATE TABLE IF NOT EXISTS {$table}(id serial PRIMARY KEY$create-cols)";
    my $create-history-sql = "CREATE TABLE IF NOT EXISTS {$table}_history(id serial PRIMARY KEY, foreignKey integer REFERENCES $table (id) ON DELETE CASCADE, patches json)";
    my $alter-sql = @col-schemas.elems > 0
        ?? "ALTER TABLE $table ADD COLUMN IF NOT EXISTS " ~ @col-schemas.join(', ADD COLUMN IF NOT EXISTS ')
        !! Str;
    my $insert-sql = @col-names.elems > 0
        ?? "INSERT INTO {$table}(" ~ @col-names.join(',') ~ ") VALUES(" ~ @col-indexes.join(',') ~ ") RETURNING *"
        !! "INSERT INTO $table DEFAULT VALUES RETURNING *";
    my $insert-history-sql = "INSERT INTO {$table}_history(foreignKey, patches) VALUES(\$1, \$2) RETURNING *";

    try {
        $!pg.execute($create-sql);
        $!pg.execute($create-history-sql);
        $!pg.execute($alter-sql) if $alter-sql.defined;
        my $res = $!pg.query($insert-sql, |@data-array);
        my ($rows, $cols) = normalize-pg-results($res);
        if $rows.elems > 0 {
            my $row-str = ordered-row-json(%($rows[0]), @$cols);
            my @diff = patch-make($row-str, '');
            $!pg.query($insert-history-sql, $rows[0]<id>, [patch-to-text(@diff)]);
        }
        return Response.new(status => 200, body => $rows);
        CATCH {
            default {
                note $_;
                return Response.new(status => 200, body => []);
            }
        }
    }
}

method read-all(Str $table, %query, $body, Str :$parent-query --> Response) {
    my %body-hash = $body ~~ Associative ?? %($body) !! ();

    try {
        my $get-query = "SELECT * FROM $table";

        if !$parent-query.defined {
            my $user-filter  = %query<filter>:exists  ?? %query<filter>  !! %body-hash<filter>;
            my $user-filter2 = %query<filter2>:exists ?? %query<filter2> !! %body-hash<filter2>;

            my Str @filter2-clauses;
            if $user-filter2.defined {
                my $f2 = $user-filter2 ~~ Str ?? (try { from-json($user-filter2) } // Nil) !! $user-filter2;
                unless $f2 ~~ Associative {
                    return Response.new(status => 400, content-type => 'text/plain; charset=utf-8', body => 'Bad Request', is-json => False);
                }
                for $f2.keys.sort -> $filter-key {
                    my $query-parts = $f2{$filter-key};
                    unless $query-parts ~~ Positional && $query-parts.elems == 2 {
                        return Response.new(status => 400, content-type => 'text/plain; charset=utf-8', body => 'Bad Request', is-json => False);
                    }
                    my $operator = $query-parts[0];
                    my $raw-val  = $query-parts[1];
                    unless $operator ~~ Str {
                        return Response.new(status => 400, content-type => 'text/plain; charset=utf-8', body => 'Bad Request', is-json => False);
                    }

                    my @key-parts = $filter-key.split('.');
                    my $col-ident = @key-parts.shift;
                    for @key-parts -> $part {
                        $col-ident ~= '->' ~ sql-text($part);
                    }

                    my $filter-val;
                    if $raw-val ~~ Str {
                        $filter-val = try { from-json($raw-val) } // $raw-val;
                    } elsif $raw-val ~~ Positional {
                        # Mirror JS JSON.parse(["3"]) -> 3 when 1-element array, or parse elements
                        my $joined = $raw-val.map(*.Str).join(',');
                        my $parsed = try { from-json($joined) };
                        if $parsed.defined {
                            $filter-val = $parsed;
                        } else {
                            $filter-val = $raw-val.map({ $_ ~~ Str ?? (try { from-json($_) } // $_) !! $_ }).Array;
                        }
                    } else {
                        $filter-val = $raw-val;
                    }

                    if $operator eq 'contains' {
                        my @arr = $filter-val ~~ Positional ?? @$filter-val !! ($filter-val,);
                        return Response.new(status => 200, body => []) if @arr.elems == 0;
                        @filter2-clauses.push("$col-ident \@> " ~ sql-json(@arr));
                    } elsif $operator eq 'is one of' {
                        if $filter-val ~~ Positional {
                            return Response.new(status => 200, body => []) if $filter-val.elems == 0;
                            my @in-vals = $filter-val.map({ sql-json($_) });
                            @filter2-clauses.push("$col-ident IN (" ~ @in-vals.join(',') ~ ")");
                        } else {
                            @filter2-clauses.push("$col-ident IN (" ~ sql-json($filter-val) ~ ")");
                        }
                    } else {
                        return Response.new(status => 400, content-type => 'text/plain; charset=utf-8', body => 'Bad Request', is-json => False);
                    }
                }
            }

            my $raw-filter;
            if $user-filter.defined {
                if $user-filter ~~ Str {
                    try {
                        $raw-filter = from-json($user-filter);
                        CATCH {
                            default {
                                return Response.new(
                                    status       => 400,
                                    content-type => 'text/html; charset=utf-8',
                                    body         => 'Failed to parse filter',
                                    is-json      => False,
                                );
                            }
                        }
                    }
                } else {
                    $raw-filter = $user-filter;
                }
            }

            my Str @filters;
            if $raw-filter.defined && $raw-filter ~~ Associative {
                for $raw-filter.keys.sort -> $key {
                    my @key-parts = $key.split('.');
                    my $raw-v = $raw-filter{$key};
                    my @filter-array = $raw-v ~~ Positional ?? @$raw-v !! ($raw-v,);
                    return Response.new(status => 200, body => []) if @filter-array.elems == 0;

                    my $filter-str = sql-value(@key-parts.shift);
                    for @key-parts.kv -> $idx, $part {
                        my $arrow = ($idx == @key-parts.end) ?? '->>' !! '->';
                        $filter-str ~= $arrow ~ sql-text($part);
                    }

                    my @stringified = @filter-array.map({
                        $_ ~~ Str ?? sql-text($_) !! sql-json($_)
                    });
                    @filters.push("$filter-str IN (" ~ @stringified.join(',') ~ ")");
                }
            }

            my @all-clauses = [|@filters, |@filter2-clauses];
            if @all-clauses.elems > 0 {
                $get-query ~= ' WHERE ' ~ @all-clauses.join(' AND ');
            }
            $get-query ~= ' ORDER BY id';
        } else {
            $get-query = $parent-query;
        }

        my $res = $!pg.query($get-query);
        my ($filtered-response, $) = normalize-pg-results($res);

        # Time Machine
        my $tm-query = %query<timeMachine>:exists ?? %query<timeMachine> !! %body-hash<timeMachine>;
        if $tm-query.defined {
            my $tm = $tm-query ~~ Str ?? (try { from-json($tm-query) } // $tm-query) !! $tm-query;
            if $tm ~~ Associative && $tm<key>.defined && $tm<timestamp>.defined {
                my $tm-key = $tm<key>.Str;
                my $target-dt = parse-iso-datetime($tm<timestamp>);
                if $target-dt.defined {
                    my @tm-results;
                    for @$filtered-response -> %entry {
                        my $hist-resp = self.read-history($table, %entry<id>.Str);
                        if $hist-resp.status == 200 && $hist-resp.body ~~ Positional {
                            my @versions = @($hist-resp.body);
                            my @sorted = @versions.sort({
                                my $da = parse-iso-datetime(dot-get($tm-key, $^a));
                                my $db = parse-iso-datetime(dot-get($tm-key, $^b));
                                my $ia = $da.defined ?? $da.Instant !! Instant.from-posix(0);
                                my $ib = $db.defined ?? $db.Instant !! Instant.from-posix(0);
                                $ib cmp $ia
                            });
                            my $chosen = @sorted.first({
                                my $dx = parse-iso-datetime(dot-get($tm-key, $_));
                                $dx.defined && $dx.Instant <= $target-dt.Instant
                            });
                            @tm-results.push($chosen.defined ?? $chosen !! Any);
                        }
                    }
                    $filtered-response = @tm-results;
                }
            }
        }

        # groupBy
        if %query<groupBy>:exists && %query<groupBy> ~~ Str && %query<groupBy> ne '' {
            my %grouped;
            for @$filtered-response -> $item {
                my $gkey = dot-get(%query<groupBy>, $item);
                my $k = $gkey.defined ?? $gkey.Str !! 'null';
                %grouped{$k} //= [];
                %grouped{$k}.push($item);
            }
            return Response.new(status => 200, body => %grouped);
        }

        return Response.new(status => 200, body => $filtered-response);
        CATCH {
            default {
                return Response.new(status => 200, body => []) if is-pg-missing-table($_);
                note $_;
                return Response.new(
                    status       => 500,
                    content-type => 'text/html; charset=utf-8',
                    body         => 'Failed to get record',
                    is-json      => False,
                );
            }
        }
    }
}

method read-one(Str $table, Str $id, %query, $body --> Response) {
    my %q = %query;
    my %body-hash = $body ~~ Associative ?? %($body) !! ();
    %q<filter> = to-json({ id => $id }, :!pretty);

    my $parents  = %q<parents>:exists  ?? %q<parents>  !! %body-hash<parents>;
    my $children = %q<children>:exists ?? %q<children> !! %body-hash<children>;
    my $ref-comp = %q<referenceComponent>:exists ?? %q<referenceComponent> !! %body-hash<referenceComponent>;
    my $ref-path = %q<referencePath>:exists      ?? %q<referencePath>      !! %body-hash<referencePath>;

    if $parents.defined && $parents ne '' && $children.defined && $children ne '' {
        return Response.new(
            status       => 400,
            content-type => 'text/html; charset=utf-8',
            body         => 'Cannot query for parents and children at the same time.',
            is-json      => False,
        );
    }

    if (($parents.defined && $parents ne '') || ($children.defined && $children ne ''))
        && ($ref-comp.defined && $ref-comp ne '') {
        return Response.new(
            status       => 400,
            content-type => 'text/html; charset=utf-8',
            body         => 'Cannot query for parents/children and references at the same time.',
            is-json      => False,
        );
    }

    my Str $special-query;
    if $parents.defined && $parents ne '' {
        my $p = sql-value($parents.Str);
        $special-query = qq:to/SQL/;
            WITH RECURSIVE c AS (
                SELECT *, 0 AS depth FROM $table WHERE id = $id
                UNION ALL
                SELECT $table.*, c.depth + 1
                FROM $table
                JOIN c ON $table.id = CAST(c.data ->> '$p' AS integer)
            )
            SELECT * FROM c
            ORDER BY depth
            SQL
    } elsif $children.defined && $children ne '' {
        my $ch = sql-value($children.Str);
        $special-query = qq:to/SQL/;
            WITH RECURSIVE c AS (
                SELECT *, 0 AS depth FROM $table WHERE id = $id
                UNION ALL
                SELECT $table.*, c.depth + 1
                FROM $table
                JOIN c ON CAST($table.data ->> '$ch' AS integer) = c.id
            )
            SELECT * FROM c
            ORDER BY depth
            SQL
    } elsif $ref-comp.defined && $ref-comp ne '' {
        my $plural-comp = pluralize($table);
        my $rp = sql-value(($ref-path.defined && $ref-path ne '') ?? $ref-path.Str !! $plural-comp);
        $special-query = qq:to/SQL/;
            SELECT *
            FROM $ref-comp a, jsonb_array_elements(a.data->'$rp') b
            WHERE b = '$id'::jsonb
            SQL
    }

    return self.read-all($table, %q, %body-hash, :parent-query($special-query));
}

method !get-single-with-cols(Str $table, Str $id) {
    my $res = $!pg.query("SELECT * FROM $table WHERE id = \$1 ORDER BY id", $id.Int);
    return normalize-pg-results($res);
}

method !get-single-history-raw(Str $table, Str $id) {
    try {
        my $res = $!pg.query("SELECT * FROM {$table}_history WHERE foreignKey = \$1", $id.Int);
        my ($rows, $) = normalize-pg-results($res);
        return $rows;
        CATCH {
            default {
                return Nil;
            }
        }
    }
}

method read-history(Str $table, Str $id --> Response) {
    try {
        my $raw-history-rows = self!get-single-history-raw($table, $id);
        my $raw-history = ($raw-history-rows ~~ Positional && $raw-history-rows.elems > 0) ?? $raw-history-rows[0] !! Nil;

        my ($current-rows, $cols) = self!get-single-with-cols($table, $id);
        return Response.new(status => 200, body => []) unless $current-rows.elems > 0;

        my $current-str = ordered-row-json(%($current-rows[0]), @$cols);
        my @old-versions;
        @old-versions.push(from-json($current-str));

        if $raw-history.defined && $raw-history<patches> ~~ Positional {
            my @patches = @($raw-history<patches>);
            # Ignore index 0 (initial empty-object diff), matching src/core.ts `i >= 1`
            loop (my $i = @patches.end; $i >= 1; $i--) {
                try {
                    my @parsed = patch-from-text(@patches[$i].Str);
                    my ($next-str, $) = patch-apply(@parsed, $current-str);
                    my $next-obj = from-json($next-str);
                    @old-versions.push($next-obj);
                    $current-str = $next-str;
                    CATCH {
                        default { }
                    }
                }
            }
        }

        return Response.new(status => 200, body => @old-versions);
        CATCH {
            default {
                return Response.new(status => 200, body => []) if is-pg-missing-table($_);
                note $_;
                return Response.new(
                    status       => 500,
                    content-type => 'text/html; charset=utf-8',
                    body         => 'Failed to get record',
                    is-json      => False,
                );
            }
        }
    }
}

method update-record(Str $table, Str $schema-name, Str $id, $data --> Response) {
    my ($schema, $err-resp) = self!validated-schema($schema-name, $data);
    return $err-resp if $err-resp.defined;

    my %qd = self!format-query-data($data, %($schema));
    my @col-schemas = @(%qd<sql-column-schemas>);
    my @col-names   = @(%qd<sql-column-names>);
    my @col-indexes = @(%qd<sql-column-indexes>);
    my @data-array  = @(%qd<data-array>);

    my $alter-sql = @col-schemas.elems > 0
        ?? "ALTER TABLE $table ADD COLUMN IF NOT EXISTS " ~ @col-schemas.join(', ADD COLUMN IF NOT EXISTS ')
        !! Str;
    # Postgres `SET (col) = ($1)` requires ROW(...) when only 1 column; use col = $1 form for universal compatibility
    my @set-pairs = (^@col-names.elems).map({ @col-names[$_] ~ ' = ' ~ @col-indexes[$_] });
    my $update-sql = "UPDATE $table SET " ~ @set-pairs.join(', ') ~ " WHERE id = $id RETURNING *";
    my $update-history-sql = "UPDATE {$table}_history SET patches = \$1 WHERE foreignKey = $id RETURNING *";
    my $insert-history-sql = "INSERT INTO {$table}_history(foreignKey, patches) VALUES(\$1, \$2) RETURNING *";

    try {
        my ($old-rows, $old-cols) = self!get-single-with-cols($table, $id);
        unless $old-rows.elems > 0 {
            return Response.new(status => 500, content-type => 'text/plain; charset=utf-8', body => 'Internal Server Error', is-json => False);
        }

        my $old-history = self!get-single-history-raw($table, $id);
        $!pg.execute($alter-sql) if $alter-sql.defined;
        my $res = $!pg.query($update-sql, |@data-array);
        my ($new-rows, $new-cols) = normalize-pg-results($res);

        if $new-rows.elems > 0 {
            my $new-str = ordered-row-json(%($new-rows[0]), @$new-cols);
            my $old-str = ordered-row-json(%($old-rows[0]), @$old-cols);
            my @diff = patch-make($new-str, $old-str);
            my $patch-txt = patch-to-text(@diff);

            if !$old-history.defined || $old-history !~~ Positional || $old-history.elems == 0 {
                $!pg.query($insert-history-sql, $new-rows[0]<id>, [$patch-txt]);
            } else {
                my @patches = $old-history[0]<patches> ~~ Positional ?? @($old-history[0]<patches>) !! ();
                @patches.push($patch-txt);
                $!pg.query($update-history-sql, @patches);
            }
        }

        return Response.new(status => 200, body => $new-rows);
        CATCH {
            default {
                note $_;
                return Response.new(
                    status       => 500,
                    content-type => 'text/html; charset=utf-8',
                    body         => 'Failed to update record',
                    is-json      => False,
                );
            }
        }
    }
}

method delete-record(Str $table, Str $id --> Response) {
    try {
        my $res = $!pg.query("DELETE FROM $table WHERE id = \$1", $id.Int);
        my ($rows, $) = normalize-pg-results($res);
        return Response.new(status => 200, body => $rows);
        CATCH {
            default {
                note $_;
                return Response.new(
                    status       => 500,
                    content-type => 'text/html; charset=utf-8',
                    body         => 'Failed to delete record',
                    is-json      => False,
                );
            }
        }
    }
}

method delete-all-records(Str $table --> Response) {
    try {
        my $res = $!pg.query("TRUNCATE $table RESTART IDENTITY CASCADE");
        my ($rows, $) = normalize-pg-results($res);
        return Response.new(status => 200, body => $rows);
        CATCH {
            default {
                note $_;
                return Response.new(
                    status       => 500,
                    content-type => 'text/html; charset=utf-8',
                    body         => 'Failed to delete records',
                    is-json      => False,
                );
            }
        }
    }
}

method drop-component(Str $table --> Response) {
    try {
        my $res = $!pg.query("DROP TABLE IF EXISTS $table, {$table}_history");
        my ($rows, $) = normalize-pg-results($res);
        return Response.new(status => 200, body => $rows);
        CATCH {
            default {
                note $_;
                return Response.new(
                    status       => 500,
                    content-type => 'text/html; charset=utf-8',
                    body         => 'Failed to drop table',
                    is-json      => False,
                );
            }
        }
    }
}
