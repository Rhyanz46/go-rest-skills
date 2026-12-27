#!/usr/bin/env bash
# go-rest-clean-arch architectural lint
# Scans the current directory tree for violations of the static-auditable
# hard rules from the go-rest-clean-arch skill.
#
# Usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/Rhyanz46/go-rest-skills/main/tools/lint.sh)
#
# Or vendor it at a pinned tag (replace <tag> with a release tag):
#   curl -fsSL https://raw.githubusercontent.com/Rhyanz46/go-rest-skills/<tag>/tools/lint.sh -o scripts/lint-arch.sh
#   chmod +x scripts/lint-arch.sh
#   ./scripts/lint-arch.sh
#
# Requires: bash 3.2+ and perl 5.10+. Every check runs on that single engine, so
# the result does not depend on ripgrep, git, or whether files are tracked.
#
# Exit code 0 = clean, 1 = violations found, 2 = the lint itself could not run.
# Each rule that fails prints its number and the offending file:line.

set -u

# ---- helpers ----------------------------------------------------------------

violations=0
MATCHES=""

die() {
    echo "go-rest-clean-arch lint: $1" >&2
    exit 2
}

# Shared scanner. Arguments: <mode> <pattern> <extra> <window> <path...>
#   line    report each line matching <pattern>
#   multi   report the first line of each match; the pattern may span lines
#   loop    report lines matching <pattern> inside the body of a `for` loop
#   nearby  report lines matching <pattern> unless <extra> matches within the
#           next <window> lines (previous ones when <window> is negative).
#           %NAME% in <extra> stands for what group 1 of <pattern> captured.
# shellcheck disable=SC2016  # perl source, must not be expanded by the shell
SCANNER='
use strict; use warnings; use File::Find;
my ($mode, $pattern, $extra, $window, @paths) = @ARGV;
my $re = qr/$pattern/m;
my @files;
for my $p (grep { -e } @paths) {
    find({ no_chdir => 1, wanted => sub {
        if (-d && m{/(?:vendor|\.git)$}) { $File::Find::prune = 1; return }
        push @files, $_ if -f && /\.go$/;
    } }, $p);
}
for my $file (sort @files) {
    open my $fh, "<", $file or die "cannot read $file: $!\n";
    my $src = do { local $/; <$fh> };
    close $fh;
    next unless defined $src;
    my @lines = split /\n/, $src, -1;
    my %hit;
    my $line_at = sub { 1 + (substr($src, 0, $_[0]) =~ tr/\n//) };
    if ($mode eq "line" || $mode eq "nearby") {
        for my $i (0 .. $#lines) {
            next unless $lines[$i] =~ $re;
            my $name = quotemeta($1 // "");
            if ($mode eq "nearby") {
                my ($from, $to) = $window < 0 ? ($i + $window, $i) : ($i, $i + $window);
                $from = 0 if $from < 0; $to = $#lines if $to > $#lines;
                (my $near = $extra) =~ s/%NAME%/$name/g;
                next if join("\n", @lines[$from .. $to]) =~ /$near/m;
            }
            $hit{$i + 1} = 1;
        }
    } elsif ($mode eq "multi") {
        while ($src =~ /$re/g) { $hit{ $line_at->($-[0]) } = 1 }
    } elsif ($mode eq "loop") {
        # Same length as $src with strings, runes and comments blanked, so braces
        # inside them cannot unbalance the loop matcher.
        (my $code = $src) =~ s{(//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|`[^`]*`|\x27(?:\\.|[^\x27\\\n])+\x27)}{
            (my $blank = $1) =~ s/[^\n]/ /g; $blank
        }gse;
        # A brace group followed by another one on the same line belongs to the
        # header: for _, x := range []T{{1}, {2}} {
        while ($code =~ /^[ \t]*for\b(?:[^{}]|(\{(?:[^{}]++|(?1))*+\})(?=[^{}\n]*\{))*+(\{(?:[^{}]++|(?2))*+\})/mg) {
            my ($start, $body) = ($-[2], $2);
            my $resume = $start + 1;
            while ($body =~ /$re/g) { $hit{ $line_at->($start + $-[0]) } = 1 }
            pos($code) = $resume;
        }
    } else { die "unknown mode $mode\n" }
    print "$file:$_:$lines[$_ - 1]\n" for sort { $a <=> $b } keys %hit;
}
'

# Results land in MATCHES rather than on stdout, so a scanner failure stops the
# lint instead of looking like "no matches".
run_scanner() {
    MATCHES=$(perl -e "$SCANNER" -- "$@" </dev/null) || die "scanner failed for pattern: $2"
}
scan()        { local p="$1"; shift; run_scanner line  "$p" "" 0 "$@"; }
scan_multi()  { local p="$1"; shift; run_scanner multi "$p" "" 0 "$@"; }
scan_loops()  { local p="$1"; shift; run_scanner loop  "$p" "" 0 "$@"; }
# scan_missing <pattern> <window> <required-nearby> <path...>
scan_missing() {
    local p="$1" window="$2" required="$3"; shift 3
    run_scanner nearby "$p" "$required" "$window" "$@"
}

keep() { MATCHES=$(printf '%s' "$MATCHES" | grep -E  "$1" || true); }
drop() { MATCHES=$(printf '%s' "$MATCHES" | grep -vE "$1" || true); }

report() {
    local rule="$1" headline="$2"
    if [[ -n "$MATCHES" ]]; then
        violations=$((violations + 1))
        printf '\n[Rule #%s] %s\n' "$rule" "$headline"
        printf '%s\n' "$MATCHES" | sed 's/^/  /'
    fi
}

# Prints what a reviewer should look at, without failing the lint.
advise() {
    [[ -n "$MATCHES" ]] || return 0
    printf '\n[advisory, rule #%s] %s\n' "$1" "$2"
    printf '%s\n' "$MATCHES" | sed 's/^/  /'
}

matched_files() { printf '%s\n' "$MATCHES" | cut -d: -f1 | sort -u; }

# ---- preconditions ----------------------------------------------------------

if [[ ! -d app ]]; then
    echo "skipped: no app/ directory at $(pwd) — this lint targets go-rest-clean-arch projects" >&2
    exit 0
fi

command -v perl >/dev/null 2>&1 || die "perl is required but was not found; nothing was checked"

TESTS='_test\.go:[0-9]+:'
IGNORED='// ignored: *[[:alnum:]]'
ALL_GO=(app pkg routes database config cmd main.go)

echo "go-rest-clean-arch lint — scanning $(pwd)"
echo "----------------------------------------"

# ---- Rule #4: layer dependency direction ------------------------------------

IMPORT='^\s*(?:import\s+)?(?:[\w.]+\s+)?'

scan "${IMPORT}\"(?:gorm\\.io/[^\"]+|github\\.com/gin-gonic/gin|[^\"]*/database/schemas)\"" app/use_case
report 4 "use_case imports forbidden package (gorm, gin, or database/schemas)"

scan "${IMPORT}\"(?:gorm\\.io/[^\"]+|[^\"]*/database/schemas)\"" app/controller
report 4 "controller imports forbidden package (gorm or database/schemas)"

scan "${IMPORT}\"github\\.com/gin-gonic/gin\"" app/repository
report 4 "repository imports forbidden package (gin)"

# ---- Rule #6: three model sets — no GORM tags outside repo/schemas ----------

scan 'gorm:"' app/use_case app/controller
report 6 "GORM struct tags found outside repository/schemas layer"

# ---- Rule #7: GetAuthClaim only in controller -------------------------------

scan 'GetAuthClaim|GetUserIDFromContext|c\.Get\("user_id"\)|\*gin\.Context' app/use_case app/repository
report 7 "auth-context handle (gin.Context / GetAuthClaim) used outside controller"

# ---- Rule #8: Filter Pattern — flag GetByX / FindByX repository methods -----

scan 'func\s+\(\w+\s+\*?\w+Repository\w*\)\s+(GetBy|FindBy|ListBy)\w+' app/repository
report 8 "repository method named GetBy/FindBy/ListBy<X> (use Filter struct on GetOne/List instead)"

# ---- Rule #9: validation in rules.go, not binding tags / ShouldBindJSON -----

scan 'binding:"' app/controller
report 9 "controller still uses binding: tag (legacy validation)"

# ShouldBindQuery is fine here — only the JSON-body case is the smell.
scan 'ShouldBindJSON' app/controller
report 9 "controller uses c.ShouldBindJSON (use map_validator.ValidateJSON[T] instead)"

# ---- Rule #10: shared utilities, not per-feature copies ---------------------

scan '\btime\.LoadLocation\b' app
drop '^app/use_case/common/timezone\.go:'
report 10 "time.LoadLocation called directly (use common.LoadLocationOrDefault)"

scan '\(\s*[\w.]+\s*-\s*1\s*\)\s*\*\s*[A-Za-z_]\w*' app
report 10 "hand-rolled pagination offset math (use pkg/paginate_utils)"

scan 'c\.JSON\([^,]+,\s*gin\.H\{' app/controller
report 10 "raw gin.H response shape in controller (use common.SendSuccess/SendError)"

# ---- Rule #11: N+1 in use_case loops (heuristic) ----------------------------

scan_loops '\b\w+\.\w*[Rr]epo(?:sitory)?\.\w+\(' app/use_case
drop "$TESTS"
report 11 "loop in use_case with repo method call inside (likely N+1; verify and refactor to batch fetch)"

# ---- Rule #12: placeholder no-op heuristics ---------------------------------

scan '//\s*(For now|TODO|placeholder|Implementation would go here|In production this should)' app
report 12 "placeholder/TODO comment likely guarding a no-op (verify the function actually implements its contract)"

# ---- Rule #13: output timestamps stay UTC -----------------------------------

# Only transform.go is checked: filter inputs elsewhere legitimately convert.
scan '\.In\(' app/use_case
keep '/transform\.go:'
drop 'time\.Now\(\)\.In\('
report 13 "time.Time.In(loc) called inside a transform — output should stay UTC, only filter inputs convert"

# ---- Rule #17: REST surface naming ------------------------------------------

ROUTE='\b\w+\.(?:GET|POST|PUT|DELETE|PATCH|OPTIONS|HEAD|Any|Group)\("'
LOOKUP='c\.(?:Param|Query|DefaultQuery|GetQuery|QueryArray)\("'

scan 'json:"[^",]*[A-Z]' app/controller
report 17 "json: tag value contains uppercase (use snake_case)"

for tag in form uri; do
    scan "${tag}:\"[^\",]*_" app/controller
    report 17 "${tag}: tag value uses snake_case (use kebab-case)"

    scan "${tag}:\"[^\",]*[A-Z]" app/controller
    report 17 "${tag}: tag value contains uppercase (use kebab-case)"
done

scan "${ROUTE}[^\"]*_" routes
report 17 "route path contains underscore (use kebab-case for segments and :params)"

scan "${ROUTE}[^\"]*[A-Z]" routes
report 17 "route path contains uppercase (use kebab-case)"

# Lookup keys mirror the route param, so this catches a renamed route whose
# lookup was forgotten.
scan "${LOOKUP}[^\"]*[_A-Z]" app/controller
report 17 "c.Param/Query lookup key is not kebab-case (must match kebab-case route param)"

# ---- Rule #18: 5xx sanitization + request_id propagation --------------------

scan_multi 'c\.JSON\([^)]{0,400}err\.Error\(\)' app/controller
report 18 "controller passes err.Error() through c.JSON (use common.SendError to sanitize 5xx)"

scan 'c\.JSON\([^)]*gin\.H\{[^}]*"error"' app/controller
report 18 "controller returns ad-hoc gin.H error shape (use common.SendError)"

# Heuristic: looks for the request ID on the same line as the log call.
scan '\blog\.(Printf|Println|Print|Errorf|Warnf|Infof)\(' app/use_case app/repository
drop 'RequestIDFrom|request_id='
report 18 "log line below the controller layer without request_id from context (advisory: include common_utils.RequestIDFrom(ctx))"

# ---- Rule #19: never ignore errors ------------------------------------------

# Calls that return an error as their last value. Not exhaustive: errcheck is
# the full backstop. A trailing `// ignored: <reason>` is the sanctioned opt-out.
ERR_CALLS='(?:json\.(?:Marshal|MarshalIndent|Unmarshal)|os\.(?:Open|Create|ReadFile|WriteFile|MkdirAll|Remove)|http\.(?:Get|Post|NewRequest\w*)|time\.(?:LoadLocation|Parse|ParseInLocation|ParseDuration)|uuid\.Parse|strconv\.(?:Atoi|Parse\w+)|sql\.Open|godotenv\.\w+|(?:\w+\.)*(?:db|DB|stmt|tx)\.(?:Exec|Commit|Rollback)|(?:\w+\.)*(?:server|srv)\.Shutdown|(?:\w+\.)*\w*(?:[Rr]epo|[Rr]epository|[Uu]se[Cc]ase|[Cc]lient)\.\w+)\('
scan "(?:^\\s*|,\\s*)_\\s*:?=\\s*${ERR_CALLS}" "${ALL_GO[@]}"
drop "$TESTS"; drop "$IGNORED"
report 19 "discarded error from a function that commonly returns one (use errcheck for full coverage)"

# `v := i.(T)` and `f(i.(T))` panic on mismatch; `v, ok := i.(T)` does not.
scan '^\s*\w+\s*:?=\s*[^\n]*\.\((?!type\))[\w.*\[\]{}]+\)\s*(?://.*)?$|[(,]\s*[\w.]+\.\((?!type\))[\w.*\[\]{}]+\)\s*[,)]' "${ALL_GO[@]}"
drop "$TESTS"
report 19 "single-value type assertion (use two-value form: v, ok := i.(T))"

scan_multi "go\\s+func\\([^)]*\\)\\s*\\{[^}]{0,200}\\b_\\s*=\\s*\\w(?![^\\n]*${IGNORED})" app
drop "$TESTS"
report 19 "goroutine likely swallows error (assign to _ instead of logging it)"

# ---- Rule #20: resource cleanup ---------------------------------------------

scan_missing '(?:,\s*([\w.]+)\s*:?=\s*)?context\.(?:WithCancel|WithTimeout|WithDeadline)\(' 8 '^\s*(?:defer\s+)?%NAME%\(\)' app
report 20 "context.WithCancel/WithTimeout/WithDeadline without a nearby call to its cancel function"

# http.NewRequest is excluded: it never returns a body to close.
scan_missing 'http\.Get\(|http\.Post\(|\.Do\(req|httpClient\.Do\(' 8 'defer.*\.Body\.Close' app pkg
report 20 "HTTP request without nearby 'defer resp.Body.Close()'"

scan 'go\s+func\(\s*\)' app pkg
report 20 "goroutine spawned without a context parameter (verify it has a termination contract)"

scan_missing 'time\.NewTicker\(' 6 '\.Stop\(\)' app pkg
report 20 "time.NewTicker without nearby 'defer ticker.Stop()'"

# ---- Rule #22: swagger gated by basic auth + env ----------------------------

# A file that registers swagger must also mention gin.BasicAuth AND the
# SWAGGER_USER / SWAGGER_PASSWORD gate.
scan '^(?!\s*//).*(?:ginSwagger\.WrapHandler|swaggerFiles\.Handler)' "${ALL_GO[@]}"
ungated=""
while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if ! grep -vE '^[[:space:]]*//' "$file" | grep -q 'gin\.BasicAuth' ||
       ! grep -vE '^[[:space:]]*//' "$file" | grep -qE 'SwaggerUser|SwaggerPassword|SWAGGER_USER|SWAGGER_PASSWORD'; then
        ungated+="${file}: swagger registered without BasicAuth + env presence gate"$'\n'
    fi
done <<< "$(matched_files)"
MATCHES="${ungated%$'\n'}"
report 22 "swagger UI exposed without BasicAuth gated on SWAGGER_USER/SWAGGER_PASSWORD env presence"

scan 'gin\.Accounts\{\s*"[^"]+":\s*"[^"]+"' "${ALL_GO[@]}"
report 22 "swagger BasicAuth uses hardcoded credentials (must come from config/env)"

# ---- Rule #23: orphan prevention --------------------------------------------

scan 'gorm:"[^"]*many2many:[^"]*"' database/schemas
drop 'constraint:'
report 23 "many2many relation without 'constraint:OnDelete/OnUpdate' — orphan policy not declared"

scan 'gorm:"[^"]*foreignKey:[^"]*"' database/schemas
drop 'constraint:'
report 23 "foreignKey relation without 'constraint:OnDelete' — orphan policy not declared"

# Heuristic: surface the file so the reviewer can check the join table.
scan 'gorm\.DeletedAt' database/schemas
asymmetric=""
while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if grep -q 'many2many:' "$file"; then
        asymmetric+="${file}: schema uses gorm.DeletedAt and many2many — verify join table soft-delete symmetry"$'\n'
    fi
done <<< "$(matched_files)"
MATCHES="${asymmetric%$'\n'}"
advise 23 "soft-delete symmetry is not statically verifiable; review the join table"

# ---- Rule #24: no silent numeric narrowing ----------------------------------

# A cast on a pointer dereference strongly implies a request-struct value.
scan '\b(uint8|uint16|uint32|int8|int16|int32)\(\*' app
report 24 "narrowing/sign-converting cast on pointer dereference (verify range was validated in rules.go or add explicit bounds check)"

# Full width: only the sign can go wrong, so the variable must come from
# ParseUint or be compared with 0.
VAR='([a-z][A-Za-z0-9_.]*)'
scan_missing "\\b(?:uint|uint64)\\(${VAR}\\)" -6 '(?<![\w.])%NAME%(?:\s*,\s*\w+\s*:?=\s*strconv\.ParseUint\(|\s*(?:<=?|>=?)\s*0\b)' app
drop "$TESTS"
report 24 "int→uint cast on a variable without a sign check on it (verify source ≥ 0)"

# Narrower types also lose high bits, so the upper bound must be checked too.
for bits in 8 16 32; do
    scan_missing "\\buint${bits}\\(${VAR}\\)" -6 "(?<![\\w.])%NAME%\\s*(?:<=?|>=?)\\s*math\\.MaxUint${bits}\\b" app
    drop "$TESTS"
    report 24 "narrowing cast to uint${bits} without a math.MaxUint${bits} check on the variable"
done

# ---- summary ----------------------------------------------------------------

echo
if [[ "$violations" -eq 0 ]]; then
    echo "✅ go-rest-clean-arch lint: all clean"
    exit 0
else
    echo "❌ go-rest-clean-arch lint: $violations check(s) flagged"
    echo "   Fix the issues above or add a justification comment in your PR."
    exit 1
fi
