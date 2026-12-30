#!/usr/bin/env bash
# Offline integration tests: real planner, curl fixtures, and a small source archive.
set -euo pipefail
trap 'printf "Test failed at %s:%s\n" "${0##*/}" "$LINENO" >&2' ERR

planner=$(dirname -- "$0")/plan-release-build.sh
fixtures=$(mktemp -d)
trap 'rm -rf -- "$fixtures"' EXIT
export FIXTURES=$fixtures
export RELEASE=25.12.6 KERNEL=6.12.112~aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-r1
export MANIFEST_MEDIA=application/vnd.docker.distribution.manifest.v2+json
export INDEX_MEDIA=application/vnd.oci.image.index.v1+json
mkdir -p "$fixtures/bin" "$fixtures/openwrt/scripts"

cat > "$fixtures/openwrt/scripts/dump-target-info.pl" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $1 == targets && -d tmp ]]
printf '%s\n' 'target.mk:281: CPU_TYPE "test" doesn'\''t correspond to a known type' >&2
case $MOCK_CASE in
    empty) exit 0 ;;
    invalid) printf 'invalid-target x86_64\n' ;;
    duplicate) printf 'x86/64 x86_64\nx86/64 x86_64\n' ;;
    collision) printf 'foo/bar-baz arch\nfoo-bar/baz arch\n' ;;
    oversized) for ((i=1; i<=257; i++)); do printf 'foo/sub%d arch\n' "$i"; done ;;
    *)
        printf 'malta/be64 mips64\nx86/64 x86_64\n'
        case $MOCK_CASE in
            three-targets) printf 'armsr/armv8 aarch64\n' ;;
            make-error) printf 'make[1]: *** [test] Error 2\n' >&2 ;;
            source-error) exit 2 ;;
        esac ;;
esac
EOF
chmod +x "$fixtures/openwrt/scripts/dump-target-info.pl"
tar -czf "$fixtures/source.tar.gz" -C "$fixtures" openwrt

digest() {
    local hash
    hash=$(sha256sum < "$1")
    printf 'sha256:%s\n' "${hash%% *}"
}
printf '{"os":"linux","architecture":"amd64"}' > "$fixtures/config"
printf '{"os":"linux","architecture":"arm64"}' > "$fixtures/wrong-config"
CONFIG=$(digest "$fixtures/config")
WRONG_CONFIG=$(digest "$fixtures/wrong-config")
export CONFIG WRONG_CONFIG
printf '{"schemaVersion":2,"config":{"digest":"%s"}}' "$CONFIG" > "$fixtures/manifest"
printf '{"schemaVersion":2,"config":{"digest":"%s"}}' "$WRONG_CONFIG" > "$fixtures/wrong-manifest"
MANIFEST=$(digest "$fixtures/manifest")
WRONG_MANIFEST=$(digest "$fixtures/wrong-manifest")
export MANIFEST WRONG_MANIFEST
entry='{"platform":{"os":"linux","architecture":"amd64"},"digest":"'"$MANIFEST"'"}'
printf '{"schemaVersion":2,"manifests":[{"platform":{"os":"linux","architecture":"arm64"}},%s]}' \
    "$entry" > "$fixtures/index"
printf '{"schemaVersion":2,"manifests":[%s,%s]}' "$entry" "$entry" > "$fixtures/ambiguous-index"
INDEX=$(digest "$fixtures/index")
AMBIGUOUS_INDEX=$(digest "$fixtures/ambiguous-index")
export INDEX AMBIGUOUS_INDEX

cat > "$fixtures/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -eu
: > "$FIXTURES/curl-called"
[[ $1 == -q ]]
out='' url='' media='' digest='' auth='' location=''
while (($#)); do
    case $1 in
        --output) out=$2; shift ;;
        --header) if [[ $2 == @* ]]; then auth=${2#@}; fi; shift ;;
        --proto|--proto-redir) [[ $2 == '=https' ]]; shift ;;
        --location) location=yes ;;
        --location-trusted) exit 2 ;;
        https://*) url=$1 ;;
    esac
    shift
done
case $url in
    https://ghcr.io/v2/openwrt/sdk/*) [[ $(< "$auth") == 'Authorization: Bearer test-token' ]] ;;
    *) [[ -z $auth ]] ;;
esac
case $url in
    https://ghcr.io/*|https://downloads.openwrt.org/*) : > "$FIXTURES/sdk-lookup-called" ;;
esac
case $url in
    "https://codeload.github.com/openwrt/openwrt/tar.gz/refs/tags/v$RELEASE") cp "$FIXTURES/source.tar.gz" "$out" ;;
    'https://ghcr.io/token?service=ghcr.io&scope=repository%3Aopenwrt%2Fsdk%3Apull') printf '{"token":"test-token"}' > "$out" ;;
    "https://downloads.openwrt.org/releases/$RELEASE/targets/x86/64/packages/index.json"|\
    "https://downloads.openwrt.org/releases/$RELEASE/targets/malta/be64/packages/index.json"|\
    "https://downloads.openwrt.org/releases/$RELEASE/targets/armsr/armv8/packages/index.json")
        if [[ $MOCK_CASE == bad-kernel && $url == */x86/64/* ]]; then printf '{"packages":{}}' > "$out"
        else printf '{"packages":{"kernel":"%s"}}' "$KERNEL" > "$out"; fi ;;
    "https://ghcr.io/v2/openwrt/sdk/manifests/malta-be64-$RELEASE")
        media=$INDEX_MEDIA digest=$INDEX fixture=index
        if [[ $MOCK_CASE == ambiguous-index ]]; then digest=$AMBIGUOUS_INDEX fixture=ambiguous-index; fi
        cp "$FIXTURES/$fixture" "$out" ;;
    "https://ghcr.io/v2/openwrt/sdk/manifests/x86-64-$RELEASE"|\
    "https://ghcr.io/v2/openwrt/sdk/manifests/armsr-armv8-$RELEASE"|\
    "https://ghcr.io/v2/openwrt/sdk/manifests/$MANIFEST")
        [[ -z $location ]]
        media=$MANIFEST_MEDIA digest=$MANIFEST fixture=manifest
        case $MOCK_CASE in
            missing-image) if [[ $url == */manifests/x86-64-* ]]; then printf '404\n'; exit 22; fi ;;
            bad-header) digest=$INDEX ;;
            wrong-platform|wrong-index-leaf) digest=$WRONG_MANIFEST fixture=wrong-manifest ;;
        esac
        cp "$FIXTURES/$fixture" "$out" ;;
    "https://ghcr.io/v2/openwrt/sdk/blobs/$CONFIG")
        [[ $location == yes ]]
        if [[ $MOCK_CASE == bad-blob ]]; then cp "$FIXTURES/wrong-config" "$out"
        else cp "$FIXTURES/config" "$out"; fi ;;
    "https://ghcr.io/v2/openwrt/sdk/blobs/$WRONG_CONFIG") cp "$FIXTURES/wrong-config" "$out" ;;
    *) printf '404\n'; exit 22 ;;
esac
printf '200\n%s\n%s' "$media" "$digest"
EOF
chmod +x "$fixtures/bin/curl"
export PATH="$fixtures/bin:$PATH"

expect_failure() {
    local scenario=$1 expected=$2
    shift 2
    if MOCK_CASE=$scenario "$planner" --release "$RELEASE" "$@" > "$fixtures/out" 2> "$fixtures/err"; then
        printf 'Expected failure: %s (%s)\n' "$scenario" "$*" >&2
        exit 1
    fi
    if [[ -s $fixtures/out || $(< "$fixtures/err") != *"$expected"* ]]; then
        printf 'Unexpected output: %s (%s), expected empty stdout and stderr containing %s\n' "$scenario" "$*" "$expected" >&2
        cat "$fixtures/out" "$fixtures/err" >&2
        exit 1
    fi
}

MOCK_CASE=ok "$planner" --release "$RELEASE" --target '' > "$fixtures/out"
[[ $(wc -l < "$fixtures/out") == 1 ]]
jq -e --arg release "$RELEASE" --arg kernel "$KERNEL" --arg digest "$MANIFEST" '
    .include == (["malta/be64", "x86/64"] | map(. as $target | sub("/"; "-") as $slug |
        {$release, $target, $kernel, artifact: "\($release)-\($slug)",
         sdk_image: "ghcr.io/openwrt/sdk:\($slug)-\($release)@\($digest)"}))' "$fixtures/out" > /dev/null
MOCK_CASE=ok "$planner" --target x86/64 --release "$RELEASE" | jq -e '[.include[].target] == ["x86/64"]' > /dev/null
MOCK_CASE=three-targets "$planner" --release "$RELEASE" |
    jq -e '[.include[].target] == ["malta/be64", "x86/64", "armsr/armv8"]' > /dev/null
MOCK_CASE=three-targets "$planner" --release "$RELEASE" --target $' \t\n' |
    jq -e '[.include[].target] == ["malta/be64", "x86/64", "armsr/armv8"]' > /dev/null
MOCK_CASE=three-targets "$planner" --release "$RELEASE" --target $' x86/64 ,\tmalta/be64\n' |
    jq -e '[.include[].target] == ["malta/be64", "x86/64"]' > /dev/null
MOCK_CASE=three-targets "$planner" --release "$RELEASE" --target 'x86/64,malta/be64, x86/64' |
    jq -e '[.include[].target] == ["malta/be64", "x86/64"]' > /dev/null
"$planner" --help > "$fixtures/out" 2> "$fixtures/err"
[[ ! -s $fixtures/out && $(< "$fixtures/err") == 'Usage: '* ]]

expect_failure ok 'exact TARGET/SUBTARGET' --target 'x86/*'
expect_failure ok 'not found' --target x86/6
rm -f "$fixtures/curl-called" "$fixtures/sdk-lookup-called"
for list in ',' ',x86/64' 'x86/64,' 'x86/64,,malta/be64' 'x86/64, ,malta/be64'; do
    expect_failure ok 'empty entry' --target "$list"
done
expect_failure ok 'exact TARGET/SUBTARGET' --target 'x86/64,malta/*'
if [[ -e $fixtures/curl-called ]]; then
    printf 'Malformed target list triggered a fetch\n' >&2
    exit 1
fi
expect_failure three-targets 'target x86/6 not found in OpenWrt target list' --target 'x86/64,x86/6'
if [[ -e $fixtures/sdk-lookup-called ]]; then
    printf 'Unknown target triggered an SDK lookup\n' >&2
    exit 1
fi
for version in 25.12.0 25.12.7 25.13.0 26.0.0 100.0.0; do
    RELEASE=$version MOCK_CASE=ok "$planner" --release "$version" --target x86/64 |
        jq -e --arg version "$version" '[.include[].release] == [$version]' > /dev/null
done

rm -f "$fixtures/curl-called"
for version in 24.10.6 25.11.99 25.2.0 SNAPSHOT 25.12.7-rc1 25.12.7-SNAPSHOT \
    ' 25.12.7' '25.12.7 ' 025.12.7 25.012.7 25.12.07; do
    expect_failure ok 'stable X.Y.Z version (25.12.0 or later' --release "$version"
    if [[ -e $fixtures/curl-called ]]; then
        printf 'Invalid release triggered a fetch: %q\n' "$version" >&2
        exit 1
    fi
done
expect_failure empty 'target list is empty'
expect_failure invalid 'invalid TARGET/SUBTARGET'
expect_failure duplicate 'duplicate target x86/64'
expect_failure collision 'colliding artifact name' --target foo/bar-baz
expect_failure oversized 'exceeds 256 entries'
expect_failure make-error 'make[1]: ***'
expect_failure source-error 'dump-target-info.pl targets failed'
expect_failure missing-image 'GHCR manifest x86-64-25.12.6: HTTP 404' --target x86/64
# Malta resolves, but the missing x86 image must prevent any matrix output.
expect_failure missing-image 'one or more target lookups failed' --target 'malta/be64,x86/64'
expect_failure bad-kernel 'invalid .packages.kernel' --target x86/64
expect_failure ambiguous-index 'expected one linux/amd64' --target malta/be64
expect_failure wrong-index-leaf "manifest $MANIFEST: digest mismatch" --target malta/be64
expect_failure wrong-platform 'config is not linux/amd64' --target x86/64
expect_failure bad-header 'manifest x86-64-25.12.6: digest mismatch' --target x86/64
expect_failure bad-blob 'config digest mismatch' --target x86/64
printf 'Release planner tests passed\n'
