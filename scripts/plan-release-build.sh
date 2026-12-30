#!/usr/bin/env bash
# Print a GitHub Actions include matrix for one official OpenWrt release.
set -euo pipefail
export LC_ALL=C
umask 077

minimum_release=25.12.0

usage() {
    printf 'Usage: %s --release X.Y.Z [--target TARGET/SUBTARGET[,TARGET/SUBTARGET...]]\n' "${0##*/}"
    printf '  --release must be a stable OpenWrt release (%s or later)\n' "$minimum_release"
    printf '  --target accepts comma-separated exact targets (for example x86/64,malta/be64); omit or leave blank for all\n'
}

die() {
    printf 'Release planning failed%s: %s\n' "${context:+ ($context)}" "$*" >&2
    exit 1
}

context=''
release='' filter=''
while (($#)); do
    case $1 in
        --release) (($# >= 2)) || die '--release needs a value'; release=$2; shift 2 ;;
        --target)  (($# >= 2)) || die '--target needs a value'; filter=$2; shift 2 ;;
        -h|--help) usage >&2; exit 0 ;;
        *) die 'unknown argument (see --help)' ;;
    esac
done
component='[a-z0-9][a-z0-9_-]*'
target_pattern="^$component/$component$"
number='(0|[1-9][0-9]*)'
release_pattern="^$number\.$number\.$number$"
# Version sort compares numeric components without Bash integer conversion.
if [[ ! $release =~ $release_pattern ]] || ! printf '%s\n' "$minimum_release" "$release" | sort -V -C; then
    die "--release must be a stable X.Y.Z version ($minimum_release or later, no leading zeros)"
fi
context=$release

# Split explicitly so empty entries, including a trailing comma, are rejected.
declare -A requested_targets=()
if [[ ! $filter =~ ^[[:space:]]*$ ]]; then
    while :; do
        target=${filter%%,*}
        target=${target#"${target%%[![:space:]]*}"}
        target=${target%"${target##*[![:space:]]}"}
        [[ -n $target ]] || die 'target list contains an empty entry'
        [[ $target =~ $target_pattern ]] || die 'target list entries must be exact TARGET/SUBTARGET values'
        requested_targets[$target]=1
        [[ $filter == *,* ]] || break
        filter=${filter#*,}
    done
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

downloads='https://downloads.openwrt.org'
registry='https://ghcr.io'
repository="$registry/v2/openwrt/sdk"
oci_index='application/vnd.oci.image.index.v1+json'
docker_index='application/vnd.docker.distribution.manifest.list.v2+json'
oci_manifest='application/vnd.oci.image.manifest.v1+json'
docker_manifest='application/vnd.docker.distribution.manifest.v2+json'
accept="$oci_index, $docker_index, $oci_manifest, $docker_manifest"
digest_pattern='\Asha256:[a-f0-9]{64}\z'

# Keep curl diagnostics free of URLs (blob redirects may have signed query strings).
# The only authenticated request that follows redirects is the config blob. Curl
# drops Authorization on cross-origin redirects unless --location-trusted is used.
fetch() {
    local service=$1 url=$2 output=$3 response rc=0
    local -a metadata
    shift 3
    response=$(curl -q --fail --silent --proto '=https' --proto-redir '=https' \
        --max-redirs 3 --connect-timeout 5 --max-time 10 --retry 2 --retry-max-time 15 \
        --max-filesize 2097152 "$@" --output "$output" \
        --write-out $'%{http_code}\n%{content_type}\n%header{docker-content-digest}' "$url") || rc=$?
    mapfile -t metadata <<< "$response"
    if ((rc != 0)) || [[ ${metadata[0]} != 200 ]]; then
        die "$service: HTTP ${metadata[0]:-000} (curl exit $rc)"
    fi
    response_media=${metadata[1]-}
    response_digest=${metadata[2]-}
}

# Require exactly one JSON value. Report bad documents via the calling service.
json() {
    local file=$1 filter=$2
    shift 2
    jq -ers "$@" "select(length == 1) | .[0] | $filter" "$file" 2>/dev/null
}

file_digest() {
    local hash
    hash=$(sha256sum < "$1") || return 1
    printf 'sha256:%s\n' "${hash%% *}"
}

fetch 'GitHub codeload source archive' \
    "https://codeload.github.com/openwrt/openwrt/tar.gz/refs/tags/v$release" "$work/source.tar.gz" \
    --location --max-time 25 --retry-max-time 35 --max-filesize 67108864
mkdir "$work/source"
tar -xzf "$work/source.tar.gz" --strip-components=1 -C "$work/source" \
    || die 'GitHub codeload: could not extract OpenWrt source'
mkdir -p "$work/source/tmp"
# As in OpenWrt Buildbot, run the stock script from the source root with tmp present.
if ! (cd "$work/source" && timeout --kill-after=5s 60s ./scripts/dump-target-info.pl targets) \
    > "$work/targets" 2> "$work/targets.err"; then
    cat "$work/targets.err" >&2
    die 'OpenWrt dump-target-info.pl targets failed or timed out'
fi
# The upstream Perl script does not propagate every child make exit status.
# Preserve other diagnostics, but omit known harmless CPU_TYPE warning noise.
while IFS= read -r line || [[ -n $line ]]; do
    case $line in
        *': *** '*) die "OpenWrt dump-target-info.pl: $line" ;;
        *'CPU_TYPE '*"doesn't correspond to a known type") ;;
        *) printf '%s\n' "$line" >&2 ;;
    esac
done < "$work/targets.err"

declare -A seen_targets=() seen_artifacts=()
targets=()
while read -r target _ || [[ -n $target ]]; do
    [[ $target =~ $target_pattern ]] || die 'OpenWrt target list has an invalid TARGET/SUBTARGET'
    artifact="$release-${target/\//-}"
    [[ ! ${seen_targets[$target]+yes} ]] || die "OpenWrt target list has duplicate target $target"
    [[ ! ${seen_artifacts[$artifact]+yes} ]] || die "OpenWrt target list has colliding artifact name $artifact"
    seen_targets[$target]=1
    seen_artifacts[$artifact]=1
    ((${#seen_targets[@]} <= 256)) || die 'OpenWrt target list exceeds 256 entries'
    if ((${#requested_targets[@]} == 0)) || [[ ${requested_targets[$target]+yes} ]]; then
        targets+=("$target")
    fi
done < "$work/targets"
((${#seen_targets[@]} > 0)) || die 'OpenWrt target list is empty'
for target in "${!requested_targets[@]}"; do
    [[ ${seen_targets[$target]+yes} ]] || die "target $target not found in OpenWrt target list"
done

fetch 'GHCR anonymous pull token' "$registry/token?service=ghcr.io&scope=repository%3Aopenwrt%2Fsdk%3Apull" "$work/token"
token=$(json "$work/token" '.token | strings | select(test("\\A[A-Za-z0-9._~+/-]+=*\\z"))') \
    || die 'GHCR did not return a usable anonymous pull token'
printf 'Authorization: Bearer %s\n' "$token" > "$work/auth"

fetch_manifest() {
    local ref=$1 body=$2 actual_digest
    fetch "GHCR manifest $ref" "$repository/manifests/$ref" "$body" \
        --header "@$work/auth" --header "Accept: $accept"
    actual_digest=$(file_digest "$body") || die "GHCR manifest $ref: could not hash response"
    if [[ $response_digest != "$actual_digest" || ( $ref == sha256:* && $ref != "$actual_digest" ) ]]; then
        die "GHCR manifest $ref: digest mismatch"
    fi
    response_media=${response_media%%;*}
    response_media=${response_media,,}
    json "$body" 'objects | .schemaVersion == 2 and (.mediaType == $media or (has("mediaType") | not))' \
        --arg media "$response_media" > /dev/null || die "GHCR manifest $ref: unexpected schema or media type"
}

plan_row() {
    local target=$1 slug tag body kernel platform_digest config_digest actual_digest image_digest
    local response_media response_digest
    context="$release $target"
    slug=${target/\//-}
    tag="$slug-$release"
    body="$work/body-$slug"

    fetch 'OpenWrt downloads package index' "$downloads/releases/$release/targets/$target/packages/index.json" "$body" --location
    kernel=$(json "$body" '.packages.kernel | strings | select(test("\\A[0-9]+\\.[0-9]+\\.[0-9]+~[a-f0-9]{32}-r[0-9]+\\z"))') \
        || die 'OpenWrt downloads package index: missing or invalid .packages.kernel'

    fetch_manifest "$tag" "$body"
    if [[ $response_media == "$oci_index" || $response_media == "$docker_index" ]]; then
        platform_digest=$(json "$body" '
            .manifests | arrays
            | map(objects | select(.platform | objects | .os == "linux" and .architecture == "amd64"))
            | select(length == 1) | .[0].digest | strings | select(test($pattern))' --arg pattern "$digest_pattern") \
            || die "GHCR index $tag: expected one linux/amd64 manifest with a valid digest"
        fetch_manifest "$platform_digest" "$body"
    fi
    [[ $response_media == "$oci_manifest" || $response_media == "$docker_manifest" ]] \
        || die "GHCR image $tag: unexpected image manifest type"
    image_digest=$response_digest
    config_digest=$(json "$body" '.config.digest | strings | select(test($pattern))' --arg pattern "$digest_pattern") \
        || die "GHCR image $tag: missing or invalid config digest"
    fetch "GHCR image $tag config" "$repository/blobs/$config_digest" "$body" --header "@$work/auth" --location
    actual_digest=$(file_digest "$body") || die "GHCR image $tag: could not hash config"
    [[ $actual_digest == "$config_digest" ]] || die "GHCR image $tag: config digest mismatch"
    json "$body" 'objects | .os == "linux" and .architecture == "amd64"' > /dev/null \
        || die "GHCR image $tag: config is not linux/amd64"

    jq -cn --arg release "$release" --arg target "$target" --arg kernel "$kernel" \
        --arg sdk_image "ghcr.io/openwrt/sdk:$tag@$image_digest" --arg artifact "$release-$slug" \
        '{$release, $target, $kernel, $sdk_image, $artifact}'
}

# Bounded batches; keep successful rows private until every lookup has passed.
wait_batch() {
    local pid failed=0
    for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
    ((failed == 0)) || die 'one or more target lookups failed'
    pids=()
}

pids=() rows=()
for target in "${targets[@]}"; do
    row="$work/row-${target/\//-}.json"
    rows+=("$row")
    plan_row "$target" > "$row" &
    pids+=("$!")
    if ((${#pids[@]} == 12)); then wait_batch; fi
done
wait_batch
jq -cs '{include: .}' "${rows[@]}"
printf 'OpenWrt %s: planned %s target(s)\n' "$release" "${#rows[@]}" >&2
