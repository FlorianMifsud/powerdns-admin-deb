#!/usr/bin/env bash
# Build a static, signed apt repository from powerdns-admin .deb files.
#
# Usage:
#   make-repo.sh DEB_DIR OUTPUT_DIR
#
# DEB_DIR     directory holding the packages built by build.sh, named
#             powerdns-admin_<upstream>-<rev>~<release tag>.<codename>N_amd64.deb,
#             for example powerdns-admin_2026.11.3-1~deb12.bookworm1_amd64.deb
#             (more than one version per distribution is fine, apt picks
#             the highest). A distribution without a package is skipped.
# OUTPUT_DIR  directory to create; its content can be served as is
#             (GitHub Pages, any static web server)
#
# Signing key, from the environment (never stored in the repository):
#   APT_SIGNING_KEY             ASCII-armored private key (required)
#   APT_SIGNING_KEY_PASSPHRASE  passphrase, if the key has one (optional)
#   APT_SIGNING_KEY_ID          fingerprint to sign with (optional, default:
#                               the first secret key found in APT_SIGNING_KEY)
#
# Other optional variables:
#   REPO_ORIGIN, REPO_LABEL     Origin and Label fields of the Release files
#
# Needs: apt-utils (apt-ftparchive), gnupg, gzip, xz-utils.
#
# Result:
#   OUTPUT_DIR/
#     powerdns-admin.gpg            public key, binary (for signed-by=)
#     powerdns-admin.asc            public key, ASCII-armored
#     pool/<distro>/main/powerdns-admin_*.deb
#     dists/<distro>/{Release,Release.gpg,InRelease}
#     dists/<distro>/main/binary-amd64/{Packages,Packages.gz,Packages.xz,Release}
#     .nojekyll                     tells GitHub Pages to publish files as is

set -euo pipefail

DEB_DIR="${1:-}"
OUTPUT="${2:-}"
DISTROS=(bookworm trixie jammy noble)
COMPONENT=main
ARCH=amd64
REPO_ORIGIN="${REPO_ORIGIN:-powerdns-admin-deb}"
REPO_LABEL="${REPO_LABEL:-PowerDNS-Admin (unofficial packages)}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ -n "$DEB_DIR" && -n "$OUTPUT" ]] || die "usage: $0 DEB_DIR OUTPUT_DIR"
[[ -d "$DEB_DIR" ]] || die "$DEB_DIR is not a directory"
[[ -n "${APT_SIGNING_KEY:-}" ]] || die "APT_SIGNING_KEY is not set"
for tool in apt-ftparchive gpg gzip xz; do
    command -v "$tool" >/dev/null || die "$tool is missing"
done

# ---------------------------------------------------------------------------
# Signing key in a temporary keyring, removed on exit
# ---------------------------------------------------------------------------

GNUPGHOME="$(mktemp -d)"
export GNUPGHOME
chmod 0700 "$GNUPGHOME"
cleanup() { gpgconf --kill all >/dev/null 2>&1 || true; rm -rf "$GNUPGHOME"; }
trap cleanup EXIT

printf '%s\n' "$APT_SIGNING_KEY" | gpg --batch --quiet --import
KEY_ID="${APT_SIGNING_KEY_ID:-$(gpg --batch --with-colons --list-secret-keys \
    | awk -F: '$1 == "fpr" { print $10; exit }')}"
[[ -n "$KEY_ID" ]] || die "no secret key found in APT_SIGNING_KEY"

GPG_SIGN=(gpg --batch --yes --local-user "$KEY_ID" --digest-algo SHA512)
if [[ -n "${APT_SIGNING_KEY_PASSPHRASE:-}" ]]; then
    GPG_SIGN+=(--pinentry-mode loopback --passphrase-fd 3)
fi
sign() { # sign OUTPUT_FILE MODE INPUT_FILE   (MODE: --clearsign | --detach-sign)
    if [[ -n "${APT_SIGNING_KEY_PASSPHRASE:-}" ]]; then
        "${GPG_SIGN[@]}" "$2" --armor --output "$1" "$3" \
            3< <(printf '%s' "$APT_SIGNING_KEY_PASSPHRASE")
    else
        "${GPG_SIGN[@]}" "$2" --armor --output "$1" "$3"
    fi
}

# ---------------------------------------------------------------------------
# Layout
# ---------------------------------------------------------------------------

rm -rf "$OUTPUT"
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"

gpg --batch --export "$KEY_ID" > "$OUTPUT/powerdns-admin.gpg"
gpg --batch --armor --export "$KEY_ID" > "$OUTPUT/powerdns-admin.asc"
[[ -s "$OUTPUT/powerdns-admin.gpg" ]] || die "could not export the public key"
touch "$OUTPUT/.nojekyll"

found_any=0
for distro in "${DISTROS[@]}"; do
    shopt -s nullglob
    debs=("$DEB_DIR"/powerdns-admin_*~*."${distro}"[0-9]*_"${ARCH}".deb)
    shopt -u nullglob
    if [[ ${#debs[@]} -eq 0 ]]; then
        echo "note: no package for $distro, suite skipped"
        continue
    fi
    found_any=1

    pool="pool/$distro/$COMPONENT"
    mkdir -p "$OUTPUT/$pool"
    cp "${debs[@]}" "$OUTPUT/$pool/"

    bindir="dists/$distro/$COMPONENT/binary-$ARCH"
    mkdir -p "$OUTPUT/$bindir"
    # Paths in Packages are relative to the repository root.
    (cd "$OUTPUT" && apt-ftparchive packages "$pool") > "$OUTPUT/$bindir/Packages"
    gzip -9nk "$OUTPUT/$bindir/Packages"
    xz -9k "$OUTPUT/$bindir/Packages"

    cat > "$OUTPUT/$bindir/Release" <<EOF
Archive: $distro
Component: $COMPONENT
Origin: $REPO_ORIGIN
Label: $REPO_LABEL
Architecture: $ARCH
EOF

    (cd "$OUTPUT/dists/$distro" && apt-ftparchive \
        -o "APT::FTPArchive::Release::Origin=$REPO_ORIGIN" \
        -o "APT::FTPArchive::Release::Label=$REPO_LABEL" \
        -o "APT::FTPArchive::Release::Suite=$distro" \
        -o "APT::FTPArchive::Release::Codename=$distro" \
        -o "APT::FTPArchive::Release::Architectures=$ARCH" \
        -o "APT::FTPArchive::Release::Components=$COMPONENT" \
        -o "APT::FTPArchive::Release::Description=Unofficial PowerDNS-Admin packages for $distro" \
        release .) > "$OUTPUT/dists/$distro/Release.tmp"
    mv "$OUTPUT/dists/$distro/Release.tmp" "$OUTPUT/dists/$distro/Release"

    sign "$OUTPUT/dists/$distro/InRelease"   --clearsign   "$OUTPUT/dists/$distro/Release"
    sign "$OUTPUT/dists/$distro/Release.gpg" --detach-sign "$OUTPUT/dists/$distro/Release"

    # Check the signatures against the exported public key only.
    gpgv --keyring "$OUTPUT/powerdns-admin.gpg" "$OUTPUT/dists/$distro/InRelease" \
        >/dev/null 2>&1 || die "InRelease signature check failed for $distro"
    gpgv --keyring "$OUTPUT/powerdns-admin.gpg" "$OUTPUT/dists/$distro/Release.gpg" \
        "$OUTPUT/dists/$distro/Release" >/dev/null 2>&1 \
        || die "Release.gpg signature check failed for $distro"

    echo "suite $distro: ${#debs[@]} package file(s)"
done

[[ $found_any -eq 1 ]] || die "no powerdns-admin_*~*.{$(IFS=,; echo "${DISTROS[*]}")}N_amd64.deb in $DEB_DIR"

echo "Repository written to $OUTPUT (signed with $KEY_ID)"
