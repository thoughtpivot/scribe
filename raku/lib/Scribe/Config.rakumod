unit class Scribe::Config;

has Str $.name = 'localhost';
has Str $.mode = 'development';
has Str $.home = $*CWD.Str;
has Str $.host = '0.0.0.0';
has Int $.port = 1337;
has Bool $.use-iam-connection = False;
has Str $.db-host = 'localhost';
has Str $.db-pass = '';
has Str $.db-user = '';
has Int $.db-port = 5432;
has Str $.db-name = 'scribe';
has Bool $.use-ssl = False;
has Bool $.require-schema = False;
has Str $.redis-host = '127.0.0.1';
has Int $.redis-port = 6379;
has Int $.redis-schema-db = 1;
has Int $.redis-reconnect-timeout = 5000;
has Str $.payload-limit = '50mb';
has Str $.schema-base-url;
has Str $.app-home = '.';
has @.exclude-paths;
has Bool $.help = False;

my constant %OPTION-ALIASES = %(
    'n'                       => 'name',
    'name'                    => 'name',
    'm'                       => 'mode',
    'mode'                    => 'mode',
    'h'                       => 'home',
    'home'                    => 'home',
    'host'                    => 'host',
    'p'                       => 'port',
    'port'                    => 'port',
    'use-iam-connection'      => 'use-iam-connection',
    'useiamconnection'        => 'use-iam-connection',
    'use_iam_connection'      => 'use-iam-connection',
    'db-host'                 => 'db-host',
    'dbhost'                  => 'db-host',
    'db_host'                 => 'db-host',
    'db-pass'                 => 'db-pass',
    'dbpass'                  => 'db-pass',
    'db_pass'                 => 'db-pass',
    'db-user'                 => 'db-user',
    'dbuser'                  => 'db-user',
    'db_user'                 => 'db-user',
    'db-port'                 => 'db-port',
    'dbport'                  => 'db-port',
    'db_port'                 => 'db-port',
    'db-name'                 => 'db-name',
    'dbname'                  => 'db-name',
    'db_name'                 => 'db-name',
    'use-ssl'                 => 'use-ssl',
    'usessl'                  => 'use-ssl',
    'use_ssl'                 => 'use-ssl',
    'require-schema'          => 'require-schema',
    'requireschema'           => 'require-schema',
    'require_schema'          => 'require-schema',
    'redis-host'              => 'redis-host',
    'redishost'               => 'redis-host',
    'redis_host'              => 'redis-host',
    'redis-port'              => 'redis-port',
    'redisport'               => 'redis-port',
    'redis_port'              => 'redis-port',
    'redis-schema-db'         => 'redis-schema-db',
    'redisschemadb'           => 'redis-schema-db',
    'redis_schema_db'         => 'redis-schema-db',
    'redis-reconnect-timeout' => 'redis-reconnect-timeout',
    'redisreconnecttimeout'   => 'redis-reconnect-timeout',
    'redis_reconnect_timeout' => 'redis-reconnect-timeout',
    'payload-limit'           => 'payload-limit',
    'payloadlimit'            => 'payload-limit',
    'payload_limit'           => 'payload-limit',
    'schema-base-url'         => 'schema-base-url',
    'schemabaseurl'           => 'schema-base-url',
    'schema_base_url'         => 'schema-base-url',
    'app-home'                => 'app-home',
    'apphome'                 => 'app-home',
    'app_home'                => 'app-home',
    'exclude-paths'           => 'exclude-paths',
    'excludepaths'            => 'exclude-paths',
    'exclude_paths'           => 'exclude-paths',
    'help'                    => 'help',
);

my constant %BOOL-OPTIONS = set <use-iam-connection use-ssl require-schema help>;
my constant %INT-OPTIONS  = set <port db-port redis-port redis-schema-db redis-reconnect-timeout>;

sub load-dotenv(IO::Path $path = '.env'.IO, :%env = %*ENV) is export {
    return unless $path.e && $path.f;
    for $path.lines -> $raw-line {
        my $line = $raw-line.trim;
        next if $line eq '' || $line.starts-with('#');
        $line ~~ s/^ 'export' \s+ //;
        next unless $line ~~ /^ (<[A..Za..z_]> <[A..Za..z0..9_]>* ) \s* '=' \s* (.*) $/;
        my $key = ~$0;
        my $val = (~$1).trim;
        if $val.starts-with('"') && $val.ends-with('"') && $val.chars >= 2 {
            $val = $val.substr(1, $val.chars - 2);
            $val ~~ s:g/ '\\n' /\n/;
            $val ~~ s:g/ '\\r' /\r/;
            $val ~~ s:g/ '\\t' /\t/;
            $val ~~ s:g/ '\\"' /"/;
            $val ~~ s:g/ '\\\\' /\\/;
        } elsif $val.starts-with("'") && $val.ends-with("'") && $val.chars >= 2 {
            $val = $val.substr(1, $val.chars - 2);
        } else {
            $val ~~ s/ \s+ '#' .* $ //;
        }
        %env{$key} = $val unless %env{$key}:exists;
    }
}

sub parse-bool($val --> Bool) is export {
    return $val if $val ~~ Bool;
    return False unless $val.defined;
    my $s = $val.Str.trim.lc;
    return False if $s eq '' || $s eq 'false' || $s eq '0' || $s eq 'no' || $s eq 'off';
    return True;
}

sub payload-limit-bytes($limit --> Int) is export {
    return $limit.Int if $limit ~~ Int;
    return $limit.Int if $limit ~~ Numeric && $limit.isNaN.not && $limit != Inf;
    my $s = ($limit // '50mb').Str.trim;
    if $s ~~ m:i/^ (<[0..9]>+ [ '.' <[0..9]>+ ]?) (b|kb|mb|gb)? $/ {
        my $amount = +$0;
        my $unit = ($1 ?? (~$1).lc !! 'b');
        my $scale = do given $unit {
            when 'gb' { 1024 * 1024 * 1024 }
            when 'mb' { 1024 * 1024 }
            when 'kb' { 1024 }
            default   { 1 }
        };
        return ($amount * $scale).floor;
    }
    return 50 * 1024 * 1024;
}

sub split-exclude-values($value --> Array[Str]) {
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

sub dedupe-list(@items --> Array[Str]) {
    my %seen;
    my Str @out;
    for @items -> $item {
        next if %seen{$item}:exists;
        %seen{$item} = True;
        @out.push($item);
    }
    return @out;
}

sub canonical-key(Str $raw --> Str) {
    my $k = $raw.lc;
    return %OPTION-ALIASES{$k} if %OPTION-ALIASES{$k}:exists;
    my $stripped = $k.subst(/<[-_]>/, '', :g);
    return %OPTION-ALIASES{$stripped} if %OPTION-ALIASES{$stripped}:exists;
    return Str;
}

method from-env-and-args(@args = @*ARGS, :%env = %*ENV, Bool :$dotenv = True --> Scribe::Config) {
    my %effective-env = %env;
    load-dotenv('.env'.IO, :env(%effective-env)) if $dotenv;

    my %values = %(
        'name'                    => %effective-env<HOSTNAME> // 'localhost',
        'mode'                    => %effective-env<NODE_ENV> // 'development',
        'home'                    => $*CWD.Str,
        'host'                    => '0.0.0.0',
        'port'                    => 1337,
        'use-iam-connection'      => False,
        'db-host'                 => 'localhost',
        'db-pass'                 => '',
        'db-user'                 => '',
        'db-port'                 => 5432,
        'db-name'                 => 'scribe',
        'use-ssl'                 => False,
        'require-schema'          => False,
        'redis-host'              => '127.0.0.1',
        'redis-port'              => 6379,
        'redis-schema-db'         => 1,
        'redis-reconnect-timeout' => 5000,
        'payload-limit'           => '50mb',
        'schema-base-url'         => Str,
        'app-home'                => '.',
        'help'                    => False,
    );

    my Str @env-app-excludes;
    for %effective-env.kv -> $k, $v {
        next unless $k.starts-with('SCRIBE_APP_');
        my $suffix = $k.substr(11);
        my $canon = canonical-key($suffix);
        next unless $canon.defined;
        if $canon eq 'exclude-paths' {
            @env-app-excludes.append(split-exclude-values($v));
        } elsif %BOOL-OPTIONS{$canon} {
            %values{$canon} = parse-bool($v);
        } elsif %INT-OPTIONS{$canon} {
            %values{$canon} = $v.trim.Int if $v.trim ne '';
        } else {
            %values{$canon} = $v.Str;
        }
    }

    my Str @cli-excludes;
    my Bool $cli-set-excludes = False;

    my $i = 0;
    while $i < @args.elems {
        my $arg = @args[$i].Str;
        $i++;
        last if $arg eq '--';

        if $arg.starts-with('--') {
            my $body = $arg.substr(2);
            my $has-eq = $body.contains('=');
            my ($name, $inline-val) = $has-eq ?? $body.split('=', 2) !! ($body, Str);

            my $negated = False;
            if !$has-eq && $name.starts-with('no-') {
                my $cand = canonical-key($name.substr(3));
                if $cand.defined && %BOOL-OPTIONS{$cand} {
                    %values{$cand} = False;
                    next;
                }
            }

            my $canon = canonical-key($name);
            next unless $canon.defined;

            if %BOOL-OPTIONS{$canon} {
                if $has-eq {
                    %values{$canon} = parse-bool($inline-val);
                } elsif $i < @args.elems && @args[$i].Str.lc eq any(<true false 1 0>) {
                    %values{$canon} = parse-bool(@args[$i]);
                    $i++;
                } else {
                    %values{$canon} = True;
                }
            } else {
                my $val;
                if $has-eq {
                    $val = $inline-val;
                } elsif $i < @args.elems {
                    $val = @args[$i].Str;
                    $i++;
                } else {
                    next;
                }

                if $canon eq 'exclude-paths' {
                    $cli-set-excludes = True;
                    @cli-excludes.append(split-exclude-values($val));
                } elsif %INT-OPTIONS{$canon} {
                    %values{$canon} = $val.trim.Int;
                } else {
                    %values{$canon} = $val.Str;
                }
            }
        } elsif $arg.starts-with('-') && $arg.chars >= 2 {
            my $short = $arg.substr(1, 1);
            my $canon = canonical-key($short);
            next unless $canon.defined;
            my $val;
            if $arg.chars > 2 {
                my $rest = $arg.substr(2);
                $val = $rest.starts-with('=') ?? $rest.substr(1) !! $rest;
            } elsif $i < @args.elems {
                $val = @args[$i].Str;
                $i++;
            } else {
                next;
            }
            if %INT-OPTIONS{$canon} {
                %values{$canon} = $val.trim.Int;
            } else {
                %values{$canon} = $val.Str;
            }
        }
    }

    my Str @primary-excludes = $cli-set-excludes ?? @cli-excludes !! @env-app-excludes;
    my Str @secondary-excludes = split-exclude-values(%effective-env<SCRIBE_EXCLUDE_PATHS>);
    my Str @merged-excludes = dedupe-list([|@primary-excludes, |@secondary-excludes]);

    return self.new(
        name                    => %values<name>,
        mode                    => %values<mode>,
        home                    => %values<home>,
        host                    => %values<host>,
        port                    => %values<port>,
        use-iam-connection      => %values<use-iam-connection>,
        db-host                 => %values<db-host>,
        db-pass                 => %values<db-pass>,
        db-user                 => %values<db-user>,
        db-port                 => %values<db-port>,
        db-name                 => %values<db-name>,
        use-ssl                 => %values<use-ssl>,
        require-schema          => %values<require-schema>,
        redis-host              => %values<redis-host>,
        redis-port              => %values<redis-port>,
        redis-schema-db         => %values<redis-schema-db>,
        redis-reconnect-timeout => %values<redis-reconnect-timeout>,
        payload-limit           => %values<payload-limit>,
        schema-base-url         => %values<schema-base-url>,
        app-home                => %values<app-home>,
        exclude-paths           => @merged-excludes,
        help                    => %values<help>,
    );
}

method usage(--> Str) {
    q:to/USAGE/;
    Usage: scribe-raku [options]

    Options (also configurable via SCRIBE_APP_* environment variables):
      -n, --name <name>                    Process name (default: HOSTNAME or localhost)
      -m, --mode <mode>                    Mode (default: NODE_ENV or development)
      -h, --home <dir>                     Home directory (default: current directory)
      -p, --port <port>                    HTTP listen port (default: 1337)
          --host <host>                    HTTP bind address (default: 0.0.0.0)
          --db-host <host>                 Postgres host (default: localhost)
          --db-port <port>                 Postgres port (default: 5432)
          --db-user <user>                 Postgres user
          --db-pass <pass>                 Postgres password
          --db-name <name>                 Postgres database name (default: scribe)
          --use-ssl                        Enable Postgres SSL
          --use-iam-connection             Use AWS RDS IAM authentication with SSL
          --redis-host <host>              Redis host (default: 127.0.0.1)
          --redis-port <port>              Redis port (default: 6379)
          --redis-schema-db <db>           Redis logical DB for schemas (default: 1)
          --redis-reconnect-timeout <ms>   Redis connect timeout in ms (default: 5000)
          --payload-limit <size>           JSON body limit (default: 50mb)
          --schema-base-url <url>          Base URL for remote schema lookup
          --require-schema                 Fail writes when schema cannot be loaded
          --app_home, --app-home <dir>     Application root scanned for **/*.schema.json
          --exclude_paths <dirs>           Directories under app_home to skip
          --help                           Show this help message
    USAGE
}
