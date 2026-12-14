unit class Scribe::Server;

use Cro::HTTP::Server;
use Cro::HTTP::Router;
use JSON::Fast;

use Scribe::Config;
use Scribe::Core;
use Scribe::QueryString;

has Scribe::Config $.config is required;
has Scribe::Core $.core is required;
has Int $.port is rw;
has Str $.host is rw;
has Cro::Service $!http-service;

sub is-record-id(Str $id --> Bool) is export {
    # Matches JS !Number.isNaN(Number.parseInt(id))
    return so ($id ~~ /^ \s* <[+-]>? <[0..9]>+ /);
}

sub pick-free-port(Str $host --> Int) {
    my $bind-host = $host eq '0.0.0.0' ?? '127.0.0.1' !! $host;
    my $sock = IO::Socket::INET.new(:listen, :localhost($bind-host), :localport(0));
    my $p = $sock.localport;
    $sock.close;
    return $p;
}

sub read-request-body($req, Int $limit-bytes --> Hash) {
    my $ct = $req.header('content-type') // '';
    unless $ct ~~ /^:i 'application/' [ 'json' | <-[;\s]>+ '+json' ] [ \s* ';' | $ ]/ {
        return %( ok => True, body => {} );
    }

    my $cl = $req.header('content-length');
    if $cl.defined && $cl.trim ~~ /^ <[0..9]>+ $/ && $cl.trim.Int > $limit-bytes {
        return %(
            ok     => False,
            status => 413,
            type   => 'text/html; charset=utf-8',
            body   => 'Payload Too Large',
        );
    }

    my $blob = await $req.body-blob;
    if $blob.bytes > $limit-bytes {
        return %(
            ok     => False,
            status => 413,
            type   => 'text/html; charset=utf-8',
            body   => 'Payload Too Large',
        );
    }

    return %( ok => True, body => {} ) if $blob.bytes == 0;

    try {
        my $decoded = $blob.decode('utf-8');
        my $parsed = from-json($decoded);
        return %( ok => True, body => $parsed );
        CATCH {
            default {
                note $_;
                return %(
                    ok     => False,
                    status => 400,
                    type   => 'text/html; charset=utf-8',
                    body   => 'Bad Request',
                );
            }
        }
    }
}

sub send-core-response(Scribe::Core::Response $r) {
    response.status = $r.status;
    if $r.empty {
        content 'text/plain; charset=utf-8', '';
        return;
    }
    if $r.is-json {
        content $r.content-type, to-json($r.body, :!pretty);
    } else {
        content $r.content-type, ($r.body // '').Str;
    }
}

sub create-routes(Scribe::Core $core, Int $limit-bytes) is export {
    sub dispatch(&handler) {
        try {
            my %loaded = read-request-body(request, $limit-bytes);
            unless %loaded<ok> {
                response.status = %loaded<status>;
                content %loaded<type>, %loaded<body>;
                return;
            }
            my %query = parse-query-string(request.query // '');
            my $res = &handler(%loaded<body>, %query);
            send-core-response($res);
            CATCH {
                default {
                    note $_;
                    response.status = 500;
                    content 'text/html; charset=utf-8', 'Internal Server Error';
                }
            }
        }
    }

    return route {
        get -> {
            response.status = 200;
            content 'text/plain; charset=utf-8', '';
        }

        get -> 'healthz' {
            my %h = $core.health;
            my Bool $healthy = %h<db> && %h<redis>;
            response.status = $healthy ?? 200 !! 503;
            content 'application/json; charset=utf-8', to-json(%(
                status => $healthy ?? 'healthy' !! 'unhealthy',
                db     => %h<db>    ?? 'up' !! 'down',
                redis  => %h<redis> ?? 'up' !! 'down',
            ), :!pretty);
        }

        post -> 'sql' {
            dispatch -> $body, %query {
                my $rejected = $core.reject-sql-body($body);
                $rejected.defined ?? $rejected !! $core.run-sql($body<query>);
            }
        }

        # --- Collection / all routes (before :$id / :$subcomponent) ---
        post -> Str $component, 'all' {
            dispatch -> $body, %query {
                $core.read-all($component, %query, $body);
            }
        }

        post -> Str $component, Str $subcomponent, 'all' {
            dispatch -> $body, %query {
                $core.read-all("{$component}_{$subcomponent}", %query, $body);
            }
        }

        get -> Str $component, Str $subcomponent, 'all' {
            dispatch -> $body, %query {
                $core.read-all("{$component}_{$subcomponent}", %query, $body);
            }
        }

        get -> Str $component, 'all' {
            dispatch -> $body, %query {
                $core.read-all($component, %query, $body);
            }
        }

        # --- History routes ---
        get -> Str $component, Str $subcomponent, Str $id, 'history' {
            dispatch -> $body, %query {
                $core.read-history("{$component}_{$subcomponent}", $id);
            }
        }

        get -> Str $component, Str $id, 'history' {
            dispatch -> $body, %query {
                $core.read-history($component, $id);
            }
        }

        # --- Create routes ---
        post -> Str $component, Str $subcomponent {
            dispatch -> $body, %query {
                $core.create-record("{$component}_{$subcomponent}", "$component/$subcomponent", $body);
            }
        }

        post -> Str $component {
            dispatch -> $body, %query {
                $core.create-record($component, $component, $body);
            }
        }

        # --- Single-record GET / PUT ---
        get -> Str $component, Str $subcomponent, Str $id {
            dispatch -> $body, %query {
                $core.read-one("{$component}_{$subcomponent}", $id, %query, $body);
            }
        }

        get -> Str $component, Str $id {
            dispatch -> $body, %query {
                $core.read-one($component, $id, %query, $body);
            }
        }

        put -> Str $component, Str $subcomponent, Str $id {
            dispatch -> $body, %query {
                $core.update-record("{$component}_{$subcomponent}", "$component/$subcomponent", $id, $body);
            }
        }

        put -> Str $component, Str $id {
            dispatch -> $body, %query {
                $core.update-record($component, $component, $id, $body);
            }
        }

        # --- DELETE routes ---
        delete -> Str $component, Str $subcomponent, 'all' {
            dispatch -> $body, %query {
                $core.delete-all-records("{$component}_{$subcomponent}");
            }
        }

        delete -> Str $component, 'all' {
            dispatch -> $body, %query {
                $core.delete-all-records($component);
            }
        }

        delete -> Str $component, Str $subcomponent, Str $id {
            dispatch -> $body, %query {
                $core.delete-record("{$component}_{$subcomponent}", $id);
            }
        }

        delete -> Str $component, Str $id {
            dispatch -> $body, %query {
                if !is-record-id($id) {
                    $core.drop-component("{$component}_{$id}");
                } else {
                    $core.delete-record($component, $id);
                }
            }
        }

        delete -> Str $component {
            dispatch -> $body, %query {
                $core.drop-component($component);
            }
        }

        after {
            when Cro::HTTP::Response {
                if .status == 404 || .status == 405 {
                    .status = 400;
                    .remove-header('Content-type');
                    .append-header('Content-type', 'text/html; charset=utf-8');
                    .set-body('Unhandled Route');
                }
            }
        }
    };
}

method start(--> Scribe::Server) {
    $!host //= $!config.host;
    $!port = ($!port.defined && $!port > 0) ?? $!port
          !! ($!config.port > 0 ?? $!config.port !! pick-free-port($!host));

    my $limit = payload-limit-bytes($!config.payload-limit);
    my $application = create-routes($!core, $limit);
    $!http-service = Cro::HTTP::Server.new(
        host        => $!host,
        port        => $!port,
        application => $application,
    );
    $!http-service.start;

    say "scribe-raku - Process: {$*PID}, Name: {$!config.name}, Home: {$!config.home}, Port: {$!port}, Mode: {$!config.mode}, DB Name: {$!config.db-name}";
    return self;
}

method stop {
    try { $!http-service.stop } if $!http-service.defined;
    $!core.close if $!core.defined;
}
