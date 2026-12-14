unit module Scribe::SchemaDiscovery;

use JSON::Fast;

my constant $SCHEMA-SUFFIX = '.schema.json';
my constant $COMPONENTS-DIR = 'components';
my constant %BUILTIN-IGNORE-DIRS = set <node_modules .git>;

sub normalize-exclude-paths($value --> Array[Str]) is export {
    my Str @out;
    return @out unless $value.defined;
    my @parts = $value ~~ Positional ?? @$value !! ($value,);
    for @parts -> $part {
        next unless $part.defined;
        my $text = $part.Str.trim;
        next if $text eq '';
        for $text.split(',') -> $entry {
            my $trimmed = $entry.trim;
            @out.push($trimmed) if $trimmed ne '';
        }
    }
    return @out;
}

sub dedupe-strings(@items --> Array[Str]) is export {
    my %seen;
    my Str @out;
    for @items -> $item {
        my $s = $item.Str;
        next if %seen{$s}:exists;
        %seen{$s} = True;
        @out.push($s);
    }
    return @out;
}

sub merge-exclude-paths($cli-value, $env-value --> Array[Str]) is export {
    return dedupe-strings([|normalize-exclude-paths($cli-value), |normalize-exclude-paths($env-value)]);
}

sub configured-exclude-paths($cli-value, $env-value = %*ENV<SCRIBE_EXCLUDE_PATHS> --> Array[Str]) is export {
    return merge-exclude-paths($cli-value, $env-value);
}

sub resolve-abs-path(Str $p, Str $base = $*CWD.Str --> Str) {
    my $clean = $p.subst('\\', '/', :g);
    my $io = $clean.starts-with('/') ?? $clean.IO !! $base.IO.add($clean);
    return $io.cleanup.absolute;
}

sub resolve-app-home($cli-value, $env-value = %*ENV<SCRIBE_APP_APP_HOME> --> Str) is export {
    my $from-cli = ($cli-value.defined && $cli-value ~~ Str) ?? $cli-value.trim !! '';
    my $from-env = ($env-value.defined && $env-value ~~ Str) ?? $env-value.trim !! '';
    my $chosen = $from-cli || $from-env || '.';
    return resolve-abs-path($chosen);
}

sub relative-posix-path(Str $root-abs, Str $target-abs --> Str) {
    my $root = $root-abs.subst('\\', '/', :g).subst(/ '/' + $ /, '');
    my $target = $target-abs.subst('\\', '/', :g).subst(/ '/' + $ /, '');
    return '' if $root eq $target;
    my @r-parts = $root.split('/').grep(* ne '');
    my @t-parts = $target.split('/').grep(* ne '');
    my $common = 0;
    while $common < @r-parts.elems && $common < @t-parts.elems && @r-parts[$common] eq @t-parts[$common] {
        $common++;
    }
    my @ups = '..' xx (@r-parts.elems - $common);
    my @downs = @t-parts[$common .. *];
    return [|@ups, |@downs].join('/');
}

sub schema-discovery-ignore-patterns(Str $app-root-abs, @exclude-relative-dirs, :&warn-fn = -> Str $m { note $m } --> Array[Str]) is export {
    my Str @patterns;
    my $root-clean = resolve-abs-path($app-root-abs);

    for @exclude-relative-dirs -> $raw {
        next unless $raw.defined;
        my $trimmed = $raw.Str.trim;
        next if $trimmed eq '';

        my $resolved = resolve-abs-path($trimmed, $root-clean);
        my $rel = relative-posix-path($root-clean, $resolved);

        if $rel eq '' {
            warn-fn("Scribe: exclude_paths entry skipped (would ignore all of app_home): $trimmed");
            next;
        }

        if $rel eq '..' || $rel.starts-with('../') || $rel.starts-with('/') {
            warn-fn("Scribe: exclude_paths entry skipped (outside app_home): $trimmed");
            next;
        }

        @patterns.push("$rel/**");
    }

    return @patterns;
}

sub component-key-from-schema-path(Str $schema-path --> Str) is export {
    my $normalized = $schema-path.subst('\\', '/', :g).subst(/^ './' /, '');
    return '' unless $normalized.ends-with($SCHEMA-SUFFIX);

    my $without-suffix = $normalized.substr(0, $normalized.chars - $SCHEMA-SUFFIX.chars);
    my @segments = $without-suffix.split('/').grep({ $_ ne '' && $_ ne '.' });
    return '' if @segments.elems == 0;

    if @segments.elems >= 2 && @segments[*-1] eq @segments[*-2] {
        @segments.pop;
    }

    my $components-at = -1;
    for @segments.kv -> $idx, $seg {
        $components-at = $idx if $seg eq $COMPONENTS-DIR;
    }

    my @key-segments = $components-at >= 0 ?? @segments[$components-at + 1 .. *] !! @segments;
    return @key-segments.join('/');
}

sub is-excluded-rel(Str $rel-posix, @exclude-prefixes --> Bool) {
    for @exclude-prefixes -> $prefix {
        return True if $rel-posix eq $prefix || $rel-posix.starts-with("$prefix/");
    }
    return False;
}

sub walk-schema-files(IO::Path $dir, Str $rel-dir, @exclude-prefixes, @out) {
    my @entries = try { $dir.dir.sort(*.basename) } // ();
    my IO::Path @files;
    my IO::Path @subdirs;

    for @entries -> $entry {
        my $name = $entry.basename;
        # Skip dot files/directories (matches fast-glob dot: false)
        next if $name.starts-with('.');
        my $rel = $rel-dir eq '' ?? $name !! "$rel-dir/$name";

        if $entry.d {
            next if %BUILTIN-IGNORE-DIRS{$name};
            next if is-excluded-rel($rel, @exclude-prefixes);
            @subdirs.push($entry);
        } elsif $entry.f {
            next unless $name.ends-with($SCHEMA-SUFFIX);
            next if is-excluded-rel($rel, @exclude-prefixes);
            @files.push($entry);
        }
    }

    # Emit files in this directory before recursing (shallowest first, matching fast-glob)
    for @files -> $f {
        my $rel = $rel-dir eq '' ?? $f.basename !! "$rel-dir/{$f.basename}";
        @out.push($rel);
    }
    for @subdirs -> $sub {
        my $rel = $rel-dir eq '' ?? $sub.basename !! "$rel-dir/{$sub.basename}";
        walk-schema-files($sub, $rel, @exclude-prefixes, @out);
    }
}

sub discover-component-schemas(
    Str $app-home,
    @exclude-paths = (),
    :&warn-fn = -> Str $m { note $m },
    :&log-fn = -> Str $m { say $m },
    --> Hash
) is export {
    my $root = resolve-abs-path($app-home || '.');
    my %found;
    my %files-by-key;

    my $root-io = $root.IO;
    if !$root-io.e || !$root-io.d {
        warn-fn("Scribe: app_home is not a directory, skipping schema discovery: $root");
        return %found;
    }

    my @excludes = normalize-exclude-paths(@exclude-paths);
    my @user-ignores = schema-discovery-ignore-patterns($root, @excludes, :&warn-fn);

    if @user-ignores.elems > 0 {
        log-fn("Scribe: excluding **/*.schema.json discovery under: " ~ @user-ignores.map(*.subst(/ '**' $ /, '')).join(', '));
    }

    my Str @exclude-prefixes = @user-ignores.map(*.subst(/ '/**' $ /, ''));
    my Str @files;
    walk-schema-files($root-io, '', @exclude-prefixes, @files);

    for @files -> $rel {
        my $key = component-key-from-schema-path($rel);
        my $abs = resolve-abs-path($rel, $root);

        if $key eq '' {
            warn-fn("Scribe: could not derive a component key from $rel");
            next;
        }

        my $parsed;
        my Bool $read-ok = False;
        try {
            $parsed = from-json($abs.IO.slurp(:enc<utf-8>));
            $read-ok = True;
            CATCH {
                default {
                    warn-fn("Scribe: skipping unreadable schema $abs: {.message}");
                }
            }
        }
        next unless $read-ok;

        unless $parsed ~~ Hash {
            warn-fn("Scribe: skipping schema that is not a JSON object: $abs");
            next;
        }

        if %files-by-key{$key}:exists {
            warn-fn("Scribe: duplicate component schema for $key at $abs; keeping {%files-by-key{$key}}");
            next;
        }

        %files-by-key{$key} = $abs;
        %found{$key} = $parsed;
        log-fn("Scribe: found component schema $key at $abs");
    }

    if %found.elems == 0 {
        log-fn("Scribe: no component schema files under $root");
    }

    return %found;
}
