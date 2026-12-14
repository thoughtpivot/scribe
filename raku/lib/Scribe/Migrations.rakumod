unit module Scribe::Migrations;

constant MIGRATIONS-TABLE is export = 'scribe_migrations';

my constant @MIGRATION-SUFFIXES = ('.migration.raku', '.migration.rakumod', '.migration.sql');
my constant %BUILTIN-IGNORE-DIRS = set <node_modules .git>;

sub ensure-migrations-table($pg) is export {
    $pg.execute(qq:to/SQL/);
        CREATE TABLE IF NOT EXISTS {MIGRATIONS-TABLE} (
            filename text PRIMARY KEY,
            applied_at timestamptz NOT NULL DEFAULT now()
        )
        SQL
}

sub applied-migration-filenames($pg --> Array[Str]) is export {
    ensure-migrations-table($pg);
    my $res = $pg.query("SELECT filename FROM {MIGRATIONS-TABLE} ORDER BY filename");
    my Str @names;
    for $res.hashes -> %row {
        @names.push(%row<filename>.Str);
    }
    return @names;
}

sub walk-migration-files(IO::Path $dir, @out) {
    my @entries = try { $dir.dir.sort(*.basename) } // ();
    for @entries -> $entry {
        my $name = $entry.basename;
        next if $name.starts-with('.');
        if $entry.d {
            next if %BUILTIN-IGNORE-DIRS{$name};
            walk-migration-files($entry, @out);
        } elsif $entry.f {
            if @MIGRATION-SUFFIXES.first({ $name.ends-with($_) }).defined {
                @out.push($entry.absolute);
            }
        }
    }
}

sub discover-migration-files(Str $directory --> Array[Str]) is export {
    my $root = $directory.IO.cleanup.absolute.IO;
    my Str @empty;
    return @empty unless $root.e && $root.d;

    my Str @files;
    walk-migration-files($root, @files);

    @files = @files.sort({ $^a.IO.basename cmp $^b.IO.basename || $^a cmp $^b });

    my %seen;
    for @files -> $file {
        my $filename = $file.IO.basename;
        if %seen{$filename}:exists {
            die "Duplicate migration filename $filename";
        }
        %seen{$filename} = True;
    }

    return @files;
}

sub load-migration-up(Str $file-path --> Callable) is export {
    my $filename = $file-path.IO.basename;
    if $file-path.ends-with('.migration.sql') {
        my $sql = $file-path.IO.slurp(:enc<utf-8>);
        return sub ($db) {
            $db.execute($sql);
        };
    }

    # Evaluate Raku migration file in an isolated lexical scope expecting `sub up($db)`
    my $source = $file-path.IO.slurp(:enc<utf-8>);
    use MONKEY-SEE-NO-EVAL;
    my $up = EVAL("do \{\n$source\n;&up\n\}");
    unless $up ~~ Callable {
        die "Migration $filename does not export up";
    }
    return $up;
}

sub apply-migrations($pg, @migrations --> Array[Str]) is export {
    ensure-migrations-table($pg);
    my %done = applied-migration-filenames($pg).map({ $_ => True });
    my Str @applied;

    for @migrations -> %step {
        my Str $filename = %step<filename>.Str;
        my &up = %step<up>;
        next if %done{$filename}:exists;

        my $db = $pg.db;
        LEAVE { try { $db.finish } }
        $db.begin;
        try {
            &up($db);
            $db.query("INSERT INTO {MIGRATIONS-TABLE} (filename) VALUES (\$1)", $filename);
            $db.commit;
            CATCH {
                default {
                    try { $db.rollback }
                    .rethrow;
                }
            }
        }

        @applied.push($filename);
        %done{$filename} = True;
    }

    return @applied;
}

sub run-migrations($pg, Str $directory --> Hash) is export {
    ensure-migrations-table($pg);
    my %done = applied-migration-filenames($pg).map({ $_ => True });
    my @pending;

    for discover-migration-files($directory) -> $file {
        my $filename = $file.IO.basename;
        next if %done{$filename}:exists;
        @pending.push(%(
            filename => $filename,
            up       => load-migration-up($file),
        ));
    }

    return %(
        applied => apply-migrations($pg, @pending),
    );
}
