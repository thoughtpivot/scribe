unit module Scribe::DiffMatchPatch;

constant DIFF-DELETE = -1;
constant DIFF-EQUAL  = 0;
constant DIFF-INSERT = 1;

constant PATCH-MARGIN = 4;

class Patch is export {
    has @.diffs;
    has Int $.start1 is rw = 0;
    has Int $.start2 is rw = 0;
    has Int $.length1 is rw = 0;
    has Int $.length2 is rw = 0;

    method Str(--> Str) {
        my $coords1 = $!length1 == 0 ?? "$!start1,0"
                   !! $!length1 == 1 ?? ($!start1 + 1).Str
                   !! ($!start1 + 1) ~ ',' ~ $!length1;
        my $coords2 = $!length2 == 0 ?? "$!start2,0"
                   !! $!length2 == 1 ?? ($!start2 + 1).Str
                   !! ($!start2 + 1) ~ ',' ~ $!length2;
        my @lines = "@@ -$coords1 +$coords2 @@\n";
        for @!diffs -> $d {
            my $sign = $d[0] == DIFF-INSERT ?? '+'
                    !! $d[0] == DIFF-DELETE ?? '-'
                    !! ' ';
            @lines.push($sign ~ dmp-encode-uri($d[1]) ~ "\n");
        }
        return @lines.join('');
    }
}

# Match Google diff-match-patch encodeURI(text).replace(/%20/g, ' ')
my constant %UNENCODED-BYTES = set (
    'A'..'Z', 'a'..'z', '0'..'9',
    ';', ',', '/', '?', ':', '@', '&', '=', '+', '$',
    '-', '_', '.', '!', '~', '*', "'", '(', ')', '#', ' '
).flat.map(*.ord);

sub dmp-encode-uri(Str $text --> Str) {
    my $buf = $text.encode('utf-8');
    my @out;
    for $buf.list -> $byte {
        if %UNENCODED-BYTES{$byte} {
            @out.push($byte.chr);
        } else {
            @out.push(sprintf('%%%02X', $byte));
        }
    }
    return @out.join('');
}

sub dmp-decode-uri(Str $text --> Str) {
    my $buf = Buf.new;
    my $i = 0;
    my $len = $text.chars;
    while $i < $len {
        my $ch = $text.substr($i, 1);
        if $ch eq '%' && $i + 2 < $len {
            my $hex = $text.substr($i + 1, 2);
            if $hex ~~ /^ <[0..9A..Fa..f]>**2 $/ {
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

sub common-prefix-len(Str $a, Str $b --> Int) {
    my $n = min($a.chars, $b.chars);
    my $i = 0;
    while $i < $n && $a.substr($i, 1) eq $b.substr($i, 1) {
        $i++;
    }
    return $i;
}

sub common-suffix-len(Str $a, Str $b --> Int) {
    my $la = $a.chars;
    my $lb = $b.chars;
    my $n = min($la, $lb);
    my $i = 0;
    while $i < $n && $a.substr($la - 1 - $i, 1) eq $b.substr($lb - 1 - $i, 1) {
        $i++;
    }
    return $i;
}

sub compute-diffs(Str $text1, Str $text2 --> Array) {
    my @out;
    return @out if $text1 eq '' && $text2 eq '';
    if $text1 eq $text2 { @out.push([DIFF-EQUAL, $text1]); return @out; }
    if $text1 eq ''     { @out.push([DIFF-INSERT, $text2]); return @out; }
    if $text2 eq ''     { @out.push([DIFF-DELETE, $text1]); return @out; }

    my $prefix-len = common-prefix-len($text1, $text2);
    my $prefix = $text1.substr(0, $prefix-len);
    my $t1 = $text1.substr($prefix-len);
    my $t2 = $text2.substr($prefix-len);

    my $suffix-len = common-suffix-len($t1, $t2);
    my $suffix = $suffix-len > 0 ?? $t1.substr($t1.chars - $suffix-len) !! '';
    $t1 = $t1.substr(0, $t1.chars - $suffix-len);
    $t2 = $t2.substr(0, $t2.chars - $suffix-len);

    my @diffs;
    @diffs.push([DIFF-EQUAL, $prefix]) if $prefix ne '';

    if $t1 eq '' {
        @diffs.push([DIFF-INSERT, $t2]) if $t2 ne '';
    } elsif $t2 eq '' {
        @diffs.push([DIFF-DELETE, $t1]) if $t1 ne '';
    } elsif $t1.chars * $t2.chars <= 65_536 {
        # Compute exact character-level LCS diff for compact, DMP-compatible hunks
        my @a = $t1.comb;
        my @b = $t2.comb;
        my $m = @a.elems;
        my $n = @b.elems;
        my @dp;
        for 0 .. $m -> $r {
            @dp[$r] = Array[Int].new(0 xx ($n + 1));
        }
        loop (my $i = $m - 1; $i >= 0; $i--) {
            loop (my $j = $n - 1; $j >= 0; $j--) {
                if @a[$i] eq @b[$j] {
                    @dp[$i][$j] = @dp[$i + 1][$j + 1] + 1;
                } else {
                    @dp[$i][$j] = max(@dp[$i + 1][$j], @dp[$i][$j + 1]);
                }
            }
        }
        my ($x, $y) = (0, 0);
        while $x < $m && $y < $n {
            if @a[$x] eq @b[$y] {
                push-diff(@diffs, DIFF-EQUAL, @a[$x]);
                $x++;
                $y++;
            } elsif @dp[$x + 1][$y] >= @dp[$x][$y + 1] {
                push-diff(@diffs, DIFF-DELETE, @a[$x]);
                $x++;
            } else {
                push-diff(@diffs, DIFF-INSERT, @b[$y]);
                $y++;
            }
        }
        while $x < $m {
            push-diff(@diffs, DIFF-DELETE, @a[$x]);
            $x++;
        }
        while $y < $n {
            push-diff(@diffs, DIFF-INSERT, @b[$y]);
            $y++;
        }
    } else {
        push-diff(@diffs, DIFF-DELETE, $t1);
        push-diff(@diffs, DIFF-INSERT, $t2);
    }

    push-diff(@diffs, DIFF-EQUAL, $suffix) if $suffix ne '';
    return @diffs;
}

sub push-diff(@diffs, Int $op, Str $text) {
    return if $text eq '';
    if @diffs.elems > 0 && @diffs[*-1][0] == $op {
        @diffs[*-1][1] ~= $text;
    } else {
        @diffs.push([$op, $text]);
    }
}

sub add-context(Patch $patch, Str $text) {
    return if $text eq '';
    my $pattern = $text.substr($patch.start2, $patch.length1);
    my $padding = 0;

    while $text.index($pattern).defined
        && $text.index($pattern) != $text.rindex($pattern)
        && $pattern.chars < 32 - 2 * PATCH-MARGIN {
        $padding += PATCH-MARGIN;
        my $s = max(0, $patch.start2 - $padding);
        my $e = min($text.chars, $patch.start2 + $patch.length1 + $padding);
        $pattern = $text.substr($s, $e - $s);
    }
    $padding += PATCH-MARGIN;

    my $prefix-start = max(0, $patch.start2 - $padding);
    my $prefix = $text.substr($prefix-start, $patch.start2 - $prefix-start);
    if $prefix ne '' {
        $patch.diffs.unshift([DIFF-EQUAL, $prefix]);
    }

    my $suffix-start = $patch.start2 + $patch.length1;
    my $suffix-end = min($text.chars, $suffix-start + $padding);
    my $suffix = $suffix-end > $suffix-start ?? $text.substr($suffix-start, $suffix-end - $suffix-start) !! '';
    if $suffix ne '' {
        $patch.diffs.push([DIFF-EQUAL, $suffix]);
    }

    $patch.start1 -= $prefix.chars;
    $patch.start2 -= $prefix.chars;
    $patch.length1 += $prefix.chars + $suffix.chars;
    $patch.length2 += $prefix.chars + $suffix.chars;
}

sub patch-make(Str $text1, Str $text2 --> Array) is export {
    my @diffs = compute-diffs($text1, $text2);
    my @patches;
    return @patches if @diffs.elems == 0;

    my $patch = Patch.new;
    my $char-count1 = 0;
    my $char-count2 = 0;
    my $prepatch-text = $text1;
    my $postpatch-text = $text1;

    for @diffs.kv -> $x, $d {
        my $diff-type = $d[0];
        my $diff-text = $d[1];

        if $patch.diffs.elems == 0 && $diff-type != DIFF-EQUAL {
            $patch.start1 = $char-count1;
            $patch.start2 = $char-count2;
        }

        if $diff-type == DIFF-INSERT {
            $patch.diffs.push([$diff-type, $diff-text]);
            $patch.length2 += $diff-text.chars;
            $postpatch-text = $postpatch-text.substr(0, $char-count2) ~ $diff-text ~ $postpatch-text.substr($char-count2);
        } elsif $diff-type == DIFF-DELETE {
            $patch.length1 += $diff-text.chars;
            $patch.diffs.push([$diff-type, $diff-text]);
            $postpatch-text = $postpatch-text.substr(0, $char-count2) ~ $postpatch-text.substr($char-count2 + $diff-text.chars);
        } elsif $diff-type == DIFF-EQUAL && $diff-text.chars <= 2 * PATCH-MARGIN && $patch.diffs.elems > 0 && $x != @diffs.end {
            $patch.diffs.push([$diff-type, $diff-text]);
            $patch.length1 += $diff-text.chars;
            $patch.length2 += $diff-text.chars;
        }

        if $diff-type == DIFF-EQUAL && $diff-text.chars >= 2 * PATCH-MARGIN {
            if $patch.diffs.elems > 0 {
                add-context($patch, $prepatch-text);
                @patches.push($patch);
                $patch = Patch.new;
                $prepatch-text = $postpatch-text;
                $char-count1 = $char-count2;
            }
        }

        $char-count1 += $diff-text.chars if $diff-type != DIFF-INSERT;
        $char-count2 += $diff-text.chars if $diff-type != DIFF-DELETE;
    }

    if $patch.diffs.elems > 0 {
        add-context($patch, $prepatch-text);
        @patches.push($patch);
    }

    return @patches;
}

sub patch-to-text(@patches --> Str) is export {
    return @patches.map(*.Str).join('');
}

sub patch-from-text(Str $textline --> Array) is export {
    my @patches;
    return @patches if !$textline.defined || $textline eq '';

    my @lines = $textline.split("\n");
    my $idx = 0;

    while $idx < @lines.elems {
        my $line = @lines[$idx];
        if $line eq '' {
            $idx++;
            next;
        }
        unless $line ~~ /^ '@@ -' (<[0..9]>+) [ ',' (<[0..9]>+) ]? ' +' (<[0..9]>+) [ ',' (<[0..9]>+) ]? ' @@' $/ {
            die "Invalid patch header: $line";
        }

        my $patch = Patch.new;
        my $s1 = $0.Int;
        my $l1 = $1.defined ?? $1.Int !! 1;
        my $s2 = $2.Int;
        my $l2 = $3.defined ?? $3.Int !! 1;

        $patch.start1 = $l1 == 0 ?? $s1 !! $s1 - 1;
        $patch.length1 = $l1;
        $patch.start2 = $l2 == 0 ?? $s2 !! $s2 - 1;
        $patch.length2 = $l2;

        $idx++;
        while $idx < @lines.elems {
            my $body = @lines[$idx];
            last if $body eq '' || $body.starts-with('@@ ');
            my $sign = $body.substr(0, 1);
            my $content = dmp-decode-uri($body.substr(1));
            if $sign eq '-' {
                $patch.diffs.push([DIFF-DELETE, $content]);
            } elsif $sign eq '+' {
                $patch.diffs.push([DIFF-INSERT, $content]);
            } elsif $sign eq ' ' {
                $patch.diffs.push([DIFF-EQUAL, $content]);
            } else {
                last;
            }
            $idx++;
        }
        @patches.push($patch);
    }

    return @patches;
}

sub patch-source-text(Patch $patch --> Str) {
    return $patch.diffs.grep({ $_[0] != DIFF-INSERT }).map({ $_[1] }).join('');
}

sub patch-target-text(Patch $patch --> Str) {
    return $patch.diffs.grep({ $_[0] != DIFF-DELETE }).map({ $_[1] }).join('');
}

sub find-nearest-index(Str $haystack, Str $needle, Int $expected --> Int) {
    return $expected if $needle eq '';
    my $clamped = max(0, min($expected, $haystack.chars));
    if $clamped + $needle.chars <= $haystack.chars && $haystack.substr($clamped, $needle.chars) eq $needle {
        return $clamped;
    }

    my $best = Int;
    my $best-dist = Inf;
    my $pos = 0;
    while (my $found = $haystack.index($needle, $pos)).defined {
        my $dist = ($found - $clamped).abs;
        if $dist < $best-dist {
            $best-dist = $dist;
            $best = $found;
        }
        $pos = $found + 1;
    }
    return $best;
}

sub patch-apply(@patches, Str $text --> List) is export {
    return ($text, []) if @patches.elems == 0;

    my $cur = $text;
    my @results;
    my $delta = 0;

    for @patches -> $patch {
        my $expected-loc = $patch.start2 + $delta;
        my $src = patch-source-text($patch);
        my $dst = patch-target-text($patch);

        my $loc = find-nearest-index($cur, $src, $expected-loc);
        if $loc.defined {
            $cur = $cur.substr(0, $loc) ~ $dst ~ $cur.substr($loc + $src.chars);
            $delta = $loc - $patch.start2 + ($dst.chars - $src.chars);
            @results.push(True);
        } else {
            @results.push(False);
        }
    }

    return ($cur, @results);
}
