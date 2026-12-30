#!/usr/bin/env bash
set -euo pipefail
umask 022
export LC_ALL=C GIT_TERMINAL_PROMPT=0

usage() {
    printf '%s\n' 'Usage: scripts/build-packages.sh --target TARGET/SUBTARGET [options]' \
        'Example: scripts/build-packages.sh --target mediatek/filogic' \
        '' \
        'Optional build inputs (defaults: build-defaults.conf):' \
        '  --release VERSION    OpenWrt release' \
        '  --packages-sha SHA   Full commit in amnezia-vpn/amnezia-openwrt-packages' \
        '  --luci-sha SHA       Full commit in amnezia-vpn/amnezia-openwrt-luci' \
        '' \
        'Advanced (CI and debugging):' \
        '  --output-dir PATH    New directory (default: WORK_DIR/artifacts)' \
        '  --work-dir PATH      New directory (default: created under TMPDIR or /tmp)' \
        '  --sdk-archive FILE   Local SDK archive; still checked against official SHA-256' \
        '  --sdk-dir PATH       Clean, unpacked SDK; mutually exclusive with --sdk-archive' \
        '  --expected-kernel VERSION  Exact official kernel package version to require in the kmod APK' \
        '  --jobs N             Parallel make jobs, 1–99 (default: 4)' \
        '  --help               Show this help and exit' \
        'Parent directories for --output-dir and --work-dir must exist.'
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

start_phase() { phase_start=$SECONDS; printf '%s: starting\n' "$1"; }
finish_phase() { printf '%s: completed in %ss\n' "$1" "$((SECONDS - phase_start))"; }

if [[ ${1-} == --help && $# == 1 ]]; then
    usage
    exit 0
fi

sha_re='^[0-9a-f]{40}$'
release_re='^[0-9]+\.[0-9]+\.[0-9]+$'
kernel_re='^[0-9]+\.[0-9]+\.[0-9]+~[a-f0-9]{32}-r[0-9]+$'
mapfile -t defaults < "$(dirname -- "${BASH_SOURCE[0]}")/build-defaults.conf"
if (( ${#defaults[@]} != 3 )) || [[ ${defaults[0]} != release=* || ${defaults[1]} != packages_sha=* || ${defaults[2]} != luci_sha=* ]]; then
    die 'invalid build-defaults.conf (expected release, packages_sha, luci_sha in order)'
fi
release=${defaults[0]#*=} packages_sha=${defaults[1]#*=} luci_sha=${defaults[2]#*=}
[[ $release =~ $release_re && $packages_sha =~ $sha_re && $luci_sha =~ $sha_re ]] || die 'invalid default release or commit SHA'
target= work_dir= output_dir= sdk_archive= sdk_dir= expected_kernel= jobs=4
declare -A seen=()
while (( $# )); do
    case $1 in
        --release|--target|--packages-sha|--luci-sha|--work-dir|--output-dir|--sdk-archive|--sdk-dir|--expected-kernel|--jobs) ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
    [[ ! ${seen[$1]+set} ]] || die "duplicate argument: $1"
    [[ -n ${2-} && $2 != --* ]] || die "missing value for $1"
    seen[$1]=1
    case $1 in
        --release) release=$2 ;;
        --target) target=$2 ;;
        --packages-sha) packages_sha=$2 ;;
        --luci-sha) luci_sha=$2 ;;
        --work-dir) work_dir=$2 ;;
        --output-dir) output_dir=$2 ;;
        --sdk-archive) sdk_archive=$2 ;;
        --sdk-dir) sdk_dir=$2 ;;
        --expected-kernel) expected_kernel=$2 ;;
        --jobs) jobs=$2 ;;
    esac
    shift 2
done
[[ $release =~ $release_re ]] || die 'release must have the form X.Y.Z'
[[ $target =~ ^[a-z0-9][a-z0-9_-]*/[a-z0-9][a-z0-9_-]*$ ]] || die '--target must have the form TARGET/SUBTARGET'
[[ $packages_sha =~ $sha_re && $luci_sha =~ $sha_re ]] || die 'commit SHAs must be 40 lowercase hexadecimal digits'
[[ $jobs =~ ^[1-9][0-9]?$ ]] || die '--jobs must be between 1 and 99'
[[ -z $expected_kernel || $expected_kernel =~ $kernel_re ]] || die '--expected-kernel must have the form X.Y.Z~VERMAGIC-rN'
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'the official SDK requires a Linux x86_64 host'
[[ -z $sdk_dir || -z $sdk_archive ]] || die '--sdk-dir and --sdk-archive are mutually exclusive'
[[ -z $sdk_archive || -f $sdk_archive ]] || die "SDK archive not found: $sdk_archive"

start_phase 'SDK preparation'
if [[ -n $sdk_dir ]]; then
    [[ -d $sdk_dir ]] || die "SDK directory not found: $sdk_dir"
    sdk_dir=$(realpath -e -- "$sdk_dir")
    [[ $sdk_dir != *$'\n'* && $sdk_dir != *$'\r'* ]] || die 'SDK path must be a single line'
    for file in Makefile rules.mk feeds.conf.default include/version.mk; do
        [[ -f $sdk_dir/$file ]] || die "SDK directory is not ready: $sdk_dir (missing $file)"
    done
    for file in scripts/feeds staging_dir/host/bin/apk; do
        [[ -x $sdk_dir/$file && -f $sdk_dir/$file ]] || die "SDK directory is not ready: $sdk_dir (missing executable $file)"
    done
    # Copying a symlink to a writable directory (e.g. a shared dl cache)
    # would still let the build write outside the new SDK.
    for dir in build_dir dl package scripts scripts/config staging_dir staging_dir/host staging_dir/host/bin; do
        [[ ! -L $sdk_dir/$dir ]] || die "use a clean SDK directory: $sdk_dir ($dir is a symlink)"
    done
    for state in .config tmp bin feeds feeds.conf package/feeds; do
        [[ ! -e $sdk_dir/$state && ! -L $sdk_dir/$state ]] || die "use a clean SDK directory: $sdk_dir (found $state)"
    done
    # Fresh release SDKs have no top-level .config and ship sibling target.mk
    # files too. Use the release fallback and the prebuilt kernel from the SDK.
    grep -Fxq 'VERSION_NUMBER:=$(if $(VERSION_NUMBER),$(VERSION_NUMBER),'"$release"')' "$sdk_dir/include/version.mk" \
        || die "SDK directory does not declare OpenWrt $release: $sdk_dir"
    sdk_kernels=("$sdk_dir"/build_dir/target-*/linux-"${target/\//_}"/linux-*/Module.symvers)
    [[ ${#sdk_kernels[@]} == 1 && -s ${sdk_kernels[0]} ]] || die "SDK directory lacks the prebuilt kernel for $target: $sdk_dir"
    sdk_compilers=("$sdk_dir"/staging_dir/toolchain-*/bin/*-openwrt-linux-gcc)
    [[ ${#sdk_compilers[@]} == 1 && -x ${sdk_compilers[0]} ]] || die "SDK directory lacks a unique staged cross-compiler: $sdk_dir"
fi

# Never reuse or remove a caller-owned directory. Keep paths used by make simple.
work_dir=$(realpath -m -- "${work_dir:-${TMPDIR:-/tmp}/awg-build.XXXXXXXX}")
[[ $work_dir =~ ^/[a-zA-Z0-9_./-]+$ ]] || die 'work path must not contain whitespace or special characters'
if [[ -n $sdk_dir ]]; then
    [[ $work_dir != "$sdk_dir" && $work_dir != "$sdk_dir/"* ]] || die 'work directory must be outside --sdk-dir'
    if [[ -n $output_dir ]]; then
        output_path=$(realpath -m -- "$output_dir")
        [[ $output_path != "$sdk_dir" && $output_path != "$sdk_dir/"* ]] || die 'output directory must be outside --sdk-dir'
    fi
fi
if [[ ${seen[--work-dir]+set} ]]; then
    mkdir -- "$work_dir" || die 'work directory must be new, with an existing parent'
else
    work_dir=$(mktemp -d -- "$work_dir")
fi
output_dir=${output_dir:-$work_dir/artifacts}
mkdir -- "$output_dir" || die 'output directory must be new, with an existing parent'
output_dir=$(realpath -e -- "$output_dir")
printf 'OpenWrt %s %s\npackages: %s\nluci: %s\nWork: %s\nOutput: %s\n' "$release" "$target" "$packages_sha" "$luci_sha" "$work_dir" "$output_dir"

curl_https=(curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 20)
if [[ -n $sdk_dir ]]; then
    cp -a --reflink=auto --no-preserve=ownership -- "$sdk_dir" "$work_dir/sdk"
else
    sdk_url="https://downloads.openwrt.org/releases/$release/targets/$target"
    prefix="openwrt-sdk-$release-${target/\//-}_gcc-"
    "${curl_https[@]}" "$sdk_url/sha256sums" -o "$work_dir/sha256sums"
    sdk_entry=$(awk -v prefix="$prefix" '
        NF == 2 {
            name = $2
            sub(/^\*/, "", name)
            if (index(name, prefix) == 1 && substr(name, length(prefix) + 1) ~ /^[0-9][0-9.]*_musl(_eabi)?\.Linux-x86_64\.tar\.(zst|xz)$/) {
                count++
                if (length($1) == 64 && $1 ~ /^[0-9a-f]+$/) { hash = $1; filename = name }
            }
        }
        END { if (count != 1 || hash == "") exit 1; print hash, filename }
    ' "$work_dir/sha256sums") || die "expected one official SDK entry for $release $target"
    read -r sdk_hash sdk_name <<< "$sdk_entry"
    if [[ -n $sdk_archive ]]; then
        cp --reflink=auto -- "$sdk_archive" "$work_dir/$sdk_name"
    else
        "${curl_https[@]}" "$sdk_url/$sdk_name" -o "$work_dir/$sdk_name"
    fi
    (cd "$work_dir" && printf '%s  %s\n' "$sdk_hash" "$sdk_name" | sha256sum -c -) || die "SDK SHA-256 verification failed for $sdk_name"
    mkdir -- "$work_dir/sdk"
    tar --extract --file "$work_dir/$sdk_name" --strip-components=1 --no-same-owner --no-same-permissions -C "$work_dir/sdk"
fi
finish_phase 'SDK preparation'

start_phase 'Feed preparation'
mkdir -- "$work_dir/awg"

# Commit-addressed archives of the two fixed public origins. Extract only the
# requested subtrees; none of the fork's other feed packages enter the SDK.
fetch_subtrees() {
    local repo=$1 sha=$2 path
    shift 2
    local -a members=()
    for path; do members+=("$repo-$sha/$path"); done
    "${curl_https[@]}" "https://codeload.github.com/amnezia-vpn/$repo/tar.gz/$sha" -o "$work_dir/$repo.tar.gz"
    tar -xzf "$work_dir/$repo.tar.gz" --strip-components=1 --no-same-owner --no-same-permissions \
        -C "$work_dir/awg" -- "${members[@]}"
    for path; do [[ -f $work_dir/awg/$path/Makefile ]] || die "missing $repo@$sha:$path/Makefile"; done
}
fetch_subtrees amnezia-openwrt-packages "$packages_sha" kernel/kmod-amneziawg net/amneziawg-tools
fetch_subtrees amnezia-openwrt-luci "$luci_sha" protocols/luci-proto-amneziawg

cd "$work_dir/sdk"
declare -A feed_pins=() feed_dirs=()
while read -r kind first second third extra; do
    case $kind in ''|\#*) continue ;; src-git|src-git-full) ;; *) die "unexpected SDK feed type: $kind" ;; esac
    if [[ $first == --root=* ]]; then
        [[ $first =~ ^--root=[a-zA-Z0-9_./-]+$ && -z $extra ]] || die 'invalid SDK feed root'
        name=$second url=$third dir="feeds/${second}_root"
    else
        [[ -z $third && -z $extra ]] || die 'invalid SDK feed line'
        name=$first url=$second dir="feeds/$first"
    fi
    [[ $name =~ ^[a-zA-Z0-9_-]+$ && $name != awg ]] || die "invalid SDK feed name: $name"
    [[ ! ${feed_pins[$name]+set} ]] || die "duplicate SDK feed: $name"
    [[ $url =~ ^https://[^[:space:]^]+\^([0-9a-f]{40})$ ]] || die "SDK feed $name is not pinned to a full commit"
    feed_pins[$name]=${BASH_REMATCH[1]} feed_dirs[$name]=$dir
done < feeds.conf.default
[[ ${feed_dirs[base]-} == feeds/base_root && ${feed_dirs[luci]-} == feeds/luci ]] || die 'missing required SDK base or LuCI feed'
cp -- feeds.conf.default feeds.conf
./scripts/feeds update -a
for name in "${!feed_pins[@]}"; do
    head=$(git -C "${feed_dirs[$name]}" rev-parse HEAD)
    [[ $head == "${feed_pins[$name]}" ]] || die "SDK feed $name: expected ${feed_pins[$name]}, found $head"
    printf 'SDK feed %s: %s\n' "$name" "$head"
done
[[ -L feeds/base && $(realpath -e feeds/base) == "$PWD/feeds/base_root/package" ]] || die 'SDK base feed must point to the package subtree'
# The package uses `include ../../luci.mk`, so put the SDK-pinned LuCI rules at the temporary AWG feed root.
git -C feeds/luci show HEAD:luci.mk > "$work_dir/awg/luci.mk"
printf 'src-link awg %s/awg\n' "$work_dir" >> feeds.conf
./scripts/feeds update awg
packages=(kmod-amneziawg amneziawg-tools luci-proto-amneziawg)
expected=("${packages[@]}" luci-i18n-amneziawg-ru)
./scripts/feeds install -p awg "${packages[@]}"
for pkg in "${packages[@]}"; do
    resolved=$(realpath -e "package/feeds/awg/$pkg")
    [[ $resolved == "$work_dir/awg/"*/"$pkg" ]] || die "package $pkg was not installed from the AWG feed"
done
finish_phase 'Feed preparation'

start_phase 'Compile (including configuration)'
{
    printf '%s\n' '# CONFIG_ALL is not set' '# CONFIG_ALL_KMODS is not set' '# CONFIG_ALL_NONSHARED is not set' 'CONFIG_LUCI_LANG_ru=y'
    printf 'CONFIG_PACKAGE_%s=y\n' "${expected[@]}"
} > .config
make -j"$jobs" defconfig
for pkg in "${expected[@]}"; do
    grep -Fxq "CONFIG_PACKAGE_$pkg=y" .config || die "$pkg not selected after defconfig"
done
# The SDK's outer wrapper normally runs this before a build. It sets up the
# prerequisite stamps that are absent from a freshly unpacked SDK.
make prereq
# Hidden SDK kmods default to =m even when needed by an enabled package. Keep
# =y modules and their transitive kmod dependencies (including =m ones). For
# conditional dependencies, conservatively keep candidates enabled on this SDK.
# Clear only the other default =m symbols in the recursive make invocation.
overrides=$(awk '
    FNR == NR && /^CONFIG_PACKAGE_.*=[ym]$/ {
        split($0, parts, "="); name = substr(parts[1], 16)
        enabled[name] = parts[2]; if (parts[2] == "y") keep[name] = 1
    }
    FNR != NR && $1 == "Package:" { pkg = $2 }
    FNR != NR && $1 == "Depends:" {
        for (i = 2; i <= NF; i++) {
            dep = $i; sub(/^.*:/, "", dep); sub(/^\+/, "", dep)
            if (dep ~ /^kmod-/ && dep in enabled) deps[pkg, dep] = 1
        }
    }
    END {
        do {
            changed = 0
            for (edge in deps) {
                split(edge, ends, SUBSEP)
                if (keep[ends[1]] && !keep[ends[2]]) { keep[ends[2]] = 1; changed = 1 }
            }
        } while (changed)
        for (name in enabled)
            if (name ~ /^kmod-/ && enabled[name] == "m" && !keep[name]) print "CONFIG_PACKAGE_" name "="
    }
' .config tmp/.packageinfo)
deselect=()
if [[ -n $overrides ]]; then mapfile -t deselect <<< "$overrides"; fi
goals=()
for pkg in "${packages[@]}"; do goals+=("package/feeds/awg/$pkg/compile"); done
printf 'Suppressing %s SDK-default kmods (=m).\n' "${#deselect[@]}"
make -r -j"$jobs" V=s OPENWRT_BUILD=1 "${deselect[@]}" "${goals[@]}"
finish_phase 'Compile (including configuration)'

apk_tool=$PWD/staging_dir/host/bin/apk
apks=() package_versions=() kernel_abi=
for pkg in "${expected[@]}"; do
    mapfile -t matches < <(find bin -type f -name "$pkg-[0-9]*.apk" -size +0c)
    [[ ${#matches[@]} == 1 ]] || die "expected one nonempty $pkg APK, found ${#matches[@]}"
    apk=$PWD/${matches[0]}
    apks+=("$apk")
    "$apk_tool" --allow-untrusted verify "$apk"
    meta=$("$apk_tool" --allow-untrusted adbdump "$apk")
    grep -Fxq "  name: $pkg" <<< "$meta" || die "unexpected package name in $apk"
    version=$(awk '
        /^  version: [^[:space:]]+$/ { version = $2; count++ }
        END { if (count != 1) exit 1; print version }
    ' <<< "$meta") || die "expected one package version in $apk"
    package_versions+=("package_version.$pkg=$version")
    case $pkg in
        kmod-amneziawg) dep='kernel=[^[:space:]]+' ;;
        amneziawg-tools) dep='kmod-amneziawg' ;;
        luci-proto-amneziawg) dep='amneziawg-tools' ;;
        luci-i18n-amneziawg-ru) dep='luci-proto-amneziawg' ;;
    esac
    dependency=$(awk -v dep="$dep" -v pkg="$pkg" '
        /^  depends:/ { in_dep = 1; next }
        /^  [^ ]/ { in_dep = 0 }
        in_dep && $0 ~ ("^    - " dep "$") { dependency = $2; count++ }
        in_dep && $0 ~ /^    - kernel([=<>~!]|$)/ { kernel_count++ }
        END {
            if (count != 1 || (pkg == "kmod-amneziawg" && kernel_count != 1)) exit 1
            print dependency
        }
    ' <<< "$meta") || die "$pkg must have exactly one expected dependency: $dep"
    printf '%s\n' "$dependency"
    if [[ $pkg == kmod-amneziawg ]]; then
        kernel_abi=${dependency#kernel=}
        [[ -z $expected_kernel || $kernel_abi == "$expected_kernel" ]] \
            || die "$pkg kernel ABI mismatch: expected kernel=$expected_kernel, found $dependency"
    fi
    if [[ $target == x86/64 && $pkg == amneziawg-tools ]]; then
        mkdir -- "$work_dir/smoke"
        "$apk_tool" --allow-untrusted extract --no-chown --destination "$work_dir/smoke" "$apk"
        loaders=(staging_dir/toolchain-x86_64_*_musl/lib/ld-musl-x86_64.so.1)
        [[ ${#loaders[@]} == 1 && -x ${loaders[0]} ]] || die 'SDK musl loader not found for x86 smoke test'
        "${loaders[0]}" --library-path "${loaders[0]%/*}" "$work_dir/smoke/usr/bin/awg" --version
    fi
done

cp -- "${apks[@]}" "$output_dir/"
cd "$output_dir"
{
    printf 'release=%s\ntarget=%s\n' "$release" "$target"
    if [[ -n $sdk_dir ]]; then
        printf 'sdk_dir=%s\n' "$sdk_dir"
        if [[ -n ${OPENWRT_SDK_IMAGE:-} ]]; then printf 'sdk_image=%s\n' "$OPENWRT_SDK_IMAGE"; fi
    else
        printf 'sdk=%s\nsdk_sha256=%s\n' "$sdk_name" "$sdk_hash"
    fi
    printf 'packages_sha=%s\nluci_sha=%s\nkernel_abi=%s\n' "$packages_sha" "$luci_sha" "$kernel_abi"
    printf '%s\n' "${package_versions[@]}" ''
    sha256sum -- ./*.apk
} > manifest.txt
printf 'Validated APKs and manifest: %s\n' "$output_dir"
