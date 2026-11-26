#!/usr/bin/env bash
# Source in the installer child. Runtime paths are returned through
# CC_GATEWAY_BUN and CC_GATEWAY_NODE; downloads never run before verification.

cc_gateway_runtime_error() {
    printf 'cc-gateway: %s\n' "$*" >&2
    return 1
}

cc_gateway_require_tools() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || {
            cc_gateway_runtime_error "Required tool is missing: $tool. Install it and retry."
            return 1
        }
    done
}

cc_gateway_runtime_version_ok() {
    local kind=$1 version=$2
    [[ $version =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
    case $kind in
        bun) (( 10#${BASH_REMATCH[1]} > 1 || (10#${BASH_REMATCH[1]} == 1 && 10#${BASH_REMATCH[2]} >= 4) )) ;;
        node) (( 10#${BASH_REMATCH[1]} >= 24 )) ;;
        *) return 1 ;;
    esac
}

# GNU stat takes -c; BSD stat (macOS) takes -f, where %Lp is the permission bits in octal.
cc_gateway_stat() {
    local gnu_format=$1 bsd_format=$2 path=$3
    if stat -c '%u' -- / >/dev/null 2>&1; then
        stat -c "$gnu_format" -- "$path"
    else
        stat -f "$bsd_format" -- "$path"
    fi
}

cc_gateway_private_owned_path() {
    local path=$1 mode owner
    [[ ! -L $path && -O $path ]] || return 1
    owner=$(cc_gateway_stat '%u' '%u' "$path") || return 1
    mode=$(cc_gateway_stat '%a' '%Lp' "$path") || return 1
    [[ $owner == "$EUID" && $mode =~ ^[0-7]{3,4}$ ]] || return 1
    (( (8#$mode & 0022) == 0 ))
}

cc_gateway_runtime_digest() {
    local result
    if command -v sha256sum >/dev/null 2>&1; then
        result=$(sha256sum < "$1") || return 1
    else
        # Older macOS releases ship only the Perl shasum.
        result=$(shasum -a 256 < "$1") || return 1
    fi
    printf '%s\n' "${result%% *}"
}

# Lexically normalize an absolute path without resolving symlinks (GNU realpath -m -s).
cc_gateway_normalize_path() {
    local rest=$1 part out=''
    while [[ -n $rest ]]; do
        part=${rest%%/*}
        if [[ $rest == */* ]]; then rest=${rest#*/}; else rest=''; fi
        case $part in
            ''|.) ;;
            ..) out=${out%/*} ;;
            *) out=$out/$part ;;
        esac
    done
    printf '%s\n' "${out:-/}"
}

# Resolve symlinks in the existing part of a normalized absolute path and keep any
# missing tail as is (GNU realpath -m). BSD realpath has neither -m nor -s.
cc_gateway_resolve_missing_path() {
    local path=$1 suffix=''
    while [[ $path != / && ! -e $path ]]; do
        suffix=/${path##*/}$suffix
        path=${path%/*}
        [[ -n $path ]] || path=/
    done
    path=$(CDPATH='' builtin cd -P -- "$path" && builtin pwd -P) || return 1
    [[ $path != / ]] || path=''
    path=$path$suffix
    printf '%s\n' "${path:-/}"
}

cc_gateway_managed_runtime() (
    set -euo pipefail
    set +x
    umask 077
    local kind=$1 arch=$2 base=$3 os=${4:-linux} version archive_name archive_root url expected binary_relative os_label
    case $kind in
        bun) version=1.4.0 ;;
        node) version=24.21.0 ;;
        *) cc_gateway_runtime_error 'Unknown runtime.'; exit 1 ;;
    esac
    case "$kind:$os:$arch" in
        bun:linux:x64)
            archive_name=bun-linux-x64-baseline.zip
            expected=184fb4595f0d401a217cf7c78c1bc430ba83314dab7a8b94805babbf7fa7097f
            ;;
        bun:linux:arm64)
            archive_name=bun-linux-aarch64.zip
            expected=4b1a332ee861983eb93bcfe6f770fff94e3e31b2c388bdaea3c8ed35e58eed0e
            ;;
        bun:darwin:x64)
            archive_name=bun-darwin-x64-baseline.zip
            expected=da9b9f1b4ba766c6f299711f38dfaa98623e1ed9c40896aa53db803c52ec1fa0
            ;;
        bun:darwin:arm64)
            archive_name=bun-darwin-aarch64.zip
            expected=c669e97f6164e1c96e0701748db98dfa77492908cbd8394c7557134a735de381
            ;;
        node:linux:x64)
            archive_name=node-v${version}-linux-x64.tar.xz
            expected=fd8e59d5a511510f6a298afb548f18c7d2b1be404d8b4a27d94fbe49f56cb2d6
            ;;
        node:linux:arm64)
            archive_name=node-v${version}-linux-arm64.tar.xz
            expected=6ad1325edbdb5649c379b75a237147a666c95d4f9ae8d340fef2d1575d289ad2
            ;;
        # macOS has no xz command, so the gzip archives are used there.
        node:darwin:x64)
            archive_name=node-v${version}-darwin-x64.tar.gz
            expected=1462cb3b3046b815cf8ea436d3da450ec1a9f11dac7e5a46b0ada5305d7e8097
            ;;
        node:darwin:arm64)
            archive_name=node-v${version}-darwin-arm64.tar.gz
            expected=bed7eea5325e1108f32ce5228ddd6a5f0f08a499ee42aa7442aea583702f6057
            ;;
        *) cc_gateway_runtime_error 'Supported runtime architectures are x86_64 and aarch64.'; exit 1 ;;
    esac
    if [[ $os == darwin ]]; then os_label=macOS; else os_label=Linux; fi
    if [[ $kind == bun ]]; then
        archive_root=${archive_name%.zip}
        binary_relative=$archive_root/bun
        url=https://github.com/oven-sh/bun/releases/download/bun-v${version}/${archive_name}
    else
        archive_root=${archive_name%.tar.*}
        binary_relative=$archive_root/bin/node
        url=https://nodejs.org/dist/v${version}/${archive_name}
    fi

    if [[ $os == darwin ]] && ! command -v sha256sum >/dev/null 2>&1; then
        cc_gateway_require_tools mkdir stat shasum || exit 1
    else
        cc_gateway_require_tools mkdir stat sha256sum || exit 1
    fi
    if [[ ! -e $base && ! -L $base ]]; then
        mkdir -p -- "$base" || exit 1
    fi
    if [[ ! -d $base ]] || ! cc_gateway_private_owned_path "$base"; then
        cc_gateway_runtime_error 'The runtime directory must be owned by you, writable only by you, and not a symlink.'
        exit 1
    fi

    local target=$base/$kind-$version-$os-$arch binary marker archive_digest binary_digest actual_version
    binary=$target/bin/$kind
    if [[ -e $target || -L $target ]]; then
        for marker in "$target" "$target/bin" "$binary" "$target/.owner" "$target/archive.sha256" "$target/binary.sha256"; do
            if ! cc_gateway_private_owned_path "$marker"; then
                cc_gateway_runtime_error 'Existing managed runtime has unsafe ownership or permissions; it was left unchanged.'
                exit 1
            fi
        done
        if [[ ! -d $target || ! -d $target/bin || ! -f $binary || ! -x $binary || ! -f $target/.owner || ! -f $target/archive.sha256 || ! -f $target/binary.sha256 ]]; then
            cc_gateway_runtime_error 'Existing runtime is not a recognized managed installation; it was left unchanged.'
            exit 1
        fi
        if ! IFS= read -r marker < "$target/.owner" ||
            ! IFS= read -r archive_digest < "$target/archive.sha256" ||
            ! IFS= read -r binary_digest < "$target/binary.sha256"; then
            cc_gateway_runtime_error 'Managed runtime receipts are incomplete; it was left unchanged.'
            exit 1
        fi
        if [[ $marker != cc-gateway-runtime-v1 || $archive_digest != "$expected" || ! $binary_digest =~ ^[0-9a-f]{64}$ ]] ||
            [[ $(cc_gateway_runtime_digest "$binary") != "$binary_digest" ]]; then
            cc_gateway_runtime_error 'Managed runtime verification failed; it was left unchanged.'
            exit 1
        fi
        actual_version=$("$binary" --version 2>/dev/null) || {
            cc_gateway_runtime_error 'Managed runtime cannot execute on this system.'
            exit 1
        }
        if [[ ${actual_version#v} != "$version" ]]; then
            cc_gateway_runtime_error 'Managed runtime version does not match its pin; it was left unchanged.'
            exit 1
        fi
        printf '%s\n' "$binary"
        exit 0
    fi

    cc_gateway_require_tools curl mktemp chmod cp mv rm || exit 1
    if [[ $kind == bun ]]; then
        cc_gateway_require_tools unzip || exit 1
    elif [[ $os == darwin ]]; then
        cc_gateway_require_tools tar || exit 1
    else
        cc_gateway_require_tools tar xz || exit 1
    fi
    # Not local: Bash 3.2 (macOS) runs this subshell's EXIT trap after locals are gone.
    # The function body is already a subshell, so nothing leaks to the caller.
    download='' extraction='' staging=''
    trap '[[ -z $download ]] || rm -rf -- "$download"; [[ -z $extraction ]] || rm -rf -- "$extraction"; [[ -z $staging ]] || rm -rf -- "$staging"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    download=$(mktemp -d "$base/.download.XXXXXXXX") || exit 1
    extraction=$(mktemp -d "$base/.extract.XXXXXXXX") || exit 1
    staging=$(mktemp -d "$base/.stage.XXXXXXXX") || exit 1
    printf 'Downloading pinned %s %s for %s %s...\n' "$kind" "$version" "$os_label" "$arch" >&2
    curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 300 --output "$download/$archive_name" "$url" || exit 1
    if [[ $(cc_gateway_runtime_digest "$download/$archive_name") != "$expected" ]]; then
        cc_gateway_runtime_error 'Runtime archive SHA-256 verification failed.'
        exit 1
    fi
    if [[ $kind == bun ]]; then
        unzip -q "$download/$archive_name" "$binary_relative" -d "$extraction" || exit 1
    elif [[ $os == darwin ]]; then
        tar -x -z -f "$download/$archive_name" -C "$extraction" \
            --no-same-owner --no-same-permissions "$binary_relative" || exit 1
    else
        tar --extract --xz --file "$download/$archive_name" --directory "$extraction" \
            --no-same-owner --no-same-permissions -- "$binary_relative" || exit 1
    fi
    if [[ ! -f $extraction/$binary_relative || -L $extraction/$binary_relative ]]; then
        cc_gateway_runtime_error 'Runtime archive does not contain the expected regular executable.'
        exit 1
    fi
    mkdir -- "$staging/bin" || exit 1
    cp -- "$extraction/$binary_relative" "$staging/bin/$kind" || exit 1
    # BSD chmod (macOS) takes no -- after the mode; the path is absolute anyway.
    chmod 700 "$staging/bin/$kind" || exit 1
    actual_version=$("$staging/bin/$kind" --version 2>/dev/null) || {
        cc_gateway_runtime_error 'Pinned runtime cannot execute on this system.'
        exit 1
    }
    if [[ ${actual_version#v} != "$version" ]]; then
        cc_gateway_runtime_error 'Downloaded runtime version does not match its pin.'
        exit 1
    fi
    printf '%s\n' cc-gateway-runtime-v1 > "$staging/.owner" || exit 1
    printf '%s\n' "$expected" > "$staging/archive.sha256" || exit 1
    cc_gateway_runtime_digest "$staging/bin/$kind" > "$staging/binary.sha256" || exit 1
    if mv --version >/dev/null 2>&1; then
        mv -T --no-clobber -- "$staging" "$target" || exit 1
    else
        # BSD mv has no -T: a destination directory that appeared meanwhile would receive
        # the staging directory inside it. Detect that and let the trap remove it.
        mv -n -- "$staging" "$target" || exit 1
        if [[ -e $target/${staging##*/} || -L $target/${staging##*/} ]]; then
            staging=$target/${staging##*/}
            cc_gateway_runtime_error 'Runtime destination appeared during installation; it was left unchanged. Retry installation.'
            exit 1
        fi
    fi
    if [[ -d $staging ]]; then
        cc_gateway_runtime_error 'Runtime destination appeared during installation; it was left unchanged. Retry installation.'
        exit 1
    fi
    staging=''
    printf '%s\n' "$binary"
)

# The installer trusts the service's Node only when no other user can change its directories:
# each must be owned by you or root and not group/world-writable, unless root-owned and sticky.
# Homebrew's Cellar, for example, is writable by the admin group.
cc_gateway_trusted_directories() {
    local path=$1 owner mode
    while :; do
        [[ -d $path && ! -L $path ]] || return 1
        owner=$(cc_gateway_stat '%u' '%u' "$path") || return 1
        mode=$(cc_gateway_stat '%a' '%Mp%Lp' "$path") || return 1
        [[ $mode =~ ^[0-7]{3,4}$ && ($owner == "$EUID" || $owner == 0) ]] || return 1
        (( (8#$mode & 0022) == 0 || ($owner == 0 && (8#$mode & 01000) != 0) )) || return 1
        [[ $path != / ]] || return 0
        path=${path%/*}
        [[ -n $path ]] || path=/
    done
}

cc_gateway_select_runtime() {
    local kind=$1 arch=$2 base=$3 os=${4:-linux} candidate version
    candidate=$(type -P "$kind") || candidate=''
    if [[ -n $candidate ]]; then
        candidate=$(realpath -- "$candidate") || return 1
        case $candidate in
            "$base"/*) ;;
            *)
                if version=$("$candidate" --version 2>/dev/null) && cc_gateway_runtime_version_ok "$kind" "$version"; then
                    if [[ $kind != node ]] || cc_gateway_trusted_directories "${candidate%/*}"; then
                        printf '%s\n' "$candidate"
                        return 0
                    fi
                    printf '%s\n' 'Node on PATH is in a directory other users can modify; using the pinned Node instead.' >&2
                fi
                ;;
        esac
    fi
    cc_gateway_managed_runtime "$kind" "$arch" "$base" "$os"
}

cc_gateway_bootstrap_runtime() {
    local arch base os
    cc_gateway_require_tools uname realpath || return 1
    case $(uname -s) in
        Darwin) os=darwin ;;
        *) os=linux ;;
    esac
    case $(uname -m) in
        x86_64|amd64) arch=x64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) cc_gateway_runtime_error 'Supported runtime architectures are x86_64 and aarch64.'; return 1 ;;
    esac
    base=${XDG_DATA_HOME:-$HOME/.local/share}/cc-gateway/runtime
    [[ $base == /* ]] || { cc_gateway_runtime_error 'HOME and XDG_DATA_HOME must resolve to absolute paths.'; return 1; }
    if realpath -m -s -- / >/dev/null 2>&1; then
        base=$(realpath -m -s -- "$base") || return 1
        [[ ! -L $base ]] || { cc_gateway_runtime_error 'The runtime directory must not be a symlink.'; return 1; }
        base=$(realpath -m -- "$base") || return 1
    else
        base=$(cc_gateway_normalize_path "$base") || return 1
        [[ ! -L $base ]] || { cc_gateway_runtime_error 'The runtime directory must not be a symlink.'; return 1; }
        base=$(cc_gateway_resolve_missing_path "$base") || return 1
    fi
    CC_GATEWAY_BUN=$(cc_gateway_select_runtime bun "$arch" "$base" "$os") || return 1
    CC_GATEWAY_NODE=$(cc_gateway_select_runtime node "$arch" "$base" "$os") || return 1
}
