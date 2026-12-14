unit module Scribe::Pluralize;

my constant %IRREGULAR = %(
    'person'      => 'people',
    'man'         => 'men',
    'woman'       => 'women',
    'child'       => 'children',
    'tooth'       => 'teeth',
    'foot'        => 'feet',
    'mouse'       => 'mice',
    'goose'       => 'geese',
    'ox'          => 'oxen',
    'datum'       => 'data',
    'medium'      => 'media',
    'criterion'   => 'criteria',
    'phenomenon'  => 'phenomena',
    'analysis'    => 'analyses',
    'basis'       => 'bases',
    'crisis'      => 'crises',
    'diagnosis'   => 'diagnoses',
    'ellipsis'    => 'ellipses',
    'hypothesis'  => 'hypotheses',
    'oasis'       => 'oases',
    'parenthesis' => 'parentheses',
    'synopsis'    => 'synopses',
    'thesis'      => 'theses',
    'index'       => 'indices',
    'matrix'      => 'matrices',
    'vertex'      => 'vertices',
    'appendix'    => 'appendices',
    'quiz'        => 'quizzes',
    'leaf'        => 'leaves',
    'life'        => 'lives',
    'knife'       => 'knives',
    'wife'        => 'wives',
    'wolf'        => 'wolves',
    'half'        => 'halves',
    'shelf'       => 'shelves',
    'thief'       => 'thieves',
    'loaf'        => 'loaves',
    'calf'        => 'calves',
    'elf'         => 'elves',
    'self'        => 'selves',
    'potato'      => 'potatoes',
    'tomato'      => 'tomatoes',
    'hero'        => 'heroes',
    'echo'        => 'echoes',
);

my constant %UNCOUNTABLE = set <
    equipment information rice money species series fish sheep deer moose
    aircraft software hardware metadata feedback data audio news police
>;

sub restore-case(Str $original, Str $result --> Str) {
    return $result.uc if $original eq $original.uc && $original ne $original.lc;
    return $result.tc if $original.chars > 0 && $original.substr(0, 1) eq $original.substr(0, 1).uc;
    return $result;
}

sub pluralize(Str $word --> Str) is export {
    return $word if $word eq '';
    my $lower = $word.lc;

    return $word if %UNCOUNTABLE{$lower};
    return restore-case($word, %IRREGULAR{$lower}) if %IRREGULAR{$lower}:exists;

    # Handle underscore-joined subcomponent names (pluralize the last segment)
    if $word.contains('_') {
        my @parts = $word.split('_');
        @parts[*-1] = pluralize(@parts[*-1]);
        return @parts.join('_');
    }

    # Already ends in common plural forms
    return $word if $lower ~~ / [ s | x | z | ch | sh ] es $/;
    return $word if $lower ~~ / ies $/;
    return $word if $lower.ends-with('s') && !$lower.ends-with('ss') && !$lower.ends-with('us') && !$lower.ends-with('is');

    if $lower ~~ / (<-[aeiou]>) y $ / {
        return $word.substr(0, $word.chars - 1) ~ 'ies';
    }
    if $lower ~~ / [ s | x | z | ch | sh ] $ / {
        return $word ~ 'es';
    }
    if $lower.ends-with('is') && $lower.chars > 2 {
        return $word.substr(0, $word.chars - 2) ~ 'es';
    }
    return $word ~ 's';
}
