unit module Scribe::QueryString;

sub url-decode(Str $raw --> Str) is export {
    my $s = $raw.subst('+', ' ', :g);
    my $buf = Buf.new;
    my $i = 0;
    my $len = $s.chars;
    while $i < $len {
        my $ch = $s.substr($i, 1);
        if $ch eq '%' && $i + 2 < $len {
            my $hex = $s.substr($i + 1, 2);
            if $hex ~~ /^ <[0..9A..Fa..f]> ** 2 $/ {
                $buf.push(:16($hex));
                $i += 3;
                next;
            }
        }
        $buf.append($ch.encode('utf-8'));
        $i++;
    }
    return $buf.decode('utf-8');
}

sub split-key-segments(Str $key --> List) {
    my @segments;
    if $key ~~ /^ (<-[\[]>*) (.*) $/ {
        my $head = ~$0;
        my $rest = ~$1;
        @segments.push($head) if $head ne '' || $rest eq '';
        for $rest.comb(/ '[' (<-[\]]>* ) ']' /, :match) -> $m {
            @segments.push(~$m[0]);
        }
    } else {
        @segments.push($key);
    }
    return @segments.List;
}

sub set-nested(%target, @segments, $val) {
    return unless @segments.elems > 0;
    my $cur := %target;
    my $last = @segments.end;

    for 0 ..^ $last -> $idx {
        my $seg = @segments[$idx];
        my $next-seg = @segments[$idx + 1];
        my $next-is-array = $next-seg eq '' || ($next-seg ~~ /^ <[0..9]>+ $/);

        if $cur ~~ Hash {
            if !($cur{$seg}:exists) {
                $cur{$seg} = $next-is-array ?? [] !! {};
            } elsif $next-is-array && $cur{$seg} !~~ Array {
                $cur{$seg} = $cur{$seg} ~~ Hash ?? $cur{$seg} !! [$cur{$seg}];
            } elsif !$next-is-array && $cur{$seg} ~~ Array {
                my %converted;
                for $cur{$seg}.kv -> $k, $v {
                    %converted{$k.Str} = $v if $v.defined;
                }
                $cur{$seg} = %converted;
            }
            $cur := $cur{$seg};
        } elsif $cur ~~ Array {
            if $seg eq '' {
                my $new-container = $next-is-array ?? [] !! {};
                $cur.push($new-container);
                $cur := $cur[*-1];
            } elsif $seg ~~ /^ <[0..9]>+ $/ {
                my $n = $seg.Int;
                if !$cur[$n].defined {
                    $cur[$n] = $next-is-array ?? [] !! {};
                }
                $cur := $cur[$n];
            }
        }
    }

    my $leaf = @segments[$last];
    if $cur ~~ Hash {
        if $cur{$leaf}:exists {
            if $cur{$leaf} ~~ Array {
                $cur{$leaf}.push($val);
            } else {
                $cur{$leaf} = [$cur{$leaf}, $val];
            }
        } else {
            $cur{$leaf} = $val;
        }
    } elsif $cur ~~ Array {
        if $leaf eq '' {
            $cur.push($val);
        } elsif $leaf ~~ /^ <[0..9]>+ $/ {
            $cur[$leaf.Int] = $val;
        }
    }
}

sub compact-arrays($node) {
    if $node ~~ Hash {
        for $node.keys -> $k {
            $node{$k} = compact-arrays($node{$k});
        }
        return $node;
    } elsif $node ~~ Array {
        my @compacted;
        for @$node -> $item {
            @compacted.push(compact-arrays($item)) if $item.defined;
        }
        return @compacted;
    }
    return $node;
}

sub parse-query-string(Str $raw-query --> Hash) is export {
    my %result;
    return %result unless $raw-query.defined && $raw-query ne '';
    my $q = $raw-query.starts-with('?') ?? $raw-query.substr(1) !! $raw-query;
    return %result if $q eq '';

    for $q.split('&') -> $pair {
        next if $pair eq '';
        my ($raw-k, $raw-v) = $pair.contains('=') ?? $pair.split('=', 2) !! ($pair, '');
        my $k = url-decode($raw-k);
        my $v = url-decode($raw-v);
        my @segments = split-key-segments($k);
        set-nested(%result, @segments, $v);
    }

    return compact-arrays(%result);
}
