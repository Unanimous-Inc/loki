#!/bin/sh
# Install loki from its rolling GitHub release. One script for every machine a
# release carries: Linux x86-64, macOS Apple silicon and macOS Intel.
#
#   curl -fsSL https://loki.artificialx.dev/install.sh | sh
#   ./install.sh --version 0.1.0     # check the release version before installing
#   ./install.sh --prefix "$HOME/opt" # somewhere other than /usr/local or ~/.local
#   ./install.sh --dry-run            # say what would happen, write nothing
#
# This file is the one installer: the site's /install.sh serves these same bytes,
# every GitHub release attaches this same file, and install-macos.command (the
# double-click wrapper for a Mac) downloads and runs it without any install
# logic of its own.
#
# The archive is checked against the release's own SHA256SUMS and refused when
# the hash does not match, so a proxy that hands back a different file does not
# get a binary installed from it.
#
# An installed tree is `lib/loki/loki` with a launcher in `bin/loki`. loki is a
# standalone binary: it reads LOKI_HOME or HOME for its store and its Tandem
# toolchain, and finds nothing relative to itself.

set -eu

repo=Unanimous-Inc/loki
version=""
prefix=""
dry_run=0

die() {
    printf 'loki-install: %s\n' "$*" >&2
    exit 1
}

say() {
    printf '%s\n' "$*"
}

usage() {
    cat <<'EOF'
Usage: install.sh [options]

Installs the loki binary for this machine from its rolling GitHub release.

Options
  --version <v>   require the rolling release to be version <v>, like 0.1.0
  --prefix <dir>  an absolute directory to install under (default: /usr/local when
                  it is writable, else ~/.local); the launcher goes in <dir>/bin
  --dry-run       print the version, the archive and the destination, write nothing
  -h, --help      show this message

Supported: Linux x86-64, macOS on Apple silicon and macOS on Intel. This one
script reads uname and picks the archive for the machine; there is no build for
anything else, and it says so rather than guessing.

loki is rolling release: there is one release, tagged latest, replaced on every
push to main. There is no older version to install; --version only checks that
the release you are about to install is the one you expect.
EOF
}

while [ $# -gt 0 ]; do
    case $1 in
        --version)
            [ $# -ge 2 ] || die "--version needs a release name, like --version 0.1.0"
            version=$2
            shift 2
            ;;
        --version=*)
            version=${1#*=}
            shift
            ;;
        --prefix)
            [ $# -ge 2 ] || die "--prefix needs a directory"
            prefix=$2
            shift 2
            ;;
        --prefix=*)
            prefix=${1#*=}
            shift
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument '$1' (see --help)"
            ;;
    esac
done

[ -n "${HOME:-}" ] || die "HOME is not set; run this as the user who will use loki"

# --- the machine this is ----------------------------------------------------
os=$(uname -s)
arch=$(uname -m)
case "$os/$arch" in
    Linux/x86_64 | Linux/amd64) target=linux-x86_64 ;;
    Darwin/arm64 | Darwin/aarch64) target=macos-arm64 ;;
    Darwin/x86_64) target=macos-x86_64 ;;
    *)
        die "there is no loki build for $os $arch: the releases carry Linux x86-64, macOS Apple silicon and macOS Intel builds, and nothing else."
        ;;
esac

# --- fetching ---------------------------------------------------------------
have_curl=0
command -v curl >/dev/null 2>&1 && have_curl=1
if [ "$have_curl" -eq 0 ]; then
    command -v wget >/dev/null 2>&1 || die "this needs curl or wget to download the release"
fi

site=${LOKI_INSTALL_SITE:-https://github.com/$repo}
site=${site%/}
base="$site/releases/download/latest"

# fetch URL: print the response body on stdout.
fetch() {
    if [ "$have_curl" -eq 1 ]; then
        curl -fsSL --connect-timeout 20 --retry 2 --retry-delay 1 "$1"
    else
        wget -qO- --tries=2 --timeout=20 "$1"
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | cut -d' ' -f1
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | sed 's/.*[= ]\([0-9a-f]\{64\}\)$/\1/'
    elif command -v sha256 >/dev/null 2>&1; then
        sha256 -q "$1"
    else
        die "no sha256 tool here (sha256sum, shasum, openssl or sha256); cannot verify the archive, so nothing is installed"
    fi
}

if [ -z "$version" ]; then
    version=$(fetch "$base/VERSION" 2>/dev/null | tr -d ' \t\r\n') || version=""
    version=${version#v}
    case "$version" in
        [0-9]*.[0-9]*.[0-9]*) ;;
        *) die "cannot ask the release site which version is latest; name one with --version <v>" ;;
    esac
else
    version=${version#v}
fi

asset="loki-$version-$target.tar.gz"

# --- where it goes ----------------------------------------------------------
if [ -z "$prefix" ]; then
    if [ -w /usr/local/bin ] 2>/dev/null && [ -w /usr/local/lib ] 2>/dev/null; then
        prefix=/usr/local
    else
        prefix=$HOME/.local
    fi
fi
case "$prefix" in
    /?*) ;;
    *) die "--prefix needs an absolute path, not '$prefix'" ;;
esac
lib=$prefix/lib/loki

if [ "$dry_run" -eq 1 ]; then
    say "loki $version for $os $arch"
    say "  archive:     $base/$asset"
    say "  checksums:   $base/SHA256SUMS"
    say "  binary:      $lib/loki"
    say "  launcher:    $prefix/bin/loki"
    say "dry run: nothing downloaded, nothing written"
    exit 0
fi

# --- download and verify ----------------------------------------------------
tmp=$(mktemp -d "${TMPDIR:-/tmp}/loki-install.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM

say "downloading $asset"
fetch "$base/$asset" >"$tmp/$asset" || die "cannot download $base/$asset"
fetch "$base/SHA256SUMS" >"$tmp/SHA256SUMS" || die "cannot download $base/SHA256SUMS; a release with no checksums is not installed from here"

want=$(awk -v name="$asset" '
    { n = $2; sub(/^\*/, "", n); sub(/^\.\//, "", n); if (n == name) { print $1; exit } }
' "$tmp/SHA256SUMS")
[ -n "$want" ] || die "SHA256SUMS has no line for $asset; refusing to install an archive nothing vouches for"
got=$(sha256_of "$tmp/$asset")
[ "$want" = "$got" ] || die "refusing to install $asset: it hashes to $got and SHA256SUMS says $want"

say "verified against SHA256SUMS ($got)"

mkdir "$tmp/unpack"
tar -xzf "$tmp/$asset" -C "$tmp/unpack" || die "cannot unpack $asset"
if [ -x "$tmp/unpack/bin/loki" ]; then
    binary=$tmp/unpack/bin/loki
else
    binary=$tmp/unpack/loki
fi
[ -x "$binary" ] || die "the archive holds no loki binary at bin/loki or loki"

# --- install ----------------------------------------------------------------
rm -rf "$lib"
mkdir -p "$lib" "$prefix/bin"
cp "$binary" "$lib/loki"
chmod 755 "$lib/loki"

cat >"$prefix/bin/loki" <<LAUNCHER
#!/bin/sh
# Installed by loki's install.sh. loki is a standalone binary in lib/loki.
exec "$lib/loki" "\$@"
LAUNCHER
chmod 755 "$prefix/bin/loki"

installed=$("$prefix/bin/loki" --version 2>&1) ||
    die "installed to $lib but '$prefix/bin/loki --version' failed: $installed"

say "$installed installed: $prefix/bin/loki"

case ":${PATH:-}:" in
    *":$prefix/bin:"*) ;;
    *) say "note: $prefix/bin is not on your PATH; add it to your shell profile to run 'loki'" ;;
esac
