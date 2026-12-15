#!/usr/bin/env bash
# The safety dumps upgrade.yml takes before an update, one set per run:
# <dir>/<database>-<set>.sql.gz, where <set> is the run's timestamp
# (YYYYMMDDTHHMMSS; sets taken before this script were named by date,
# YYYY-MM-DD, and sort before them).
#
# A set is complete when:
#   - the playbook marked it once every dump was written and checked
#     (<dir>/set-<set>.ok, listing its databases), and each listed dump is
#     still there and not empty;
#   - for a set from before the marker existed: every file of it passes
#     gzip -t, and it holds every database expected now that the older sets
#     had (a module added since has no dump in them, that does not make them
#     partial).
#
#   upgrade_dumps.sh prepare <dir>
#       Create the directory, root 0700; refuse a symbolic link.
#   upgrade_dumps.sh prune <dir> <keep> <db>...
#       Keep the <keep> most recent complete sets and delete every other set
#       of these databases, partial ones included, plus leftover .part files
#       and orphan markers. When no set is complete, delete nothing but the
#       .part files: never remove a possible way back before a new one exists.
#   upgrade_dumps.sh check <dir> <margin_mb> <db>...
#       Fail, with the figures, when the partition holding <dir> has less
#       room than 1.5 × the most recent complete set plus the margin (the
#       margin alone when no set is complete).
#   upgrade_dumps.sh mark <dir> <set> <db>...
#       Check every dump of the set (gzip -t, at least 1 KB) and record the
#       set as complete, with its databases. Fails when one is missing or
#       damaged.
#
# Only <database>-<set>.sql.gz files of the suite's databases are touched:
# anything else in the directory is left alone. The directory is still meant
# for these dumps only.
set -euo pipefail

cmd="${1:?usage: upgrade_dumps.sh prepare|prune|check|mark <dir> ...}"
dir="${2:?dumps directory}"
shift 2

# Every database a suite release ever had: dumps of a module removed since
# are still recognised (and pruned) as the suite's.
SUITE_DBS="pilot risk compliance audit vendor asset access surface appsec watch"
SET_RE='([0-9]{4}-[0-9]{2}-[0-9]{2}|[0-9]{8}T[0-9]{6})'

is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

valid_db() { [[ "$1" =~ ^[a-z][a-z0-9_]*$ ]]; }

check_dbs() {
    local db
    for db in "$@"; do
        valid_db "$db" || { echo "not a database name: $db" >&2; exit 2; }
    done
}

known_dbs() {                       # expected now, ever in the suite, or listed in a marker
    { printf '%s\n' "$@" $SUITE_DBS; cat "$dir"/set-*.ok 2>/dev/null || true; } \
        | grep -E '^[a-z][a-z0-9_]*$' | sort -u
}

# Sets present (suite databases only), most recent first.
sets() {
    local db f name
    for db in $(known_dbs "$@"); do
        for f in "$dir/$db-"*.sql.gz; do
            [ -f "$f" ] || continue
            name="${f##*/}"
            name="${name#"$db-"}"
            name="${name%.sql.gz}"
            if [[ "$name" =~ ^$SET_RE$ ]]; then echo "$name"; fi
        done
    done | sort -ru
}

# Of the databases given, those the unmarked sets had: a module added since
# has no dump in them.
legacy_dbs() {
    local db f s
    for db in "$@"; do
        for f in "$dir/$db-"*.sql.gz; do
            [ -f "$f" ] || continue
            s="${f##*/}"; s="${s#"$db-"}"; s="${s%.sql.gz}"
            if [ ! -f "$dir/set-$s.ok" ]; then echo "$db"; break; fi
        done
    done
    return 0
}

complete() {                        # $1=set, then the databases expected now
    local s="$1" db f listed wanted
    shift
    if [ -f "$dir/set-$s.ok" ]; then
        listed="$(grep -E '^[a-z][a-z0-9_]*$' "$dir/set-$s.ok" || true)"
        [ -n "$listed" ] || return 1
        for db in $listed; do
            [ -s "$dir/$db-$s.sql.gz" ] || return 1
        done
        return 0
    fi
    wanted="$(legacy_dbs "$@")"
    [ -n "$wanted" ] || return 1
    for db in $wanted; do
        [ -s "$dir/$db-$s.sql.gz" ] || return 1
    done
    for db in $(known_dbs "$@"); do
        f="$dir/$db-$s.sql.gz"
        [ -f "$f" ] || continue
        gzip -t "$f" 2>/dev/null || return 1
    done
    return 0
}

complete_sets() {
    local s
    for s in $(sets "$@"); do
        if complete "$s" "$@"; then echo "$s"; fi
    done
    return 0
}

size_mb() {                         # $1=set, then the databases
    local s="$1" db total=0 n
    shift
    for db in $(known_dbs "$@"); do
        [ -f "$dir/$db-$s.sql.gz" ] || continue
        n=$(stat -c %s "$dir/$db-$s.sql.gz")
        total=$(( total + n ))
    done
    echo $(( (total + 1048575) / 1048576 ))
}

remove_set() {                      # $1=set, then the databases
    local s="$1" db
    shift
    for db in $(known_dbs "$@"); do
        rm -f -- "$dir/$db-$s.sql.gz"
    done
    rm -f -- "$dir/set-$s.ok"
}

case "$cmd" in
    prepare)
        if [ -L "$dir" ]; then
            echo "$dir is a symbolic link: refusing to write dumps through it" >&2
            exit 1
        fi
        mkdir -p -- "$dir"
        chown root:root -- "$dir"
        chmod 0700 -- "$dir"
        ;;
    prune)
        keep="${1:?number of sets to keep}"
        shift
        check_dbs "$@"
        if ! is_number "$keep" || [ "$keep" -lt 1 ]; then
            echo "keep must be a whole number, at least 1" >&2
            exit 2
        fi
        [ -d "$dir" ] || exit 0
        for db in $(known_dbs "$@"); do
            for f in "$dir/$db-"*.sql.gz.part; do
                if [ -f "$f" ]; then rm -f -- "$f"; echo "removed leftover ${f##*/}"; fi
            done
        done
        # Not `complete_sets | head`: head closing the pipe early fails it
        # under pipefail, and set -e ends the script in silence.
        all="$(complete_sets "$@")"
        if [ -z "$all" ]; then
            echo "warning: no complete set of dumps in $dir — no set removed"
            exit 0
        fi
        kept="$(sed -n "1,${keep}p" <<<"$all")"
        for s in $(sets "$@"); do
            grep -qx -- "$s" <<<"$kept" && continue
            remove_set "$s" "$@"
            echo "removed set $s"
        done
        present="$(sets "$@")"
        for m in "$dir"/set-*.ok; do                       # markers left without dumps
            [ -f "$m" ] || continue
            s="${m##*/set-}"; s="${s%.ok}"
            grep -qx -- "$s" <<<"$present" || rm -f -- "$m"
        done
        echo "kept: $(echo $kept)"
        ;;
    check)
        margin="${1:?margin in MB}"
        shift
        check_dbs "$@"
        is_number "$margin" || { echo "margin must be a whole number of MB" >&2; exit 2; }
        all="$(complete_sets "$@")"
        last="$(sed -n 1p <<<"$all")"
        need="$margin"
        if [ -n "$last" ]; then need=$(( $(size_mb "$last" "$@") * 3 / 2 + margin )); fi
        free="$(df -Pm -- "$dir" | awk 'NR == 2 { print $4 }')"
        is_number "$free" || { echo "could not read the free room of $dir" >&2; exit 1; }
        if [ "$free" -lt "$need" ]; then
            echo "not enough room for the safety dumps in $dir: ${free} MB free, ${need} MB needed" \
                 "(1.5 × the last complete set${last:+, $last,} + ${margin} MB margin)." >&2
            exit 1
        fi
        echo "room for the safety dumps: ${free} MB free, ${need} MB needed"
        ;;
    mark)
        s="${1:?set}"
        shift
        check_dbs "$@"
        [[ "$s" =~ ^$SET_RE$ ]] || { echo "not a set name: $s" >&2; exit 2; }
        [ $# -gt 0 ] || { echo "no database given" >&2; exit 2; }
        for db in "$@"; do
            f="$dir/$db-$s.sql.gz"
            gzip -t "$f" || { echo "${f##*/} is missing or damaged" >&2; exit 1; }
            # An empty dump signals an unreachable database.
            [ "$(stat -c %s "$f")" -ge 1024 ] || { echo "${f##*/} is nearly empty" >&2; exit 1; }
        done
        printf '%s\n' "$@" > "$dir/set-$s.ok"
        ;;
    *)
        echo "unknown command: $cmd" >&2
        exit 2
        ;;
esac
