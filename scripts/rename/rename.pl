#!/usr/bin/env perl
# The engine behind scripts/rename/rehearse.sh: applies scripts/rename/rules.tsv
# to every tracked (and untracked, not ignored) file of a git checkout.
#
#   rename.pl [--from Wardmast] [--to Archeto] [--root DIR] [--rules FILE]
#             [--check] [--report FILE] [--remaining] [--limit N]
#
# Apply mode (the default) moves paths and rewrites lines in place; it never
# touches the git index. --check changes nothing, prints what it would change
# and exits 1 when that is anything at all, 0 when the tree is already renamed
# (the guard test runs this). Both print the fallout report: what moved,
# what each rule rewrote, the a/an fixes, and every old-name occurrence left, by
# shape, so a reviewer sees the legacy surface that stays on purpose.
#
# It runs on a bare perl: it loads strict and warnings and no other module.
# Fedora's perl-interpreter brings those two (from perl-libs) but not FindBin,
# Getopt::Long, File::Path or File::Basename, which are packages of their own
# there (perl-FindBin, perl-Getopt-Long, ...) that a host may not have. So the
# options, dirname and mkdir -p are done by hand below, and the guard test runs
# this script with every other module refused.
use strict;
use warnings;

# The directory part of a path, as File::Basename's dirname: "a/b/c" -> "a/b",
# "c" -> ".", "/c" -> "/".
sub dirname {
  my ($path) = @_;
  return '/' if $path =~ m{\A/+\z};
  $path =~ s{/+\z}{};
  return '.' unless $path =~ m{/};
  $path =~ s{/+[^/]*\z}{};
  return length($path) ? $path : '/';
}

# mkdir -p, as File::Path's make_path.
sub mkdir_p {
  my ($dir) = @_;
  return if $dir eq '.' || $dir eq '/' || -d $dir;
  mkdir_p(dirname($dir));
  mkdir($dir) or -d $dir or die "rename.pl: mkdir $dir: $!\n";
}

my $usage = "usage: rename.pl [--from NAME] [--to NAME] [--root DIR] [--rules FILE] [--check] [--report FILE] [--remaining] [--limit N]\n";
my %opt = (
  from  => 'Wardmast',
  to    => 'Archeto',
  root  => '.',
  rules => dirname($0) . '/rules.tsv',    # read before the chdir to --root
  mode  => 'apply',
  limit => 60,
);
my %takes_value = map { $_ => 1 } qw(from to root rules report limit);
while (@ARGV) {
  my $arg = shift @ARGV;
  my ($name, $value) = $arg =~ /\A--([a-z]+)(?:=(.*))?\z/s or die "rename.pl: unexpected argument '$arg'\n$usage";
  if ($takes_value{$name}) {
    $value = shift @ARGV unless defined $value;
    defined $value or die "rename.pl: --$name needs a value\n$usage";
    $opt{$name} = $value;
  } elsif ($name eq 'check' || $name eq 'remaining') {
    defined $value and die "rename.pl: --$name takes no value\n$usage";
    if ($name eq 'check') { $opt{mode} = 'check' } else { $opt{remaining} = 1 }
  } else {
    die "rename.pl: unknown option --$name\n$usage";
  }
}
$opt{limit} =~ /\A\d+\z/ or die "rename.pl: --limit takes a number, got '$opt{limit}'\n$usage";

for my $name (@opt{qw(from to)}) {
  $name =~ /\A[A-Z][a-z]+\z/ or die "rename.pl: a name must be one capitalised word (Wardmast, Archeto), got '$name'\n";
}

my %ph = (
  From => $opt{from}, from => lc $opt{from}, FROM => uc $opt{from},
  To   => $opt{to},   to   => lc $opt{to},   TO   => uc $opt{to},
);
sub expand { my ($s) = @_; $s =~ s/\{(From|from|FROM|To|to|TO)\}/$ph{$1}/g; return $s }

# ---- the rule table --------------------------------------------------------------

my (@excludes, @opaques, @keeplines, @path_rules, @content_rules, @triggers);
open my $rfh, '<', $opt{rules} or die "rename.pl: cannot read $opt{rules}: $!\n";
while (my $line = <$rfh>) {
  chomp $line;
  next if $line =~ /^\s*(?:#|$)/;
  my @f = split /\t+/, $line;
  my $kind = shift @f;
  my $where = "$opt{rules}:$.";
  if ($kind eq 'exclude') {
    @f == 2 or die "rename.pl: $where: exclude takes ID PATH-RE\n";
    push @excludes, { id => $f[0], path => qr/${\ expand($f[1])}/ };
  } elsif ($kind eq 'opaque') {
    @f == 2 or die "rename.pl: $where: opaque takes ID PATH-RE\n";
    push @opaques, { id => $f[0], path => qr/${\ expand($f[1])}/ };
  } elsif ($kind eq 'trigger') {
    @f == 2 or die "rename.pl: $where: trigger takes ID LINE-RE\n";
    push @triggers, expand($f[1]);
  } elsif ($kind eq 'keepline') {
    @f == 3 or die "rename.pl: $where: keepline takes ID PATH-RE LINE-RE\n";
    push @keeplines, { id => $f[0], path => qr/${\ expand($f[1])}/, line => qr/${\ expand($f[2])}/ };
  } elsif ($kind eq 'path' || $kind eq 'content') {
    @f == 5 or die "rename.pl: $where: $kind takes ID ONLY SKIP PATTERN REPLACEMENT\n";
    my ($id, $only, $skip, $pattern, $repl) = @f;
    my $rule = {
      id   => $id,
      only => $only eq '-' ? undef : qr/${\ expand($only)}/,
      skip => $skip eq '-' ? undef : qr/${\ expand($skip)}/,
      re   => qr/${\ expand($pattern)}/,
      repl => expand($repl),
    };
    push @{ $kind eq 'path' ? \@path_rules : \@content_rules }, $rule;
  } else {
    die "rename.pl: $where: unknown rule kind '$kind'\n";
  }
}
close $rfh;

my (%rule_count, %rule_example);

sub in_scope {
  my ($rule, $path) = @_;
  return 0 if defined $rule->{only} && $path !~ $rule->{only};
  return 0 if defined $rule->{skip} && $path =~ $rule->{skip};
  return 1;
}

sub excluded {
  my ($path) = @_;
  for my $x (@excludes) { return $x->{id} if $path =~ $x->{path} }
  return undef;
}

# Moved with its directory, never rewritten.
sub opaque {
  my ($path) = @_;
  for my $x (@opaques) { return $x->{id} if $path =~ $x->{path} }
  return undef;
}

# Apply one rule to a string; returns how many times it matched.
sub apply_rule {
  my ($rule, $ref) = @_;
  my $n = 0;
  my $repl = $rule->{repl};
  $$ref =~ s{$rule->{re}}{
    $n++;
    my @g = ($1, $2, $3, $4, $5, $6, $7, $8, $9);
    (my $r = $repl) =~ s/\$(\d)/defined $g[$1 - 1] ? $g[$1 - 1] : ''/ge;
    $r;
  }ge;
  return $n;
}

# ---- the files -------------------------------------------------------------------

chdir $opt{root} or die "rename.pl: cannot cd to $opt{root}: $!\n";
my $listing = `git ls-files -z --cached --others --exclude-standard`;
$? == 0 or die "rename.pl: $opt{root} is not a git checkout\n";
my %uniq;
my @files = grep { !$uniq{$_}++ && (-e $_ || -l $_) } split /\0/, $listing;
@files = sort @files;

my $From = $ph{From};
my $from = $ph{from};
my $FROM = $ph{FROM};
my $name_re = qr/$From|$from|$FROM/;
# A line is worth a look when it names the old name or matches a `trigger` row (a
# table that renames something other than the name, like surface.tsv's `ward`).
my $line_re = @triggers ? qr/$From|$from|$FROM|(?:@{[ join '|', @triggers ]})/ : $name_re;

# ---- 1. paths --------------------------------------------------------------------

my (@moves, %new_path, %taken);
for my $file (@files) {
  my $new = $file;
  unless (excluded($file)) {
    for my $rule (@path_rules) {
      next unless in_scope($rule, $new);
      my $before = $new;
      if (my $n = apply_rule($rule, \$new)) {
        $rule_count{$rule->{id}} += $n;
        $rule_example{$rule->{id}} //= "$before -> $new";
      }
    }
  }
  $new_path{$file} = $new;
  push @moves, [$file, $new] if $new ne $file;
}
my %moving = map { $_->[0] => 1 } @moves;
for my $m (@moves) {
  my ($old, $new) = @$m;
  die "rename.pl: two paths would both become $new\n" if $taken{$new}++;
  die "rename.pl: $old would move onto $new, which already exists\n"
    if (-e $new || -l $new) && !$moving{$new};
}

if ($opt{mode} eq 'apply') {
  my %dirs;
  for my $m (@moves) {
    my ($old, $new) = @$m;
    mkdir_p(dirname($new));
    rename($old, $new) or die "rename.pl: mv $old $new: $!\n";
    $dirs{dirname($old)} = 1;
  }
  # Drop the directories the moves emptied (deepest first).
  for my $dir (sort { length($b) <=> length($a) } keys %dirs) {
    my $d = $dir;
    while ($d ne '.' && $d ne '' && -d $d && rmdir($d)) { $d = dirname($d) }
  }
}

# ---- 2. lines --------------------------------------------------------------------

my $To = $ph{To};
my $to = $ph{to};
# "a Wardmast.Foo" reads fine; "a Archeto.Foo" does not.
my $an_re = qr/(?<![\w'])([Aa])([ \t]+)(?=[`'"*_(\[]*(?:\Q$To\E|:\Q$to\E|\Q$to\E)(?![a-z]))/;

my (@changes, @an_fixes, %remaining, @remaining_all);
my ($files_changed, $lines_changed, $scanned) = (0, 0, 0);

for my $file (@files) {
  my $path = $new_path{$file};
  my $disk = $opt{mode} eq 'apply' ? $path : $file;
  next if excluded($file) || excluded($path) || opaque($path);
  next if -l $disk || !-f $disk;
  open my $fh, '<:raw', $disk or die "rename.pl: cannot read $disk: $!\n";
  my $content = do { local $/; <$fh> };
  close $fh;
  next if index(substr($content, 0, 8000), "\0") >= 0;    # binary
  $scanned++;
  next unless $content =~ $line_re;

  my @keep = grep { $path =~ $_->{path} } @keeplines;
  my @rules = grep { in_scope($_, $path) } @content_rules;
  my @lines = split /(?<=\n)/, $content;
  my $changed = 0;

  my $marked = 0;    # the previous line carries `rename:keep`
  for my $i (0 .. $#lines) {
    my $line = $lines[$i];
    my $after_marker = $marked;
    $marked = $line =~ /rename:keep/ ? 1 : 0;
    next unless $line =~ $line_re;
    my ($body, $eol) = $line =~ /\A(.*?)(\r?\n?)\z/s;
    my $protected = $after_marker || $marked || grep { $body =~ $_->{line} } @keep;

    unless ($protected) {
      my $orig = $body;
      for my $rule (@rules) {
        if (my $n = apply_rule($rule, \$body)) {
          $rule_count{$rule->{id}} += $n;
          $rule_example{$rule->{id}} //= "$path:" . ($i + 1);
        }
      }
      if ($body ne $orig) {
        my $fixed = $body;
        if ($fixed =~ s/$an_re/$1n$2/g) {
          push @an_fixes, sprintf('%s:%d: %s', $path, $i + 1, trim($fixed));
          $body = $fixed;
        }
        push @changes, [$path, $i + 1, $orig, $body];
        $lines[$i] = $body . $eol;
        $changed = 1;
        $lines_changed++;
      }
    }

    # What is left of the old name on this line, after the rules.
    while ($body =~ /([^\s"'`(\[{]{0,24}?)($From|$from|$FROM)([A-Za-z0-9_]*)([^\s"'`)\]},;]{0,1})/g) {
      my $shape = shape($1, $2, $3, $4);
      $remaining{$shape}{count}++;
      $remaining{$shape}{at} //= "$path:" . ($i + 1);
      push @remaining_all, sprintf('%s:%d: %s', $path, $i + 1, trim($body)) if $opt{remaining};
    }
  }

  if ($changed) {
    $files_changed++;
    if ($opt{mode} eq 'apply') {
      open my $out, '>:raw', $disk or die "rename.pl: cannot write $disk: $!\n";
      print $out join('', @lines);
      close $out;
    }
  }
}

sub trim { my ($s) = @_; $s =~ s/^\s+|\s+$//g; return length($s) > 160 ? substr($s, 0, 157) . '...' : $s }

# A remaining occurrence, reduced to what kind of name it is: the old name with
# the identifier characters around it, the path or sigil just before it.
sub shape {
  my ($pre, $name, $tail, $post) = @_;
  $pre =~ s/.*(?=[\/.~:@=#\$-][^\/.~:@=#\$-]*\z)//s;    # keep the last separator and what follows it
  $pre = '' if length($pre) > 12;
  $tail = substr($tail, 0, 24);
  return "$pre$name$tail$post";
}

# ---- 3. the report ---------------------------------------------------------------

my @out;
push @out, sprintf('rename %s -> %s (%s mode) in %s', $From, $To, $opt{mode}, $opt{root});
push @out, sprintf('  %d text files scanned, %d paths %s, %d files / %d lines %s, %d a/an fixes',
  $scanned, scalar(@moves), $opt{mode} eq 'apply' ? 'moved' : 'to move',
  $files_changed, $lines_changed, $opt{mode} eq 'apply' ? 'rewritten' : 'to rewrite', scalar(@an_fixes));

push @out, '', 'Rules (matches, first hit):';
for my $rule (@path_rules, @content_rules) {
  push @out, sprintf('  %-20s %6d  %s', $rule->{id}, $rule_count{$rule->{id}} // 0, $rule_example{$rule->{id}} // '-');
}

if (@moves) {
  my %by_root;
  for my $m (@moves) {
    my ($old, $new) = @$m;
    my @o = split m{/}, $old;
    my @n = split m{/}, $new;
    my $k = 0;
    $k++ while $k < $#o && $k < $#n && $o[$k] eq $n[$k];
    my $key = join('/', @o[0 .. $k]) . ' -> ' . join('/', @n[0 .. $k]);
    $by_root{$key}++;
  }
  push @out, '', 'Moves (by first differing directory):';
  push @out, sprintf('  %5d  %s', $by_root{$_}, $_) for sort { $by_root{$b} <=> $by_root{$a} || $a cmp $b } keys %by_root;
}

if (@an_fixes) {
  push @out, '', 'a/an fixes:';
  push @out, "  $_" for @an_fixes;
}

push @out, '', "Left on purpose (old-name occurrences after the rules, by shape; the exclusions,",
  "operator-visible names, prose and UI copy; review anything that looks like an identifier):";
my @shapes = sort { $remaining{$b}{count} <=> $remaining{$a}{count} || $a cmp $b } keys %remaining;
for my $s (@shapes[0 .. ($#shapes < $opt{limit} - 1 ? $#shapes : $opt{limit} - 1)]) {
  push @out, sprintf('  %6d  %-40s %s', $remaining{$s}{count}, $s, $remaining{$s}{at});
}
push @out, sprintf('  ... %d more shapes (--limit N, or --remaining for every line)', @shapes - $opt{limit})
  if @shapes > $opt{limit};

if ($opt{remaining}) {
  push @out, '', 'Every remaining occurrence:';
  push @out, "  $_" for @remaining_all;
}

my $pending = @moves || @changes;
if ($opt{mode} eq 'check' && $pending) {
  push @out, '', 'NOT A NO-OP: the tree still has old identifiers (first ' . $opt{limit} . ' shown).';
  my $shown = 0;
  for my $m (@moves) {
    last if $shown++ >= $opt{limit};
    push @out, "  mv $m->[0] -> $m->[1]";
  }
  for my $c (@changes) {
    last if $shown++ >= $opt{limit};
    push @out, sprintf('  %s:%d: %s', $c->[0], $c->[1], trim($c->[2]));
    push @out, sprintf('  %s   => %s', ' ' x length("$c->[0]:$c->[1]"), trim($c->[3]));
  }
  push @out, 'Run scripts/rename/rehearse.sh to rewrite them, or mark a line that has to keep the old',
    'name on purpose with `rename:keep` (see scripts/rename/rules.tsv).';
}

my $text = join("\n", @out) . "\n";
print $text;
if ($opt{report}) {
  open my $rep, '>', $opt{report} or die "rename.pl: cannot write $opt{report}: $!\n";
  print $rep $text;
  close $rep;
}

exit($opt{mode} eq 'check' && $pending ? 1 : 0);
