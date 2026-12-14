#!/usr/bin/env bash
# Build the powerdns-admin binary package for one distribution.
#
# Run as root inside a throwaway container of the target distribution, with
# the upstream source mounted read-only on /src, this directory on
# /packaging and an output directory on /out:
#
#   docker run --rm \
#     -v "$PWD/upstream:/src:ro" -v "$PWD/packaging:/packaging:ro" \
#     -v "$PWD/out:/out" debian:trixie bash /packaging/build.sh trixie
#
#   docker run --rm \
#     -v "$PWD/upstream:/src:ro" -v "$PWD/packaging:/packaging:ro" \
#     -v "$PWD/out:/out" ubuntu:24.04 bash /packaging/build.sh noble
#
# Same with debian:bookworm / bookworm and ubuntu:22.04 / jammy.
#
# The script installs the build dependencies, a verified Node.js 24 and Yarn
# (through Corepack), creates the Python virtual environment directly at
# /opt/powerdns-admin/venv (its scripts embed that path), builds the web
# assets, removes what is not needed at run time and produces
# /out/powerdns-admin_<version>_amd64.deb.
#
# Python: Debian 13 and Ubuntu 24.04 use the Python of the distribution.
# Debian 12 (Python 3.11) and Ubuntu 22.04 (Python 3.10) are older than what
# PowerDNS-Admin supports (3.12 to 3.14), so the package carries its own
# interpreter: a python-build-standalone archive, pinned and checked against
# the SHA-256 below, unpacked to /opt/powerdns-admin/python. The venv is
# created from it.
#
# Package version: <upstream>-<DEB_REVISION>~<release tag>.<codename><DISTRO_REVISION>
#   2026.11.3-1~deb12.bookworm1        2026.11.3-1~deb13.trixie1
#   2026.11.3-1~ubuntu22.04.jammy1     2026.11.3-1~ubuntu24.04.noble1
# The numeric release tag makes the package of a newer release always sort
# higher, so a distribution upgrade (bookworm to trixie, trixie to forky,
# jammy to noble...) moves to the package built for the new release.
#
# Optional environment variables:
#   DEB_REVISION       Debian revision, default 1
#   DISTRO_REVISION    number after the codename, default 1
#   MAINTAINER         "Name <email>" for control and changelog
#   NODE_VERSION       exact Node.js 24.x.y to use, default: latest 24.x
#   NODE_KEYRING_URL   Node.js release keyring (GnuPG keybox)
#   SOURCE_DATE_EPOCH  timestamp for the changelog entry, default: now
#   SRC, PACKAGING, OUT  override /src, /packaging, /out

set -euo pipefail

DISTRO="${1:-}"
SRC="${SRC:-/src}"
PACKAGING="${PACKAGING:-/packaging}"
OUT="${OUT:-/out}"
DEB_REVISION="${DEB_REVISION:-1}"
DISTRO_REVISION="${DISTRO_REVISION:-1}"
MAINTAINER="${MAINTAINER:-Florian Mifsud <contact@florianmifsud.fr>}"
NODE_MAJOR=24
NODE_DIST="https://nodejs.org/dist"
NODE_KEYRING_URL="${NODE_KEYRING_URL:-https://raw.githubusercontent.com/nodejs/release-keys/HEAD/gpg-only-active-keys/pubring.kbx}"

# Bundled Python for bookworm and jammy (python-build-standalone, astral-sh).
# Release 20261211, CPython 3.13.18, variant install_only, x86_64 glibc.
# The SHA-256 is the one published in the SHA256SUMS file of that release.
# To move to another release, change the three values together.
PBS_PYTHON_VERSION=3.13.18
PBS_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261211/cpython-3.13.18%2B20261211-x86_64-unknown-linux-gnu-install_only.tar.gz"
PBS_SHA256=edb354775570823a7f1e9beb417e53fa74463e194540178808eb6392bce02277

APP=/opt/powerdns-admin           # final install path, the venv is created here
WORK=/tmp/pda-build               # scratch space inside the container
STAGE="$WORK/root"                # package root handed to dpkg-deb

log()  { printf '\n==> %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# Escape a value for the replacement part of a sed s|||g expression.
sed_escape() { printf '%s' "$1" | sed 's/[|&\\]/\\&/g'; }

# ---------------------------------------------------------------------------
# 0. Arguments and sanity checks
# ---------------------------------------------------------------------------

# PYVER            Python minor version of the venv
# BUNDLED_PYTHON   1: interpreter shipped in /opt/powerdns-admin/python
# RELEASE_TAG      sorts the distributions in the package version
# XMLSEC_OPENSSL   xmlsec crypto backend package (added to Depends by hand)
# EXPECTED_LIBS    packages that dpkg-shlibdeps should find (warning only)
case "$DISTRO" in
    trixie)     # Debian 13
        PYVER=3.13; BUNDLED_PYTHON=0; RELEASE_TAG=deb13
        XMLSEC_OPENSSL=libxmlsec1t64-openssl
        EXPECTED_LIBS="libldap2 libsasl2-2 libmariadb3 libxml2 libxslt1.1 libxmlsec1t64 libssl3t64" ;;
    noble)      # Ubuntu 24.04
        PYVER=3.12; BUNDLED_PYTHON=0; RELEASE_TAG=ubuntu24.04
        XMLSEC_OPENSSL=libxmlsec1t64-openssl
        EXPECTED_LIBS="libldap2 libsasl2-2 libmariadb3 libxml2 libxslt1.1 libxmlsec1t64 libssl3t64" ;;
    bookworm)   # Debian 12, system Python 3.11: bundled interpreter
        PYVER=3.13; BUNDLED_PYTHON=1; RELEASE_TAG=deb12
        XMLSEC_OPENSSL=libxmlsec1-openssl
        EXPECTED_LIBS="libldap-2.5-0 libsasl2-2 libmariadb3 libxml2 libxslt1.1 libxmlsec1 libssl3" ;;
    jammy)      # Ubuntu 22.04, system Python 3.10: bundled interpreter
        PYVER=3.13; BUNDLED_PYTHON=1; RELEASE_TAG=ubuntu22.04
        XMLSEC_OPENSSL=libxmlsec1-openssl
        EXPECTED_LIBS="libldap-2.5-0 libsasl2-2 libmariadb3 libxml2 libxslt1.1 libxmlsec1 libssl3" ;;
    *) die "usage: $0 trixie|noble|bookworm|jammy" ;;
esac
if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    [[ "$PBS_PYTHON_VERSION" == "$PYVER".* ]] \
        || die "PBS_PYTHON_VERSION $PBS_PYTHON_VERSION is not a Python $PYVER release"
    [[ "$PBS_SHA256" =~ ^[0-9a-f]{64}$ ]] \
        || die "PBS_SHA256 does not hold a SHA-256 value; set it from the release SHA256SUMS"
fi

[[ $EUID -eq 0 ]] || die "run as root (inside the build container)"
[[ -f "$SRC/powerdnsadmin/__init__.py" ]] || die "upstream source not found in $SRC"
[[ -f "$PACKAGING/debian/control.in" ]] || die "packaging files not found in $PACKAGING"
mkdir -p "$OUT"

# Refuse to build for one distribution in a container of another: the venv
# and the compiled modules are tied to the libraries of the build system.
# shellcheck disable=SC1091
. /etc/os-release
[[ "${VERSION_CODENAME:-}" == "$DISTRO" ]] \
    || die "this container is '${VERSION_CODENAME:-unknown}', expected '$DISTRO'"

UPSTREAM_VERSION="$(tr -d '[:space:]' < "$SRC/powerdnsadmin/VERSION")"
[[ "$UPSTREAM_VERSION" =~ ^[0-9][0-9A-Za-z.+~-]*$ ]] \
    || die "unexpected upstream version '$UPSTREAM_VERSION'"
[[ "$DEB_REVISION" =~ ^[0-9]+$ && "$DISTRO_REVISION" =~ ^[0-9]+$ ]] \
    || die "DEB_REVISION and DISTRO_REVISION must be numbers"
VERSION="${UPSTREAM_VERSION}-${DEB_REVISION}~${RELEASE_TAG}.${DISTRO}${DISTRO_REVISION}"
DEB_FILE="$OUT/powerdns-admin_${VERSION}_amd64.deb"

# upstream create_app() loads powerdnsadmin/docker_config.py instead of
# default_config.py when that file exists (powerdnsadmin/__init__.py:45).
[[ ! -e "$SRC/powerdnsadmin/docker_config.py" ]] \
    || die "powerdnsadmin/docker_config.py exists in the source, refusing to package it"

if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    log "Building powerdns-admin $VERSION for $DISTRO (bundled Python $PBS_PYTHON_VERSION)"
else
    log "Building powerdns-admin $VERSION for $DISTRO (Python $PYVER)"
fi

rm -rf "$WORK"
mkdir -p "$WORK"

# ---------------------------------------------------------------------------
# 1. Build dependencies (compilers and -dev packages for the Python wheels
#    that are built from source: mysqlclient, python-ldap, lxml, xmlsec)
#    With the bundled interpreter, no python3.x package is installed: the
#    Python headers come from the python-build-standalone archive.
# ---------------------------------------------------------------------------

log "Installing build dependencies"
export DEBIAN_FRONTEND=noninteractive
PYTHON_BUILD_DEPS=()
if [[ $BUNDLED_PYTHON -eq 0 ]]; then
    PYTHON_BUILD_DEPS=("python${PYVER}" "python${PYVER}-dev" "python${PYVER}-venv")
fi
apt-get update
apt-get install -y --no-install-recommends \
    build-essential dpkg-dev pkg-config \
    ca-certificates curl xz-utils gpgv \
    "${PYTHON_BUILD_DEPS[@]}" \
    libffi-dev libssl-dev \
    libldap-dev libsasl2-dev \
    libmariadb-dev libmariadb-dev-compat \
    libpq-dev \
    libxml2-dev libxslt1-dev libxmlsec1-dev

# ---------------------------------------------------------------------------
# 1b. Bundled Python (bookworm, jammy): download, check the pinned SHA-256
#     before anything else reads the file. Unpacked in step 4, once
#     /opt/powerdns-admin exists.
# ---------------------------------------------------------------------------

PBS_TARBALL="$WORK/python-dl/python.tar.gz"
if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    log "Downloading Python $PBS_PYTHON_VERSION (python-build-standalone)"
    mkdir -p "$WORK/python-dl"
    curl -fsSLo "$PBS_TARBALL" "$PBS_URL"
    printf '%s  %s\n' "$PBS_SHA256" "$PBS_TARBALL" > "$WORK/python-dl/sha256"
    sha256sum -c "$WORK/python-dl/sha256" \
        || die "checksum mismatch for $PBS_URL, refusing to continue"
fi

# ---------------------------------------------------------------------------
# 2. Node.js 24 from nodejs.org, verified
#    - SHASUMS256.txt is checked against its detached signature with gpgv
#      and the Node.js release keyring published in github.com/nodejs/release-keys
#      (two different hosts would have to be compromised);
#    - the tarball is checked against SHASUMS256.txt.
#    Corepack ships with Node.js 24 and fetches the Yarn version pinned in
#    package.json ("packageManager"), verifying the npm registry signature.
# ---------------------------------------------------------------------------

log "Installing Node.js ${NODE_MAJOR}"
mkdir -p "$WORK/node"
pushd "$WORK/node" >/dev/null

if [[ -z "${NODE_VERSION:-}" ]]; then
    NODE_VERSION="$(curl -fsSL "$NODE_DIST/latest-v${NODE_MAJOR}.x/SHASUMS256.txt" \
        | sed -n "s/.*node-v\(${NODE_MAJOR}\.[0-9]*\.[0-9]*\)-linux-x64\.tar\.xz\$/\1/p" \
        | head -n 1)"
fi
[[ "$NODE_VERSION" =~ ^${NODE_MAJOR}\.[0-9]+\.[0-9]+$ ]] \
    || die "could not determine a Node.js ${NODE_MAJOR}.x version (got '${NODE_VERSION}')"
NODE_TARBALL="node-v${NODE_VERSION}-linux-x64.tar.xz"

curl -fsSLo SHASUMS256.txt     "$NODE_DIST/v${NODE_VERSION}/SHASUMS256.txt"
curl -fsSLo SHASUMS256.txt.sig "$NODE_DIST/v${NODE_VERSION}/SHASUMS256.txt.sig"
curl -fsSLo pubring.kbx        "$NODE_KEYRING_URL"
gpgv --keyring "$PWD/pubring.kbx" SHASUMS256.txt.sig SHASUMS256.txt \
    || die "bad signature on Node.js SHASUMS256.txt"

curl -fsSLo "$NODE_TARBALL" "$NODE_DIST/v${NODE_VERSION}/${NODE_TARBALL}"
grep -E "  ${NODE_TARBALL//./\\.}\$" SHASUMS256.txt > tarball.sha256
[[ -s tarball.sha256 ]] || die "$NODE_TARBALL not listed in SHASUMS256.txt"
sha256sum -c tarball.sha256 || die "checksum mismatch for $NODE_TARBALL"

rm -rf /usr/local/node
mkdir -p /usr/local/node
tar -xJf "$NODE_TARBALL" -C /usr/local/node --strip-components=1
popd >/dev/null

export PATH="/usr/local/node/bin:$PATH"
export COREPACK_HOME="$WORK/corepack"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
export YARN_ENABLE_TELEMETRY=0
export YARN_GLOBAL_FOLDER="$WORK/yarn-global"
node --version
command -v corepack >/dev/null || die "corepack is missing from Node.js ${NODE_VERSION}"
corepack enable

# ---------------------------------------------------------------------------
# 3. Copy the upstream tree to /opt/powerdns-admin (the source mount is
#    read-only and the venv must live at its final path)
# ---------------------------------------------------------------------------

log "Copying upstream source to $APP"
rm -rf "$APP"
mkdir -p "$APP"
tar -C "$SRC" \
    --exclude=./.git --exclude=./.github \
    --exclude=./docs --exclude=./docker --exclude=./tests \
    --exclude=./configs --exclude=./deploy \
    --exclude=./node_modules --exclude=./venv --exclude=./flask \
    --exclude=./flask_session \
    --exclude=./powerdnsadmin/static/node_modules \
    --exclude=./powerdnsadmin/static/generated \
    --exclude=./powerdnsadmin/static/.webassets-cache \
    --exclude='__pycache__' --exclude='*.pyc' \
    -cf - . | tar -C "$APP" -xf -
# configs/ is left out on purpose: its development.py holds the published
# SECRET_KEY and SALT. The package ships its own /etc/powerdns-admin/config.py.
# deploy/ (Kubernetes, Portainer and setup examples with placeholder
# secrets) is not needed at run time either.

# ---------------------------------------------------------------------------
# 4. Python virtual environment
# ---------------------------------------------------------------------------

if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    log "Unpacking Python $PBS_PYTHON_VERSION to $APP/python"
    # The archive holds a single top-level directory, python/.
    mkdir -p "$APP/python"
    tar -xzf "$PBS_TARBALL" -C "$APP/python" --strip-components=1 \
        --no-same-owner --no-same-permissions
    BASE_PYTHON="$APP/python/bin/python${PYVER}"
    [[ -x "$BASE_PYTHON" ]] || die "$BASE_PYTHON not found in the archive"
    # The interpreter finds its standard library relative to its own path:
    # no PYTHONHOME, here or at run time.
    "$BASE_PYTHON" -I -c '
import sys
want, prefix = sys.argv[1], sys.argv[2]
got = "%d.%d.%d" % sys.version_info[:3]
if got != want or sys.prefix != prefix:
    sys.exit("bundled Python reports %s in %s, expected %s in %s" % (got, sys.prefix, want, prefix))
' "$PBS_PYTHON_VERSION" "$APP/python" || die "bundled Python does not run as expected"

    # Building C extensions with this interpreter (python-ldap, mysqlclient,
    # lxml, xmlsec, and any package without a cp313 wheel): its sysconfig
    # names clang, the compiler the archive was built with, and build-time
    # paths (/install, /tools) that do not exist here. Use the system GCC.
    # setuptools takes CC, CXX and LDSHARED from the environment first. The
    # Python headers are found through sysconfig.get_paths()["include"],
    # which is computed from the interpreter location, so they resolve to
    # $APP/python/include/python3.13.
    export CC=gcc CXX=g++ LDSHARED="gcc -shared" LDCXXSHARED="g++ -shared"
else
    BASE_PYTHON="python${PYVER}"
fi

log "Creating the virtual environment in $APP/venv"
"$BASE_PYTHON" -m venv "$APP/venv"
VPY="$APP/venv/bin/python"
[[ "$("$VPY" -c 'import sys; print("%d.%d" % sys.version_info[:2])')" == "$PYVER" ]] \
    || die "venv Python is not $PYVER"
if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    "$VPY" -I -c '
import sys
sys.exit(0 if sys.base_prefix == sys.argv[1] else "venv base is %s" % sys.base_prefix)
' "$APP/python" || die "the venv does not use the bundled Python"
    grep -qx "home = $APP/python/bin" "$APP/venv/pyvenv.cfg" \
        || die "unexpected home in $APP/venv/pyvenv.cfg"
fi

"$VPY" -m pip install --no-cache-dir --upgrade pip

# gunicorn is pinned in upstream requirements.txt; add it only if that ever
# changes.
EXTRA_PKGS=()
if ! grep -Eiq '^gunicorn([[:space:]=<>~!;\[]|$)' "$APP/requirements.txt"; then
    EXTRA_PKGS+=(gunicorn)
fi

# lxml and xmlsec are built from source against the system libxml2. With the
# binary wheels, each would carry its own libxml2 and python-xmlsec refuses
# to load when the two versions differ ("lxml & xmlsec libxml2 library
# version mismatch"), which breaks SAML.
"$VPY" -m pip install --no-cache-dir \
    --no-binary lxml,xmlsec \
    -r "$APP/requirements.txt" "${EXTRA_PKGS[@]}"

log "Checking that the compiled modules load"
"$VPY" -I -c '
import _cffi_backend, bcrypt, cryptography.hazmat.bindings._rust
import lxml.etree, xmlsec, ldap, MySQLdb, psycopg, yaml, gunicorn
import onelogin.saml2.auth
print("lxml", lxml.etree.LXML_VERSION, "libxml2", lxml.etree.LIBXML_VERSION)
print("libpq", psycopg.pq.version(), "psycopg implementation", psycopg.pq.__impl__)
print("gunicorn", gunicorn.__version__)
import ssl, sqlite3
print(ssl.OPENSSL_VERSION, "| sqlite", sqlite3.sqlite_version)
print("default CA paths:", ssl.get_default_verify_paths())
'

# ---------------------------------------------------------------------------
# 5. Web assets (same steps as upstream docker/common/Dockerfile.app and
#    docs/wiki/install/General.md)
# ---------------------------------------------------------------------------

log "Installing JavaScript dependencies with Yarn"
cd "$APP"
yarn --version
yarn install --immutable --inline-builds

log "Building assets (flask assets build)"
STATIC="$APP/powerdnsadmin/static"
rm -rf "$STATIC/node_modules"
ln -s ../../node_modules "$STATIC/node_modules"
# Placeholder secrets and an in-memory database are only used for this
# build step, exactly as upstream does in its Dockerfile.
env PDA_ALLOW_INSECURE_SECRETS=1 \
    SESSION_TYPE=filesystem \
    SQLALCHEMY_DATABASE_URI=sqlite:///:memory: \
    FLASK_APP=powerdnsadmin/__init__.py \
    "$APP/venv/bin/flask" assets build

for f in login.css login.js main.css main.js; do
    [[ -s "$STATIC/generated/$f" ]] || die "generated asset $f is missing or empty"
done

# ---------------------------------------------------------------------------
# 6. Keep only the node_modules files that the generated CSS still points
#    to. All JavaScript and CSS sources are concatenated into
#    static/generated/ (powerdnsadmin/assets.py) and no template links to
#    node_modules directly, but the cssrewrite filter turns the url(...)
#    references of the bundled CSS (Font Awesome webfonts) into
#    ../node_modules/... paths. Upstream's Dockerfile keeps the Font Awesome
#    webfonts directory for the same reason; here the list is computed from
#    the CSS so that a new reference is not silently lost.
# ---------------------------------------------------------------------------

log "Pruning node_modules"
rm "$STATIC/node_modules"     # the symlink
"$VPY" -I - "$APP" <<'PY'
import os
import re
import shutil
import sys

app = sys.argv[1]
static = os.path.join(app, 'powerdnsadmin', 'static')
generated = os.path.join(static, 'generated')
modules = os.path.join(app, 'node_modules')
url_re = re.compile(r'''url\(\s*(['"]?)([^'")]+)\1\s*\)''')

kept, problems = set(), []
for name in sorted(os.listdir(generated)):
    if not name.endswith('.css'):
        continue
    with open(os.path.join(generated, name), encoding='utf-8') as fh:
        css = fh.read()
    for match in url_re.finditer(css):
        ref = match.group(2).strip()
        if ref.startswith(('data:', 'http:', 'https:', '//', '#')):
            continue
        ref = ref.split('#', 1)[0].split('?', 1)[0]
        if not ref:
            continue
        if ref.startswith('/static/'):
            target = os.path.join(static, ref[len('/static/'):])
        elif ref.startswith('/'):
            problems.append('%s: absolute URL outside /static: %s' % (name, ref))
            continue
        else:
            target = os.path.normpath(os.path.join(generated, ref))
        rel = os.path.relpath(target, static)
        parts = rel.split(os.sep)
        if parts[0] == '..':
            problems.append('%s: reference outside static/: %s' % (name, ref))
        elif parts[0] == 'node_modules':
            source = os.path.join(modules, *parts[1:])
            if os.path.isfile(source):
                kept.add(rel)
            else:
                problems.append('%s: %s not found in node_modules' % (name, ref))
        elif not os.path.isfile(target):
            problems.append('%s: %s not found in static/' % (name, ref))

for rel in sorted(kept):
    parts = rel.split(os.sep)
    dest = os.path.join(static, rel)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    shutil.copy2(os.path.join(modules, *parts[1:]), dest)
    print('kept static/' + rel.replace(os.sep, '/'))

# A reference that does not resolve was already broken before pruning
# (nothing to keep), so it is reported but does not stop the build.
for problem in problems:
    print('WARNING: ' + problem, file=sys.stderr)
print('%d file(s) kept from node_modules' % len(kept))
if not kept:
    print('WARNING: no node_modules file referenced by the generated CSS; '
          'check static/generated/*.css', file=sys.stderr)
PY

# Remove what is only needed to build.
rm -rf "$APP/node_modules" "$APP/.yarn" "$APP/flask_session"
rm -f "$APP/package.json" "$APP/yarn.lock" "$APP/.yarnrc.yml" "$APP/.pnp.cjs" \
      "$APP/.pnp.loader.mjs" "$APP/requirements-dev.txt" \
      "$APP/.dockerignore" "$APP/.gitattributes" "$APP/.gitignore" \
      "$APP/.coveragerc" "$APP/.whitesource"
# The upstream changelog goes to /usr/share/doc (see below).
mv "$APP/CHANGELOG.md" "$WORK/CHANGELOG.md"

# ---------------------------------------------------------------------------
# 6b. Bundled Python: drop what the service never uses.
#     - test suite, IDLE, turtle demos, Tk: _tkinter is the only module
#       that links Tcl/Tk and X11; without it neither is shipped;
#     - _dbm: the only module that links Berkeley DB (Sleepycat license);
#       the python-build-standalone sources mark it as removable for that
#       reason. dbm.sqlite3 and dbm.dumb remain;
#     - static libraries (only used to embed Python in another program);
#     - debug symbols (strip --strip-debug, the dynamic symbols stay).
#     ensurepip was needed to create the venv; it is not needed afterwards.
# ---------------------------------------------------------------------------

if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    log "Pruning the bundled Python"
    PBS_LIB="$APP/python/lib/python${PYVER}"
    [[ -d "$PBS_LIB" ]] || die "$PBS_LIB not found"
    # debian/copyright and bundled-python-packages.txt point to this file.
    [[ -s "$PBS_LIB/LICENSE.txt" ]] || die "$PBS_LIB/LICENSE.txt is missing"
    du -sh "$APP/python"
    rm -rf "$PBS_LIB/test" "$PBS_LIB/idlelib" "$PBS_LIB/turtledemo" \
           "$PBS_LIB/tkinter" "$PBS_LIB/ensurepip" \
           "$PBS_LIB"/config-*/python.o
    rm -rf "$APP/python/lib"/tcl* "$APP/python/lib"/tk* "$APP/python/lib"/itcl* \
           "$APP/python/lib"/thread[0-9]* "$APP/python/lib"/libtcl* "$APP/python/lib"/libtk*
    rm -f "$APP/python/bin"/idle3* "$APP/python/bin"/pydoc3*
    find "$PBS_LIB/lib-dynload" -maxdepth 1 -type f \( \
        -name '_tkinter.*' -o -name '_dbm.*' -o -name '_test*' \
        -o -name '_ctypes_test.*' -o -name 'xxlimited*' -o -name '_xxtestfuzz.*' \
        -o -name 'xxsubtype.*' \) -print -delete
    find "$APP/python" -type f -name '*.a' -print -delete
    find "$APP/python" -type f \( -name '*.so' -o -name '*.so.*' \) \
        -exec strip --strip-debug {} +
    strip --strip-debug "$APP/python/bin/python${PYVER}"
    "$VPY" -I -c 'import ssl, sqlite3, ctypes, lzma, bz2, zlib, decimal, pyexpat, uuid' \
        || die "the bundled Python lost a needed module while pruning"
    du -sh "$APP/python"
fi

# ---------------------------------------------------------------------------
# 7. Byte-compile, so that nothing tries to write __pycache__ under /opt at
#    run time (the directory is read-only for the service).
# ---------------------------------------------------------------------------

log "Byte-compiling"
"$VPY" -I -m compileall -q -j 0 "$APP/powerdnsadmin" "$APP/migrations" "$APP"/*.py
# Some third-party packages carry files that do not compile (templates,
# test data); that is harmless.
"$VPY" -I -m compileall -q -j 0 "$APP/venv/lib" >/dev/null || true
# Bundled standard library: compiled too, so that a tool run as root
# (pda-import-config) does not write __pycache__ under /opt.
if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    "$VPY" -I -m compileall -q -j 0 "$APP/python/lib" >/dev/null || true
fi

# The SAML code writes a self-signed pair to <app root>/saml_cert.{crt,key}
# when SAML_CERT/SAML_KEY are not set (powerdnsadmin/lib/certutil.py:10-12).
# /opt is read-only for the service, so point both names to the state dir.
ln -sfn /var/lib/powerdns-admin/saml_cert.crt "$APP/saml_cert.crt"
ln -sfn /var/lib/powerdns-admin/saml_cert.key "$APP/saml_cert.key"

# ---------------------------------------------------------------------------
# 8. Assemble the package tree
# ---------------------------------------------------------------------------

log "Assembling the package tree"
rm -rf "$STAGE"
mkdir -p "$STAGE/opt" "$STAGE/DEBIAN"
cp -a "$APP" "$STAGE/opt/"

D="$PACKAGING/debian"
install -D -m 0644 "$D/config.py"             "$STAGE/etc/powerdns-admin/config.py"
install -D -m 0644 "$D/gunicorn.conf.py"      "$STAGE/etc/powerdns-admin/gunicorn.conf.py"
install -D -m 0644 "$D/powerdns-admin.service" \
                   "$STAGE/usr/lib/systemd/system/powerdns-admin.service"

# Administration tools: first administrator account, flask wrapper, import
# of the settings of a Docker container or a manual installation. The
# import tool keeps a plain "python3" shebang in the repository (it also
# runs on a Docker host); in the package it uses the interpreter of the
# private venv in isolated mode, because the package does not depend on
# /usr/bin/python3. Its former name, pda-import-docker-env, is a symbolic
# link so that existing commands keep working.
install -D -m 0755 "$D/powerdns-admin-init"   "$STAGE/usr/sbin/powerdns-admin-init"
install -D -m 0755 "$D/powerdns-admin-flask"  "$STAGE/usr/sbin/powerdns-admin-flask"
install -D -m 0755 "$D/run-as-app"            "$STAGE/usr/lib/powerdns-admin/run-as-app"
install -D -m 0644 "$D/pda-init-admin.py"     "$STAGE/usr/lib/powerdns-admin/pda-init-admin.py"
TOOL_SRC="$PACKAGING/tools/pda-import-config"
[[ "$(head -n 1 "$TOOL_SRC")" == '#!/usr/bin/env python3' ]] \
    || die "unexpected first line in $TOOL_SRC"
install -d "$STAGE/usr/sbin"
{
    echo "#!$APP/venv/bin/python3 -I"
    tail -n +2 "$TOOL_SRC"
} > "$STAGE/usr/sbin/pda-import-config"
chmod 0755 "$STAGE/usr/sbin/pda-import-config"
ln -s pda-import-config "$STAGE/usr/sbin/pda-import-docker-env"
# Syntax check in memory (/packaging is mounted read-only, so no py_compile).
"$VPY" -I -c '
import sys
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as fh:
        compile(fh.read(), path, "exec")
' "$D/pda-init-admin.py" "$TOOL_SRC" || die "syntax error in the Python tools"

DOC="$STAGE/usr/share/doc/powerdns-admin"
install -d "$DOC"
install -m 0644 "$D/README.Debian"       "$DOC/README.Debian"
install -m 0644 "$D/copyright"           "$DOC/copyright"
install -m 0644 "$D/nginx.conf.example"  "$DOC/nginx.conf.example"
install -m 0644 "$PACKAGING/docs/migrate-from-docker.md" "$DOC/migrate-from-docker.md"
install -m 0644 "$PACKAGING/docs/migrate-from-source.md" "$DOC/migrate-from-source.md"
gzip -9n < "$WORK/CHANGELOG.md" > "$DOC/changelog.gz"

if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    CHANGELOG_DATE="$(LC_ALL=C date -u -R -d "@${SOURCE_DATE_EPOCH}")"
else
    CHANGELOG_DATE="$(LC_ALL=C date -u -R)"
fi
if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    PYTHON_DESC="bundled Python ${PBS_PYTHON_VERSION}"
else
    PYTHON_DESC="Python ${PYVER}"
fi
sed -e "s|@VERSION@|${VERSION}|g" \
    -e "s|@UPSTREAM_VERSION@|${UPSTREAM_VERSION}|g" \
    -e "s|@DISTRO@|${DISTRO}|g" \
    -e "s|@PYTHON_DESC@|${PYTHON_DESC}|g" \
    -e "s|@PYVER@|${PYVER}|g" \
    -e "s|@MAINTAINER@|$(sed_escape "$MAINTAINER")|g" \
    -e "s|@DATE@|${CHANGELOG_DATE}|g" \
    "$D/changelog.in" | gzip -9n > "$DOC/changelog.Debian.gz"

# Name, version and declared license of every bundled Python package.
"$VPY" -I - > "$DOC/bundled-python-packages.txt" <<'PY'
import importlib.metadata as md

rows = {}
for dist in md.distributions():
    meta = dist.metadata
    lic = (meta.get('License-Expression') or meta.get('License') or '').strip()
    if not lic or '\n' in lic or len(lic) > 60:
        classifiers = [c.split(' :: ')[-1] for c in (meta.get_all('Classifier') or [])
                       if c.startswith('License ::')]
        lic = ', '.join(classifiers) or 'see dist-info'
    rows[meta['Name'].lower()] = (meta['Name'], dist.version, lic)
print('Python packages bundled in /opt/powerdns-admin/venv')
print('(license as declared in the package metadata; full texts are in')
print(' /opt/powerdns-admin/venv/lib/python*/site-packages/*.dist-info/)')
print()
for key in sorted(rows):
    print('%-30s %-14s %s' % rows[key])
PY

if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    cat >> "$DOC/bundled-python-packages.txt" <<EOF

Python interpreter bundled in /opt/powerdns-admin/python
(Debian 12 and Ubuntu 22.04 only: their own Python is older than 3.12)

CPython ${PBS_PYTHON_VERSION}, python-build-standalone build
  source:  ${PBS_URL}
  sha256:  ${PBS_SHA256}
  license: Python Software Foundation License Version 2 (PSF-2.0), with
           the older CNRI, BeOpen and CWI terms, full text in
           /opt/powerdns-admin/python/lib/python${PYVER}/LICENSE.txt

Libraries statically linked into the interpreter or its modules, as
declared by the python-build-standalone project (pythonbuild/downloads.json):
  OpenSSL 3     Apache-2.0      (ssl, hashlib)
  SQLite        public domain   (sqlite3)
  zlib          Zlib            (zlib)
  bzip2         bzip2-1.0.6     (bz2)
  xz / liblzma  0BSD            (lzma)
  libffi        MIT             (ctypes)
  expat         MIT             (xml.parsers.expat)
  mpdecimal     BSD-2-Clause    (decimal)
  libuuid       BSD-3-Clause    (uuid)
  libedit       BSD-3-Clause    (readline, instead of GNU readline)
  ncurses       X11 (MIT-like)  (curses, readline)
Removed from this copy: the Tk modules (Tcl/Tk, X11 libraries), the dbm
module linked to Berkeley DB, the test suite, IDLE and the static libraries.
EOF
fi

install -m 0755 "$D/postinst" "$D/prerm" "$D/postrm" "$STAGE/DEBIAN/"
install -m 0644 "$D/conffiles" "$STAGE/DEBIAN/conffiles"

# Normalise permissions: no group/other write anywhere.
chmod -R go-w "$STAGE"
# webassets writes its cache entries with mkstemp (mode 0600, owned by root at
# build time). The service user must be able to read them: without this the
# first page render fails with PermissionError on static/.webassets-cache.
chmod -R a+rX "$STAGE/opt/powerdns-admin"
find "$STAGE" -type d -exec chmod 0755 {} +

# ---------------------------------------------------------------------------
# 9. Runtime dependencies
#    Shared libraries are found by dpkg-shlibdeps on every ELF object under
#    /opt/powerdns-admin (venv, and the bundled interpreter when there is
#    one), which gives the exact package names of this distribution
#    (libldap2 or libldap-2.5-0, libxmlsec1t64 or libxmlsec1...). Libraries
#    bundled inside manylinux wheels (*.libs directories) and the bundled
#    libpython are passed with -l and ignored.
#    Added by hand: things that are not ELF links.
#      python3.X              interpreter the venv points to (system Python
#                             only; none with the bundled interpreter)
#      libpq5                 loaded by psycopg 3 with ctypes at run time
#      libxmlsec1[t64]-openssl  xmlsec crypto backend, may be loaded dynamically
#      adduser                postinst/postrm create and delete the user
#      init-system-helpers    deb-systemd-helper, deb-systemd-invoke
# ---------------------------------------------------------------------------

log "Computing runtime dependencies"
SHLIB_DIR="$WORK/shlibdeps"
mkdir -p "$SHLIB_DIR/debian"
printf 'Source: powerdns-admin\n\nPackage: powerdns-admin\nArchitecture: amd64\n' \
    > "$SHLIB_DIR/debian/control"

mapfile -d '' -t ELF_OBJECTS < <(find "$STAGE/opt" -type f \
    \( -name '*.so' -o -name '*.so.*' \) -print0)
LIB_ARGS=()
while IFS= read -r -d '' libdir; do
    LIB_ARGS+=("-l$libdir")
done < <(find "$STAGE/opt" -type d -name '*.libs' -print0)
if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    # The interpreter executable (no .so suffix) and the directory of its
    # libpython, which no Debian package provides.
    ELF_OBJECTS+=("$STAGE$APP/python/bin/python${PYVER}")
    LIB_ARGS+=("-l$STAGE$APP/python/lib")
    # libpython3.so (the stable ABI stub) names its only dependency as
    # "$ORIGIN/../lib/libpython3.13.so.1.0", a form dpkg-shlibdeps cannot
    # resolve. That dependency is libpython itself, which is scanned on its
    # own, so the stub is left out of the scan (the file is still shipped).
    KEPT=()
    for obj in "${ELF_OBJECTS[@]}"; do
        [[ "$obj" == "$STAGE$APP/python/lib/libpython3.so" ]] || KEPT+=("$obj")
    done
    ELF_OBJECTS=("${KEPT[@]}")
fi

SHLIB_DEPENDS="$(cd "$SHLIB_DIR" && dpkg-shlibdeps -O --ignore-missing-info \
    "${LIB_ARGS[@]}" "${ELF_OBJECTS[@]}" 2>"$WORK/shlibdeps.log" \
    | sed -n 's/^shlibs:Depends=//p')" \
    || { cat "$WORK/shlibdeps.log" >&2; die "dpkg-shlibdeps failed"; }
[[ -n "$SHLIB_DEPENDS" ]] || { cat "$WORK/shlibdeps.log" >&2; die "dpkg-shlibdeps found nothing"; }

MANUAL_DEPENDS="libpq5, ${XMLSEC_OPENSSL}, adduser, init-system-helpers"
if [[ $BUNDLED_PYTHON -eq 0 ]]; then
    MANUAL_DEPENDS="python${PYVER}, ${MANUAL_DEPENDS}"
fi

# Merge the two lists, one entry per package name (the shlibs entry, which
# carries a minimum version, wins).
DEPENDS="$(printf '%s\n%s\n' "$SHLIB_DEPENDS" "$MANUAL_DEPENDS" | "$VPY" -I -c '
import sys
seen, out = set(), []
for line in sys.stdin:
    for item in line.split(","):
        item = item.strip()
        name = item.split()[0] if item else ""
        if name and name not in seen:
            seen.add(name)
            out.append(item)
print(", ".join(out))
')"
echo "Depends: $DEPENDS"

if [[ $BUNDLED_PYTHON -eq 1 ]] && printf '%s' "$DEPENDS" | grep -Eq '(^|, )(lib)?python[0-9]'; then
    die "the package must not depend on a python3.x package with the bundled interpreter"
fi
# Expected library packages of this distribution: a missing name is only
# reported (the real check is ldd in test.sh), so that a renamed package
# does not stop the build.
for pkg in $EXPECTED_LIBS; do
    if ! printf '%s' "$DEPENDS" | grep -Eq "(^|, )${pkg//./\\.}( |,|\$)"; then
        echo "WARNING: expected dependency $pkg not found in Depends" >&2
    fi
done
# ---------------------------------------------------------------------------
# 10. Control file, checksums, build
# ---------------------------------------------------------------------------

log "Writing DEBIAN/control and md5sums"
INSTALLED_SIZE="$(du -sk --apparent-size --exclude=DEBIAN "$STAGE" | cut -f1)"
if [[ $BUNDLED_PYTHON -eq 1 ]]; then
    BUNDLED_LINE_SED="s|@BUNDLED_PYTHON_LINE@|It includes its own Python ${PBS_PYTHON_VERSION} in /opt/powerdns-admin/python.|"
else
    BUNDLED_LINE_SED="/@BUNDLED_PYTHON_LINE@/d"
fi
sed -e "$BUNDLED_LINE_SED" \
    -e "s|@VERSION@|${VERSION}|g" \
    -e "s|@UPSTREAM_VERSION@|${UPSTREAM_VERSION}|g" \
    -e "s|@MAINTAINER@|$(sed_escape "$MAINTAINER")|g" \
    -e "s|@INSTALLED_SIZE@|${INSTALLED_SIZE}|g" \
    -e "s|@DEPENDS@|$(sed_escape "$DEPENDS")|g" \
    "$D/control.in" > "$STAGE/DEBIAN/control"

(cd "$STAGE" && find . -path ./DEBIAN -prune -o -type f -print0 \
    | LC_ALL=C sort -z | xargs -0 md5sum | sed 's|  \./|  |') \
    > "$STAGE/DEBIAN/md5sums"
chmod 0644 "$STAGE/DEBIAN/md5sums"

log "Building $DEB_FILE"
rm -f "$DEB_FILE"
dpkg-deb --root-owner-group -Zxz --build "$STAGE" "$DEB_FILE"
dpkg-deb --info "$DEB_FILE"

log "Kept from node_modules"
(cd "$STAGE/opt/powerdns-admin/powerdnsadmin/static" && find node_modules -type f | sort)

log "Done: $DEB_FILE"
