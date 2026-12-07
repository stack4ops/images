#!/usr/bin/env bash
# Delete everything in one repository: every tagged image, every index
# child, and every referrer hanging off any of them -- signatures,
# attestations, SBOMs. The companion of prune-referrers.sh, which keeps
# the images; this one does not.
#
# Dry run unless --delete is given.
#
# Three things worth knowing before using it:
#
#   * Depth first. A manifest's referrers (and their referrers) and an
#     index's children go before the manifest itself, so the registry
#     never holds something pointing at a subject that is already gone.
#
#   * Deleting by digest takes every tag on that digest with it. An
#     index tagged `latest` and `2.1.23` is one DELETE; the second tag
#     then shows up as "already gone".
#
#   * Untagged manifests are invisible here, exactly as in
#     prune-referrers.sh: an old index a rebuild moved the tag away from
#     is not listed by the registry and cannot be reached. Blobs are not
#     deleted either -- the registry's garbage collection removes them
#     once nothing references them (in zot: gc enabled, then its
#     interval or a restart).
#
# Needs curl and jq, and a zot policy that grants delete on the repo.
# In zot, delete requires read.

set -euo pipefail

# ---------------------------------------------------------------------
# Defaults. Edit these so the everyday call is just
#
#     ./registry-wipe.sh --repo stack4ops/images/zot
#
# A flag beats the environment, the environment beats these.
# ---------------------------------------------------------------------
DEFAULT_REGISTRY="registry.stack4ops.com"
# A path, never a password. Missing is fine: the run is then anonymous,
# which is enough to look and not enough to delete.
DEFAULT_CREDS="$HOME/.config/argunix/registry-creds"
# ---------------------------------------------------------------------

registry=""
repos=()
creds_file=""
creds_explicit=0
do_delete=0

usage() {
    cat >&2 <<EOF
usage: $(basename "$0") --repo PATH [--repo PATH ...] [options]

  --repo PATH         repository path, e.g. stack4ops/images/zot;
                      may be given several times
  --registry HOST     registry host; default $DEFAULT_REGISTRY
                      or \$ARGUNIX_REGISTRY
  --creds FILE        file containing one line, user:password; default
                      $DEFAULT_CREDS or \$ARGUNIX_REGISTRY_CREDS.
                      Missing default means an anonymous run.
  --delete            actually delete; without it, only report
  --plain-http        talk HTTP instead of HTTPS

Credentials are read from a file and handed to curl through a config
file, never as an argument, so they stay out of the process list.
EOF
    exit 2
}

scheme="https"
while [ $# -gt 0 ]; do
    case "$1" in
        --registry) registry="${2:?}"; shift 2 ;;
        --repo) repos+=("${2:?}"); shift 2 ;;
        --creds) creds_file="${2:?}"; creds_explicit=1; shift 2 ;;
        --delete) do_delete=1; shift ;;
        --plain-http) scheme="http"; shift ;;
        -h|--help) usage ;;
        *) echo "unknown argument: $1" >&2; usage ;;
    esac
done

registry="${registry:-${ARGUNIX_REGISTRY:-$DEFAULT_REGISTRY}}"
if [ -z "$creds_file" ]; then
    creds_file="${ARGUNIX_REGISTRY_CREDS:-$DEFAULT_CREDS}"
fi

[ "${#repos[@]}" -gt 0 ] || { echo "--repo is required" >&2; usage; }
[ -n "$registry" ] || { echo "no registry: set one in the script or pass --registry" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

# curl config file rather than -u: an argument would show up in ps for
# every process on the box.
curl_cfg=""
tags_body=""
# The `return 0` is load-bearing: a trap whose last command fails sets
# the script's exit status.
cleanup() {
    [ -n "$curl_cfg" ] && rm -f "$curl_cfg"
    [ -n "$tags_body" ] && rm -f "$tags_body"
    return 0
}
trap cleanup EXIT

# A credentials file that was asked for by name and cannot be read is an
# error; the built-in default merely missing is not, because looking
# needs no login and the deleting pass will say plainly that it was
# denied.
if [ -n "$creds_file" ] && [ ! -r "$creds_file" ]; then
    if [ "$creds_explicit" -eq 1 ]; then
        echo "cannot read $creds_file" >&2
        exit 1
    fi
    creds_file=""
fi

if [ -n "$creds_file" ]; then
    creds_line="$(tr -d '\r\n' < "$creds_file" 2>/dev/null || true)"
    # Without a colon curl treats the whole string as a username and
    # prompts for the password on the terminal, which in a script means
    # hanging forever rather than failing. An empty file does the same.
    case "$creds_line" in
        ?*:?*) ;;
        *)
            echo "$creds_file must hold one line in the form user:password" >&2
            exit 1
            ;;
    esac
    curl_cfg="$(mktemp)"
    chmod 600 "$curl_cfg"
    printf 'user = "%s"\n' "$creds_line" > "$curl_cfg"
    unset creds_line
fi

# Timeouts are not optional: a registry that accepts the connection and
# then says nothing would otherwise leave the script sitting silent.
# No --retry: it makes curl write %{http_code} once per attempt.
CURL_COMMON=(-sS --connect-timeout 10 --max-time 120)

req() {
    if [ -n "$curl_cfg" ]; then
        curl --config "$curl_cfg" "${CURL_COMMON[@]}" "$@"
    else
        curl "${CURL_COMMON[@]}" "$@"
    fi
}

MANIFEST_ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json'

n_found=0
n_deleted=0
n_failed=0
denied=0

resolve_tag() {
    # `-I`, never `-X HEAD`: the latter keeps curl waiting for a body the
    # registry never sends, once per tag, until the timeout.
    req -D - -o /dev/null -I -H "Accept: $MANIFEST_ACCEPT" \
        "$base/manifests/$1" 2>/dev/null |
        tr -d '\r' |
        awk 'tolower($1) == "docker-content-digest:" { print $2 }' |
        tail -n1
}

get_manifest() {
    req -H "Accept: $MANIFEST_ACCEPT" "$base/manifests/$1" 2>/dev/null || true
}

list_referrers() {
    # An empty or absent referrers response is normal, not an error.
    req -H 'Accept: application/vnd.oci.image.index.v1+json' \
        "$base/referrers/$1" 2>/dev/null |
        jq -r '.manifests // [] | .[].digest' 2>/dev/null ||
        true
}

delete_manifest() {
    local digest="$1" what="$2" indent="$3" code
    n_found=$((n_found + 1))
    if [ "$do_delete" -eq 0 ]; then
        echo "${indent}would delete $digest  ($what)"
        return 0
    fi
    code="$(req -o /dev/null -w '%{http_code}' -X DELETE "$base/manifests/$digest" || true)"
    code="${code:-000}"
    case "$code" in
        200|202|204)
            echo "${indent}deleted $digest  ($what)"
            n_deleted=$((n_deleted + 1))
            ;;
        404)
            echo "${indent}gone    $digest  ($what)"
            ;;
        401|403)
            echo "${indent}DENIED  $digest  ($what)" >&2
            n_failed=$((n_failed + 1))
            denied=1
            ;;
        405)
            echo "${indent}REFUSED $digest  ($what) -- the registry has deletion disabled" >&2
            n_failed=$((n_failed + 1))
            ;;
        *)
            echo "${indent}FAILED  $digest  ($what) -- HTTP $code" >&2
            n_failed=$((n_failed + 1))
            ;;
    esac
}

# Children and referrers first, then the manifest itself.
declare -A seen=()
wipe() {
    local digest="$1" indent="$2" manifest what child ref
    if [ "${seen[$digest]+set}" = set ]; then
        return 0
    fi
    seen["$digest"]=1

    manifest="$(get_manifest "$digest")"
    if [ -z "$manifest" ]; then
        echo "${indent}gone    $digest"
        return 0
    fi
    what="$(jq -r '.artifactType // .mediaType // "?"' <<< "$manifest" 2>/dev/null || echo "?")"
    echo "${indent}$digest  ($what)"

    while read -r child; do
        [ -n "$child" ] && wipe "$child" "$indent  "
    done < <(jq -r '.manifests // [] | .[].digest' <<< "$manifest" 2>/dev/null || true)

    while read -r ref; do
        [ -n "$ref" ] && wipe "$ref" "$indent  "
    done < <(list_referrers "$digest")

    delete_manifest "$digest" "$what" "$indent  "
}

if [ -n "$curl_cfg" ]; then
    echo "auth:       $creds_file"
else
    echo "auth:       anonymous (deleting will need credentials)"
fi
if [ "$do_delete" -eq 0 ]; then
    echo "mode:       DRY RUN (add --delete to apply)"
else
    echo "mode:       DELETING EVERYTHING in: ${repos[*]}"
fi

tags_body="$(mktemp)"
for repo in "${repos[@]}"; do
    base="$scheme://$registry/v2/$repo"
    echo
    echo "repository: $base"

    # Status and body separately, because `set -euo pipefail` would
    # otherwise kill the script at this assignment without a word.
    tags_code="$(req -o "$tags_body" -w '%{http_code}' "$base/tags/list?n=1000" || true)"
    tags_code="${tags_code:-000}"
    case "$tags_code" in
        2??) ;;
        000) echo "could not reach $registry" >&2; exit 1 ;;
        401|403)
            echo "listing tags was denied (HTTP $tags_code)." >&2
            if [ -z "$curl_cfg" ]; then
                echo "This run is anonymous; point --creds at a user:password file." >&2
            else
                echo "The credentials in $creds_file were rejected, or the policy grants no read on this repo." >&2
            fi
            exit 1
            ;;
        404)
            echo "  no such repository (HTTP 404) -- nothing to do"
            continue
            ;;
        *)
            echo "listing tags failed with HTTP $tags_code" >&2
            head -c 400 "$tags_body" >&2
            echo >&2
            exit 1
            ;;
    esac

    if ! tags="$(jq -r '.tags // [] | .[]' < "$tags_body" 2>/dev/null | sort)"; then
        echo "the tag listing was not JSON:" >&2
        head -c 400 "$tags_body" >&2
        echo >&2
        exit 1
    fi
    if [ -z "$tags" ]; then
        echo "  no tags -- nothing to do"
        continue
    fi
    echo "tags:       $(tr '\n' ' ' <<< "$tags")"
    echo

    while read -r tag; do
        [ -n "$tag" ] || continue
        digest="$(resolve_tag "$tag")"
        if [ -z "$digest" ]; then
            # A tag whose digest an earlier one already took with it.
            echo "tag $tag: already gone"
            continue
        fi
        echo "tag $tag"
        wipe "$digest" "  "
    done <<< "$tags"
done

echo
echo "found $n_found manifest(s), deleted $n_deleted, failed $n_failed"
if [ "$denied" -eq 1 ]; then
    echo "denied: the policy needs delete on this repo, and in zot delete needs read" >&2
fi
if [ "$do_delete" -eq 0 ] && [ "$n_found" -gt 0 ]; then
    echo "nothing was changed; re-run with --delete to apply"
elif [ "$do_delete" -eq 1 ] && [ "$n_deleted" -gt 0 ]; then
    echo "blobs go with the registry's next garbage collection"
fi
[ "$n_failed" -eq 0 ]
