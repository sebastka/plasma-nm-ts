#!/bin/sh
set -eu

# ./repo-settings.sh apply|check [--rulesets]
# The repository's GitHub settings, from .github/repository/:
#   settings.json   merge options, security features, Actions permissions
#   rulesets/*.json rulesets, matched to the live ones by name
#
# apply  writes them to GitHub (needs admin rights: run it with your own gh login)
# check  compares them with GitHub and exits 1 on drift. With --rulesets, only the
#        rulesets: the rest needs admin rights to read, which CI's token lacks.
#
# A live ruleset without a file counts as drift. apply never deletes one: do it by hand.
main()
{
    case "${1:-}" in
        apply|check) action="$1" ;;
        *) printf -- 'Usage: %s apply|check [--rulesets]\n' "${0##*/}" >&2; exit 2 ;;
    esac
    only_rulesets=false
    [ "${2:-}" = --rulesets ] && only_rulesets=true

    cd "$(dirname "$0")/.."
    dir=.github/repository
    repo="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
    drift=0

    if [ "$action" = apply ]; then
        apply_settings
        for file in "$dir"/rulesets/*.json; do apply_ruleset "$file"; done
        printf -- 'Applied %s to %s\n' "$dir" "$repo"
    else
        [ "$only_rulesets" = true ] || check_settings
        for file in "$dir"/rulesets/*.json; do check_ruleset "$file"; done
        check_unknown_rulesets
        if [ "$drift" -gt 0 ]; then
            printf -- '%s differs from %s: run scripts/repo-settings.sh apply, or update the files\n' "$repo" "$dir" >&2
            exit 1
        fi
        printf -- '%s matches %s\n' "$repo" "$dir"
    fi
}

apply_settings()
{
    jq '.repository' "$dir/settings.json" | gh api --method PATCH "repos/$repo" --input - >/dev/null
    toggle vulnerability-alerts "$(jq '.vulnerability_alerts' "$dir/settings.json")"
    toggle private-vulnerability-reporting "$(jq '.private_vulnerability_reporting' "$dir/settings.json")"
    jq '.actions' "$dir/settings.json" | gh api --method PUT "repos/$repo/actions/permissions" --input - >/dev/null
    jq '.workflow_permissions' "$dir/settings.json" | gh api --method PUT "repos/$repo/actions/permissions/workflow" --input - >/dev/null
}

# toggle <endpoint> true|false
toggle()
{
    if [ "$2" = true ]; then
        gh api --method PUT "repos/$repo/$1" >/dev/null
    else
        gh api --method DELETE "repos/$repo/$1" >/dev/null
    fi
}

# apply_ruleset <file>: update the live ruleset of that name, or create it
apply_ruleset()
{
    id="$(ruleset_id "$(jq -r '.name' "$1")")"
    if [ -n "$id" ]; then
        gh api --method PUT "repos/$repo/rulesets/$id" --input "$1" >/dev/null
    else
        gh api --method POST "repos/$repo/rulesets" --input "$1" >/dev/null
    fi
}

check_settings()
{
    compare "repository settings" "$(jq '.repository' "$dir/settings.json")" "$(gh api "repos/$repo")"
    compare "Actions permissions" "$(jq '.actions' "$dir/settings.json")" "$(gh api "repos/$repo/actions/permissions")"
    compare "workflow permissions" "$(jq '.workflow_permissions' "$dir/settings.json")" "$(gh api "repos/$repo/actions/permissions/workflow")"
    compare "private vulnerability reporting" \
        "$(jq '{enabled: .private_vulnerability_reporting}' "$dir/settings.json")" \
        "$(gh api "repos/$repo/private-vulnerability-reporting")"

    # 204 when enabled, 404 when not
    live=false
    gh api "repos/$repo/vulnerability-alerts" >/dev/null 2>&1 && live=true
    compare "vulnerability alerts" "$(jq '{enabled: .vulnerability_alerts}' "$dir/settings.json")" "{\"enabled\": $live}"
}

# check_ruleset <file>
check_ruleset()
{
    name="$(jq -r '.name' "$1")"
    id="$(ruleset_id "$name")"
    if [ -z "$id" ]; then
        printf -- 'DRIFT ruleset %s: missing\n' "$name" >&2
        drift=$((drift + 1))
        return
    fi

    live="$(gh api "repos/$repo/rulesets/$id")"
    # The same set of rules, nothing more...
    want_types="$(jq -c '[.rules[].type] | sort' "$1")"
    live_types="$(printf -- '%s' "$live" | jq -c '[.rules[].type] | sort')"
    if [ "$want_types" != "$live_types" ]; then
        printf -- 'DRIFT ruleset %s: rules %s, expected %s\n' "$name" "$live_types" "$want_types" >&2
        drift=$((drift + 1))
    fi
    # ...the same required checks, nothing more...
    checks='[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | sort'
    want_checks="$(jq -c "$checks" "$1")"
    live_checks="$(printf -- '%s' "$live" | jq -c "$checks")"
    if [ "$want_checks" != "$live_checks" ]; then
        printf -- 'DRIFT ruleset %s: required checks %s, expected %s\n' "$name" "$live_checks" "$want_checks" >&2
        drift=$((drift + 1))
    fi
    # ...with the values of the file. bypass_actors is only shown to admins.
    compare "ruleset $name" "$(normalise <"$1")" "$(printf -- '%s' "$live" | normalise)"
}

# Live rulesets that have no file
check_unknown_rulesets()
{
    known="$(jq -s 'map(.name)' "$dir"/rulesets/*.json)"
    unknown="$(gh api "repos/$repo/rulesets" | jq -r --argjson known "$known" \
        '.[] | select(.name | IN($known[]) | not) | "\(.name) (id \(.id))"')"
    if [ -n "$unknown" ]; then
        printf -- '%s\n' "$unknown" | sed 's/^/DRIFT ruleset without a file: /' >&2
        drift=$((drift + $(printf -- '%s\n' "$unknown" | wc -l)))
    fi
}

# Rules by type, required checks by context and without their app, so that
# order and server-side additions do not count as drift
normalise()
{
    jq '{name, target, enforcement, conditions, bypass_actors,
         rules: (.rules | map(
             if .type == "required_status_checks"
             then .parameters.required_status_checks |= (map({context}) | sort_by(.context))
             else . end) | sort_by(.type))}'
}

# ruleset_id <name>: the id of the live ruleset of that name, if any
ruleset_id()
{
    gh api "repos/$repo/rulesets" --jq ".[] | select(.name == \"$1\") | .id"
}

# compare <label> <want json> <live json>: every value of <want> must be in
# <live>, and lists of plain values must be equal. The bypass actors, which
# <live> hides (null) from non-admins, are skipped then.
compare()
{
    differences="$(jq -rn --argjson want "$2" --argjson live "$3" '
        $want | paths(type != "object" and (type != "array" or all(.[]; type != "object" and type != "array")))
        # The items of a list of plain values: the list itself is compared
        | select(.[-1] | type != "number")
        | . as $path
        | ($want | getpath($path)) as $w
        | ($live | getpath($path)) as $l
        | select($w != $l)
        | select(($l == null and ($path[0] == "bypass_actors")) | not)
        | "\($path | map(tostring) | join(".")): \($l | tojson), expected \($w | tojson)"')"

    if [ -n "$differences" ]; then
        printf -- '%s\n' "$differences" | sed "s/^/DRIFT $1: /" >&2
        drift=$((drift + $(printf -- '%s\n' "$differences" | wc -l)))
    else
        printf -- 'ok    %s\n' "$1"
    fi
}

main "$@"
