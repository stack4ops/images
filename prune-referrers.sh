#!/usr/bin/env bash
# Delete every referrer of every image in one repository: signatures,
# attestations, SBOMs. Leaves the images themselves alone.
#
# The OCI referrers API is read-only, so there is no "delete referrer"
# call. A referrer is an ordinary manifest that names a subject, and
# deleting it means DELETE /v2/<repo>/manifests/<its own digest>. The
# referrers API is only how they are found.
#
# Dry run unless --delete is given.
#
# Three things worth knowing before using it:
#
#   * Referrers hang off the digest they describe. For a multi-arch
#     image that means the index carries the signature while each child
#     manifest carries its own SBOM and attestation, so this descends
#     into an index rather than only looking at the tag.
#
#   * Referrers can themselves have referrers. This walks the chain and
#     deletes depth first, so nothing is left pointing at something
#     already gone.
#
#   * Untagged manifests are invisible here. A rebuild that changed an
#     index moves the tag and leaves the old index behind with its
#     signatures still attached, and no tag listing will show it. That
#     is what a registry retention policy is for; this script cannot
#     reach them.
#
# Needs curl and jq, and a zot policy that grants delete on the repo.
# In zot, delete requires read.

set -euo pipefail

# ---------------------------------------------------------------------
# Defaults. Edit these so the everyday call is just
#
#     ./prune-referrers.sh --repo stack4ops/images/zot
#
# A flag beats the environment, the environment beats these.
# ---------------------------------------------------------------------
DEFAULT_REGISTRY="registry.stack4ops.com"
# A path, never a password. Missing is fine: the run is then anonymous,
# which is enough to look and not enough to delete.
DEFAULT_CREDS="$HOME/.config/argunix/registry-creds"
# ---------------------------------------------------------------------

registry=""
repo=""
creds_file=""
creds_explicit=0
do_delete=0
include_sig_tags=1

usage() {
    cat >&2 <<EOF
usage: $(basename "$0") --repo PATH [options]

  --repo PATH         repository path, e.g. stack4ops/images/zot
  --registry HOST     registry host; default $DEFAULT_REGISTRY
                      or \$ARGUNIX_REGISTRY
  --creds FILE        file containing one line, user:password; default
                      $DEFAULT_CREDS or \$ARGUNIX_REGISTRY_CREDS.
                      Missing default means an anonymous run.
  --delete            actually delete; without it, only report
  --keep-sig-tags     do not delete leftover sha256-<hex> tags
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
        --repo) repo="${2:?}"; shift 2 ;;
        --creds) creds_file="${2:?}"; creds_explicit=1; shift 2 ;;
        --delete) do_delete=1; shift ;;
        --keep-sig-tags) include_sig_tags=0; shift ;;
        --plain-http) scheme="http"; shift ;;
        -h|--help) usage ;;
        *) echo "unknown argument: $1" >&2; usage ;;
    esac
done

registry="${registry:-${ARGUNIX_REGISTRY:-$DEFAULT_REGISTRY}}"
if [ -z "$creds_file" ]; then
    creds_file="${ARGUNIX_REGISTRY_CREDS:-$DEFAULT_CREDS}"
fi

[ -n "$repo" ] || { echo "--repo is required" >&2; usage; }
[ -n "$registry" ] || { echo "no registry: set one in the script or pass --registry" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

base="$scheme://$registry/v2/$repo"

# curl config file rather than -u: an argument would show up in ps for
# every process on the box.
curl_cfg=""
# The `return 0` is load-bearing: a trap whose last command fails sets
# the script's exit status, so without it a run with no credentials
# would always report failure.
cleanup() {
    [ -n "$curl_cfg" ] && rm -f "$curl_cfg"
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

# Timeouts are not optional here. Without them a registry that accepts
# the connection and then says nothing leaves the script sitting silent,
# which looks exactly like a script that exited without output.
# No --retry: it makes curl write %{http_code} once per attempt, so the
# status this script reads would come back as 000000 rather than 000.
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

# Digests this script must never delete: the images themselves.
declare -A protected=()
# Digests already walked. A well-behaved registry cannot produce a
# cycle, but one referrer can legitimately be the referrer of two
# subjects, and a broken registry that answers every digest with the
# same referrer would otherwise spin forever.
declare -A seen=()

resolve_tag() {
    # Digest a tag points at, from the registry's own header rather than
    # by hashing the body, so it matches what the registry will accept
    # in a URL.
    local tag="$1"
    # `-I`, never `-X HEAD`. The latter only changes the method word
    # while curl goes on expecting a body, and a registry answering a
    # HEAD sends Content-Length of the manifest it would have sent with
    # no body behind it -- so curl waits for bytes that never arrive,
    # once per tag, until the timeout.
    req -D - -o /dev/null -I -H "Accept: $MANIFEST_ACCEPT" \
        "$base/manifests/$tag" 2>/dev/null |
        tr -d '\r' |
        awk 'tolower($1) == "docker-content-digest:" { print $2 }' |
        tail -n1
}

get_manifest() {
    req -H "Accept: $MANIFEST_ACCEPT" "$base/manifests/$1"
}

list_referrers() {
    # An empty or absent referrers response is normal, not an error.
    req -H 'Accept: application/vnd.oci.image.index.v1+json' \
        "$base/referrers/$1" 2>/dev/null |
        jq -r '.manifests // [] | .[] | "\(.digest)\t\(.artifactType // "-")"' 2>/dev/null ||
        true
}

delete_manifest() {
    local digest="$1" what="$2" code
    if [ "${protected[$digest]+set}" = set ]; then
        echo "    REFUSING to delete $digest: that is an image, not a referrer" >&2
        return 0
    fi
    n_found=$((n_found + 1))
    if [ "$do_delete" -eq 0 ]; then
        echo "    would delete $digest  ($what)"
        return 0
    fi
    code="$(req -o /dev/null -w '%{http_code}' -X DELETE "$base/manifests/$digest" || true)"
    code="${code:-000}"
    case "$code" in
        200|202|204)
            echo "    deleted $digest  ($what)"
            n_deleted=$((n_deleted + 1))
            ;;
        404)
            # Already gone, usually because two subjects shared it.
            echo "    gone    $digest  ($what)"
            ;;
        401|403)
            echo "    DENIED  $digest  ($what) -- the policy needs delete, and in zot delete needs read" >&2
            n_failed=$((n_failed + 1))
            ;;
        405)
            echo "    REFUSED $digest  ($what) -- the registry has deletion disabled" >&2
            n_failed=$((n_failed + 1))
            ;;
        *)
            echo "    FAILED  $digest  ($what) -- HTTP $code" >&2
            n_failed=$((n_failed + 1))
            ;;
    esac
}

# Depth first: a referrer's own referrers go before it, so the registry
# never holds a manifest whose subject has just been removed.
prune_referrers_of() {
    local subject="$1" indent="$2" digest artifact
    if [ "${seen[$subject]+set}" = set ]; then
        return 0
    fi
    seen["$subject"]=1
    while IFS=$'\t' read -r digest artifact; do
        [ -n "$digest" ] || continue
        if [ "${seen[$digest]+set}" = set ]; then
            echo "${indent}referrer $digest  ($artifact) -- already handled"
            continue
        fi
        echo "${indent}referrer $digest  ($artifact)"
        prune_referrers_of "$digest" "$indent  "
        delete_manifest "$digest" "$artifact"
    done < <(list_referrers "$subject")
}

echo "repository: $base"
if [ -n "$curl_cfg" ]; then
    echo "auth:       $creds_file"
else
    echo "auth:       anonymous (deleting will need credentials)"
fi
if [ "$do_delete" -eq 0 ]; then
    echo "mode:       DRY RUN (add --delete to apply)"
else
    echo "mode:       DELETING"
fi
echo

# Status and body separately, because `set -euo pipefail` would
# otherwise kill the script at this assignment without a word, and
# "nothing happened" is the least useful thing a script can tell you.
echo "listing tags..." >&2
tags_body="$(mktemp)"
trap 'rm -f "$tags_body"; cleanup' EXIT
tags_code="$(req -o "$tags_body" -w '%{http_code}' "$base/tags/list?n=1000" || true)"
tags_code="${tags_code:-000}"

case "$tags_code" in
    2??) ;;
    000)
        echo "could not reach $registry" >&2
        exit 1
        ;;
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
        echo "no such repository: $repo (HTTP 404)" >&2
        echo "The path is the one after the host, e.g. stack4ops/images/zot." >&2
        exit 1
        ;;
    *)
        echo "listing tags failed with HTTP $tags_code" >&2
        head -c 400 "$tags_body" >&2
        echo >&2
        exit 1
        ;;
esac

if ! tags="$(jq -r '.tags // [] | .[]' < "$tags_body" 2>/dev/null | sort)"; then
    echo "the tag listing was not JSON argunix understands:" >&2
    head -c 400 "$tags_body" >&2
    echo >&2
    exit 1
fi

if [ -z "$tags" ]; then
    echo "the repository exists but has no tags" >&2
    exit 1
fi

# First pass: every image digest, so the deleting pass can refuse to
# touch one. A tag and its arch children are images; only what the
# referrers API reports is a referrer.
subjects=()
while read -r tag; do
    [ -n "$tag" ] || continue
    case "$tag" in
        sha256-*) continue ;;  # a cosign fallback tag, handled below
    esac
    printf '  %s\r' "resolving $tag" >&2
    digest="$(resolve_tag "$tag")"
    if [ -z "$digest" ]; then
        echo "warning: could not resolve tag $tag" >&2
        continue
    fi
    protected["$digest"]=1
    subjects+=("$digest")
    children="$(get_manifest "$digest" | jq -r '.manifests // [] | .[].digest' 2>/dev/null || true)"
    while read -r child; do
        [ -n "$child" ] || continue
        protected["$child"]=1
        subjects+=("$child")
    done <<< "$children"
done <<< "$tags"

printf '\033[2K\r' >&2

# A digest can carry several tags, and an index child can repeat.
mapfile -t subjects < <(printf '%s\n' "${subjects[@]}" | sort -u)

echo "images found: ${#subjects[@]} (tags and index children)"
echo

for subject in "${subjects[@]}"; do
    echo "subject $subject"
    prune_referrers_of "$subject" "  "
done

# cosign writes a sha256-<hex> tag when a registry has no referrers
# support, and such a tag can survive a registry gaining it. Deleting
# the tag is enough; its manifest goes with it.
if [ "$include_sig_tags" -eq 1 ]; then
    while read -r tag; do
        case "$tag" in
            sha256-*) ;;
            *) continue ;;
        esac
        echo "fallback tag $tag"
        n_found=$((n_found + 1))
        if [ "$do_delete" -eq 0 ]; then
            echo "    would delete tag $tag"
            continue
        fi
        code="$(req -o /dev/null -w '%{http_code}' -X DELETE "$base/manifests/$tag" || true)"
        code="${code:-000}"
        case "$code" in
            200|202|204) echo "    deleted tag $tag"; n_deleted=$((n_deleted + 1)) ;;
            404) echo "    gone    tag $tag" ;;
            *) echo "    FAILED  tag $tag -- HTTP $code" >&2; n_failed=$((n_failed + 1)) ;;
        esac
    done <<< "$tags"
fi

echo
echo "found $n_found referrer(s), deleted $n_deleted, failed $n_failed"
if [ "$do_delete" -eq 0 ] && [ "$n_found" -gt 0 ]; then
    echo "nothing was changed; re-run with --delete to apply"
fi
[ "$n_failed" -eq 0 ]
