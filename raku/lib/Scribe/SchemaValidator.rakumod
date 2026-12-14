unit class Scribe::SchemaValidator;

use JSON::Fast;
use Cro::HTTP::Client;

has %.schema is required;
has &.ref-loader;
has %!remote-cache;

sub is-json-bool($v --> Bool) {
    return $v ~~ Bool;
}

sub is-json-integer($v --> Bool) {
    return False if !$v.defined || is-json-bool($v);
    return True if $v ~~ Int;
    return ($v ~~ Rat || $v ~~ Num) && !$v.isNaN && $v != Inf && $v != -Inf && $v.floor == $v;
}

sub is-json-number($v --> Bool) {
    return False if !$v.defined || is-json-bool($v);
    return ($v ~~ Int || $v ~~ Rat || $v ~~ Num) && !($v ~~ Num && ($v.isNaN || $v == Inf || $v == -Inf));
}

sub matches-type($v, Str $type --> Bool) {
    given $type {
        when 'null'    { return !$v.defined }
        when 'boolean' { return is-json-bool($v) }
        when 'integer' { return is-json-integer($v) }
        when 'number'  { return is-json-number($v) }
        when 'string'  { return $v.defined && $v ~~ Str }
        when 'array'   { return $v.defined && $v ~~ Positional }
        when 'object'  { return $v.defined && $v ~~ Associative }
        default        { return True }
    }
}

sub validate-format(Str $format, Str $value --> Bool) {
    given $format {
        when 'date-time' {
            return False unless $value ~~ /^
                <[0..9]>**4 '-' <[0..9]>**2 '-' <[0..9]>**2
                <[Tt\ ]>
                <[0..9]>**2 ':' <[0..9]>**2 ':' <[0..9]>**2
                [ '.' <[0..9]>+ ]?
                [ <[Zz]> | <[+-]> <[0..9]>**2 ':'? <[0..9]>**2 ]
            $/;
            my $norm = $value;
            $norm ~~ s/ ' ' /T/;
            return so try DateTime.new($norm);
        }
        when 'date' {
            return False unless $value ~~ /^ <[0..9]>**4 '-' <[0..9]>**2 '-' <[0..9]>**2 $/;
            return so try Date.new($value);
        }
        when 'time' {
            return so ($value ~~ /^ <[0..9]>**2 ':' <[0..9]>**2 ':' <[0..9]>**2 [ '.' <[0..9]>+ ]? [ <[Zz]> | <[+-]> <[0..9]>**2 ':'? <[0..9]>**2 ]? $/);
        }
        when 'email' {
            return so ($value ~~ /^ <-[@\s]>+ '@' <-[@\s.]>+ [ '.' <-[@\s.]>+ ]+ $/);
        }
        when 'uri' | 'uri-reference' {
            return so ($value ~~ /^ <[A..Za..z]> <[A..Za..z0..9+.-]>* ':' \S+ $/);
        }
        when 'uuid' {
            return so ($value ~~ /^ <[0..9A..Fa..f]>**8 '-' <[0..9A..Fa..f]>**4 '-' <[0..9A..Fa..f]>**4 '-' <[0..9A..Fa..f]>**4 '-' <[0..9A..Fa..f]>**12 $/);
        }
        when 'ipv4' {
            return False unless $value ~~ /^ (<[0..9]>**1..3) '.' (<[0..9]>**1..3) '.' (<[0..9]>**1..3) '.' (<[0..9]>**1..3) $/;
            return ($0.Int <= 255 && $1.Int <= 255 && $2.Int <= 255 && $3.Int <= 255);
        }
        default {
            return True;
        }
    }
}

sub json-deep-equal($a, $b --> Bool) {
    return True if !$a.defined && !$b.defined;
    return False if !$a.defined || !$b.defined;
    return $a eqv $b if is-json-bool($a) || is-json-bool($b);
    return $a == $b if is-json-number($a) && is-json-number($b);
    return $a eq $b if $a ~~ Str && $b ~~ Str;
    if $a ~~ Positional && $b ~~ Positional {
        return False unless $a.elems == $b.elems;
        for ^$a.elems -> $i {
            return False unless json-deep-equal($a[$i], $b[$i]);
        }
        return True;
    }
    if $a ~~ Associative && $b ~~ Associative {
        return False unless $a.keys.elems == $b.keys.elems;
        for $a.keys -> $k {
            return False unless $b{$k}:exists;
            return False unless json-deep-equal($a{$k}, $b{$k});
        }
        return True;
    }
    return False;
}

sub resolve-pointer($doc, Str $fragment) {
    return $doc if $fragment eq '' || $fragment eq '/';
    my $path = $fragment.starts-with('/') ?? $fragment.substr(1) !! $fragment;
    my $cur = $doc;
    for $path.split('/') -> $raw-seg {
        my $seg = $raw-seg.subst('~1', '/', :g).subst('~0', '~', :g);
        if $cur ~~ Associative && ($cur{$seg}:exists) {
            $cur = $cur{$seg};
        } elsif $cur ~~ Positional && $seg ~~ /^ <[0..9]>+ $/ && $seg.Int < $cur.elems {
            $cur = $cur[$seg.Int];
        } else {
            return Nil;
        }
    }
    return $cur;
}

method !load-remote(Str $uri) {
    return %!remote-cache{$uri} if %!remote-cache{$uri}:exists;
    my $doc;
    if &!ref-loader.defined {
        $doc = &!ref-loader($uri);
    } else {
        my $resp = await Cro::HTTP::Client.get($uri);
        $doc = from-json(await $resp.body-text);
    }
    %!remote-cache{$uri} = $doc;
    return $doc;
}

method !resolve-ref(Str $ref, $root-doc) {
    if $ref.starts-with('#') {
        my $frag = $ref.substr(1);
        return (resolve-pointer($root-doc, $frag), $root-doc);
    }
    my ($base, $frag) = $ref.contains('#') ?? $ref.split('#', 2) !! ($ref, '');
    my $remote = self!load-remote($base);
    return (resolve-pointer($remote, $frag), $remote);
}

method validate($data --> Hash) {
    my @errors;
    self!validate-node($data, %!schema, %!schema, '', '#', @errors);
    return %(
        valid  => @errors.elems == 0,
        errors => @errors,
    );
}

method !push-error(@errors, Str $keyword, Str $data-path, Str $schema-path, %params, Str $message) {
    @errors.push(%(
        keyword    => $keyword,
        dataPath   => $data-path,
        schemaPath => $schema-path,
        params     => %params,
        message    => $message,
    ));
}

method !validate-node($data, $schema, $root-doc, Str $data-path, Str $schema-path, @errors) {
    if is-json-bool($schema) {
        unless $schema {
            self!push-error(@errors, 'false schema', $data-path, $schema-path, {}, 'boolean schema is false');
        }
        return;
    }
    return unless $schema ~~ Associative;

    if $schema<$ref>:exists && $schema<$ref> ~~ Str {
        my ($target, $new-root) = self!resolve-ref($schema<$ref>, $root-doc);
        if $target.defined {
            self!validate-node($data, $target, $new-root, $data-path, $schema-path ~ '/$ref', @errors);
        } else {
            self!push-error(@errors, '$ref', $data-path, $schema-path ~ '/$ref', { ref => $schema<$ref> }, "cannot resolve reference {$schema<$ref>}");
        }
        return;
    }

    if $schema<type>:exists {
        my @allowed = $schema<type> ~~ Positional ?? @($schema<type>) !! ($schema<type>,);
        my $ok = so @allowed.first({ matches-type($data, $_.Str) });
        unless $ok {
            my $expected = @allowed.join(',');
            self!push-error(@errors, 'type', $data-path, "$schema-path/type", { type => $expected }, "should be $expected");
            return;
        }
    }

    if $schema<const>:exists {
        unless json-deep-equal($data, $schema<const>) {
            self!push-error(@errors, 'const', $data-path, "$schema-path/const", { allowedValue => $schema<const> }, 'should be equal to constant');
        }
    }

    if $schema<enum>:exists && $schema<enum> ~~ Positional {
        my $matched = so @($schema<enum>).first({ json-deep-equal($data, $_) });
        unless $matched {
            self!push-error(@errors, 'enum', $data-path, "$schema-path/enum", { allowedValues => $schema<enum> }, 'should be equal to one of the allowed values');
        }
    }

    # String validations
    if $data.defined && $data ~~ Str {
        if $schema<minLength>:exists && $data.chars < $schema<minLength>.Int {
            self!push-error(@errors, 'minLength', $data-path, "$schema-path/minLength", { limit => $schema<minLength>.Int }, "should NOT be shorter than {$schema<minLength>} characters");
        }
        if $schema<maxLength>:exists && $data.chars > $schema<maxLength>.Int {
            self!push-error(@errors, 'maxLength', $data-path, "$schema-path/maxLength", { limit => $schema<maxLength>.Int }, "should NOT be longer than {$schema<maxLength>} characters");
        }
        if $schema<pattern>:exists && $schema<pattern> ~~ Str {
            my $pat = $schema<pattern>;
            my $matched = so ($data ~~ / <{ self!pcre-to-raku($pat) }> /);
            unless $matched {
                self!push-error(@errors, 'pattern', $data-path, "$schema-path/pattern", { pattern => $pat }, "should match pattern \"$pat\"");
            }
        }
        if $schema<format>:exists && $schema<format> ~~ Str {
            my $fmt = $schema<format>;
            unless validate-format($fmt, $data) {
                self!push-error(@errors, 'format', $data-path, "$schema-path/format", { format => $fmt }, "should match format \"$fmt\"");
            }
        }
    }

    # Numeric validations
    if is-json-number($data) {
        if $schema<minimum>:exists && $data < $schema<minimum> {
            self!push-error(@errors, 'minimum', $data-path, "$schema-path/minimum", { limit => $schema<minimum> }, "should be >= {$schema<minimum>}");
        }
        if $schema<maximum>:exists && $data > $schema<maximum> {
            self!push-error(@errors, 'maximum', $data-path, "$schema-path/maximum", { limit => $schema<maximum> }, "should be <= {$schema<maximum>}");
        }
        if $schema<exclusiveMinimum>:exists && is-json-number($schema<exclusiveMinimum>) && $data <= $schema<exclusiveMinimum> {
            self!push-error(@errors, 'exclusiveMinimum', $data-path, "$schema-path/exclusiveMinimum", { limit => $schema<exclusiveMinimum> }, "should be > {$schema<exclusiveMinimum>}");
        }
        if $schema<exclusiveMaximum>:exists && is-json-number($schema<exclusiveMaximum>) && $data >= $schema<exclusiveMaximum> {
            self!push-error(@errors, 'exclusiveMaximum', $data-path, "$schema-path/exclusiveMaximum", { limit => $schema<exclusiveMaximum> }, "should be < {$schema<exclusiveMaximum>}");
        }
        if $schema<multipleOf>:exists && is-json-number($schema<multipleOf>) && $schema<multipleOf> > 0 {
            my $ratio = $data / $schema<multipleOf>;
            unless ($ratio - $ratio.round).abs < 1e-9 {
                self!push-error(@errors, 'multipleOf', $data-path, "$schema-path/multipleOf", { multipleOf => $schema<multipleOf> }, "should be multiple of {$schema<multipleOf>}");
            }
        }
    }

    # Object validations
    if $data.defined && $data ~~ Associative {
        if $schema<required>:exists && $schema<required> ~~ Positional {
            for @($schema<required>) -> $req {
                unless $data{$req}:exists {
                    self!push-error(
                        @errors,
                        'required',
                        $data-path,
                        "$schema-path/required",
                        { missingProperty => $req },
                        "should have required property '$req'"
                    );
                }
            }
        }

        if $schema<minProperties>:exists && $data.keys.elems < $schema<minProperties>.Int {
            self!push-error(@errors, 'minProperties', $data-path, "$schema-path/minProperties", { limit => $schema<minProperties>.Int }, "should NOT have fewer than {$schema<minProperties>} properties");
        }
        if $schema<maxProperties>:exists && $data.keys.elems > $schema<maxProperties>.Int {
            self!push-error(@errors, 'maxProperties', $data-path, "$schema-path/maxProperties", { limit => $schema<maxProperties>.Int }, "should NOT have more than {$schema<maxProperties>} properties");
        }

        my %props = ($schema<properties>:exists && $schema<properties> ~~ Associative) ?? %($schema<properties>) !! ();
        for %props.kv -> $k, $prop-schema {
            if $data{$k}:exists {
                self!validate-node($data{$k}, $prop-schema, $root-doc, "$data-path.$k", "$schema-path/properties/$k", @errors);
            }
        }

        if $schema<additionalProperties>:exists {
            my $ap = $schema<additionalProperties>;
            for $data.keys.sort -> $k {
                next if %props{$k}:exists;
                if is-json-bool($ap) {
                    unless $ap {
                        self!push-error(
                            @errors,
                            'additionalProperties',
                            $data-path,
                            "$schema-path/additionalProperties",
                            { additionalProperty => $k },
                            "should NOT have additional properties ($k)"
                        );
                    }
                } elsif $ap ~~ Associative {
                    self!validate-node($data{$k}, $ap, $root-doc, "$data-path.$k", "$schema-path/additionalProperties", @errors);
                }
            }
        }
    }

    # Array validations
    if $data.defined && $data ~~ Positional {
        if $schema<minItems>:exists && $data.elems < $schema<minItems>.Int {
            self!push-error(@errors, 'minItems', $data-path, "$schema-path/minItems", { limit => $schema<minItems>.Int }, "should NOT have fewer than {$schema<minItems>} items");
        }
        if $schema<maxItems>:exists && $data.elems > $schema<maxItems>.Int {
            self!push-error(@errors, 'maxItems', $data-path, "$schema-path/maxItems", { limit => $schema<maxItems>.Int }, "should NOT have more than {$schema<maxItems>} items");
        }
        if $schema<uniqueItems>:exists && is-json-bool($schema<uniqueItems>) && $schema<uniqueItems> {
            UNIQUE-CHECK: for ^$data.elems -> $i {
                for ($i + 1) ..^ $data.elems -> $j {
                    if json-deep-equal($data[$i], $data[$j]) {
                        self!push-error(@errors, 'uniqueItems', $data-path, "$schema-path/uniqueItems", { i => $i, j => $j }, 'should NOT have duplicate items');
                        last UNIQUE-CHECK;
                    }
                }
            }
        }
        if $schema<items>:exists {
            my $items = $schema<items>;
            if $items ~~ Associative || is-json-bool($items) {
                for ^$data.elems -> $i {
                    self!validate-node($data[$i], $items, $root-doc, "$data-path\[$i]", "$schema-path/items", @errors);
                }
            } elsif $items ~~ Positional {
                for ^$data.elems -> $i {
                    if $i < $items.elems {
                        self!validate-node($data[$i], $items[$i], $root-doc, "$data-path\[$i]", "$schema-path/items/$i", @errors);
                    } elsif $schema<additionalItems>:exists {
                        self!validate-node($data[$i], $schema<additionalItems>, $root-doc, "$data-path\[$i]", "$schema-path/additionalItems", @errors);
                    }
                }
            }
        }
    }

    # Combinators
    if $schema<allOf>:exists && $schema<allOf> ~~ Positional {
        for @($schema<allOf>).kv -> $idx, $sub {
            self!validate-node($data, $sub, $root-doc, $data-path, "$schema-path/allOf/$idx", @errors);
        }
    }
    if $schema<anyOf>:exists && $schema<anyOf> ~~ Positional {
        my $any-ok = False;
        for @($schema<anyOf>).kv -> $idx, $sub {
            my @sub-err;
            self!validate-node($data, $sub, $root-doc, $data-path, "$schema-path/anyOf/$idx", @sub-err);
            if @sub-err.elems == 0 {
                $any-ok = True;
                last;
            }
        }
        unless $any-ok {
            self!push-error(@errors, 'anyOf', $data-path, "$schema-path/anyOf", {}, 'should match some schema in anyOf');
        }
    }
    if $schema<oneOf>:exists && $schema<oneOf> ~~ Positional {
        my $passing = 0;
        for @($schema<oneOf>).kv -> $idx, $sub {
            my @sub-err;
            self!validate-node($data, $sub, $root-doc, $data-path, "$schema-path/oneOf/$idx", @sub-err);
            $passing++ if @sub-err.elems == 0;
        }
        unless $passing == 1 {
            self!push-error(@errors, 'oneOf', $data-path, "$schema-path/oneOf", { passingSchemas => $passing }, 'should match exactly one schema in oneOf');
        }
    }
    if $schema<not>:exists {
        my @sub-err;
        self!validate-node($data, $schema<not>, $root-doc, $data-path, "$schema-path/not", @sub-err);
        if @sub-err.elems == 0 {
            self!push-error(@errors, 'not', $data-path, "$schema-path/not", {}, 'should NOT be valid');
        }
    }
}

method !pcre-to-raku(Str $pattern --> Str) {
    # Convert common JSON Schema regex syntax (ECMA-262) into Raku regex syntax
    my $out = '';
    my $i = 0;
    my $len = $pattern.chars;
    while $i < $len {
        my $ch = $pattern.substr($i, 1);
        if $ch eq '\\' && $i + 1 < $len {
            $out ~= $pattern.substr($i, 2);
            $i += 2;
        } elsif $ch eq '[' {
            # Character class [...] -> <[...]> or <-[...]>
            my $neg = ($i + 1 < $len && $pattern.substr($i + 1, 1) eq '^');
            $i++ if $neg;
            $i++;
            my $body = '';
            while $i < $len && $pattern.substr($i, 1) ne ']' {
                my $c = $pattern.substr($i, 1);
                if $c eq '\\' && $i + 1 < $len {
                    $body ~= $pattern.substr($i, 2);
                    $i += 2;
                } elsif $c eq '-' && $body.chars > 0 && $i + 1 < $len && $pattern.substr($i + 1, 1) ne ']' {
                    $body ~= '..';
                    $i++;
                } elsif $c eq '-' {
                    $body ~= '\\-';
                    $i++;
                } else {
                    $body ~= $c;
                    $i++;
                }
            }
            $i++ if $i < $len; # skip ']'
            $out ~= ($neg ?? '<-[' !! '<[') ~ $body ~ ']>';
        } elsif $ch eq '{' && $pattern.substr($i) ~~ /^ '{' (<[0..9]>+) [ ',' (<[0..9]>*) ]? '}' / {
            my $min = ~$0;
            my $match-len = $/.chars;
            if $1.defined {
                my $max = ~$1;
                $out ~= $max eq '' ?? " ** $min..* " !! " ** $min..$max ";
            } else {
                $out ~= " ** $min ";
            }
            $i += $match-len;
        } else {
            $out ~= $ch;
            $i++;
        }
    }
    return $out;
}
