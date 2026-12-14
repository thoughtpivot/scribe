unit class Scribe::RedisCache;

use Redis;

has Str $.host = '127.0.0.1';
has Int $.port = 6379;
has Int $.db = 1;
has Int $.reconnect-timeout = 5000;
has Bool $.redis-error is rw = False;

has $!client;
has Lock $!lock = Lock.new;

submethod TWEAK {
    self!connect-and-flush;
}

method !connect(--> Bool) {
    return True if $!client.defined && !$!redis-error;
    try {
        my $c = Redis.new("$!host:$!port", decode_response => True);
        $c.select($!db) if $!db != 0;
        $!client = $c;
        $!redis-error = False;
        return True;
        CATCH {
            default {
                note "Failed to connect to Redis database";
                $!client = Nil;
                $!redis-error = True;
                return False;
            }
        }
    }
}

method !connect-and-flush {
    $!lock.protect: {
        if self!connect {
            try {
                $!client.flushdb;
                CATCH {
                    default {
                        $!redis-error = True;
                        $!client = Nil;
                    }
                }
            }
        }
    }
}

method get(Str $key --> Str) {
    $!lock.protect: {
        return Str if $!redis-error;
        return Str unless self!connect;
        try {
            my $val = $!client.get($key);
            return $val.defined ?? $val.Str !! Str;
            CATCH {
                default {
                    $!redis-error = True;
                    $!client = Nil;
                    return Str;
                }
            }
        }
    }
}

method set(Str $key, Str $value --> Bool) {
    $!lock.protect: {
        return False if $!redis-error;
        return False unless self!connect;
        try {
            $!client.set($key, $value);
            return True;
            CATCH {
                default {
                    $!redis-error = True;
                    $!client = Nil;
                    return False;
                }
            }
        }
    }
}

method ping(--> Bool) {
    $!lock.protect: {
        # Always attempt reconnect on health check if previously failed
        if !$!client.defined || $!redis-error {
            $!redis-error = False;
            return False unless self!connect;
        }
        try {
            my $pong = $!client.ping;
            return so ($pong ~~ Bool ?? $pong !! $pong.Str eq 'PONG');
            CATCH {
                default {
                    $!redis-error = True;
                    $!client = Nil;
                    return False;
                }
            }
        }
    }
}

method flushdb(--> Bool) {
    $!lock.protect: {
        return False unless self!connect;
        try {
            $!client.flushdb;
            return True;
            CATCH {
                default {
                    $!redis-error = True;
                    $!client = Nil;
                    return False;
                }
            }
        }
    }
}

method close {
    $!lock.protect: {
        if $!client.defined {
            try { $!client.quit }
            $!client = Nil;
        }
    }
}
