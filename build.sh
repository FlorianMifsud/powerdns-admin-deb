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
# The script installs the build dependencies, a verified Node.js 24 and Yarn
# (through Corepack), creates the Python virtual environment directly at
# /opt/powerdns-admin/venv (its scripts embed that path), builds the web
# assets, removes what is not needed at run time and produces
# /out/powerdns-admin_<version>_amd64.deb.
#
# Optional environment variables:
#   DEB_REVISION       Debian revision, default 1
#   DISTRO_REVISION    number after the distribution suffix, default 1
#                      (version = <upstream>-<DEB_REVISION>~<distro><DISTRO_REVISION>)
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

case "$DISTRO" in
    trixie) PYVER=3.13 ;;   # Debian 13
    noble)  PYVER=3.12 ;;   # Ubuntu 24.04
    *) die "usage: $0 trixie|noble" ;;
esac

[[ $EUID -eq 0 ]] || die "run as root (inside the build container)"
[[ -f "$SRC/powerdnsadmin/__init__.py" ]] || die "upstream source not found in $SRC"
[[ -f "$PACKAGING/debian/control.in" ]] || die "packaging files not found in $PACKAGING"
mkdir -p "$OUT"

# Refuse to build a trixie package in a noble container and vice versa: the
# venv is tied to the Python minor version of the build system.
# shellcheck disable=SC1091
. /etc/os-release
[[ "${VERSION_CODENAME:-}" == "$DISTRO" ]] \
    || die "this container is '${VERSION_CODENAME:-unknown}', expected '$DISTRO'"

UPSTREAM_VERSION="$(tr -d '[:space:]' < "$SRC/powerdnsadmin/VERSION")"
[[ "$UPSTREAM_VERSION" =~ ^[0-9][0-9A-Za-z.+~-]*$ ]] \
    || die "unexpected upstream version '$UPSTREAM_VERSION'"
VERSION="${UPSTREAM_VERSION}-${DEB_REVISION}~${DISTRO}${DISTRO_REVISION}"
DEB_FILE="$OUT/powerdns-admin_${VERSION}_amd64.deb"

# upstream create_app() loads powerdnsadmin/docker_config.py instead of
# default_config.py when that file exists (powerdnsadmin/__init__.py:45).
[[ ! -e "$SRC/powerdnsadmin/docker_config.py" ]] \
    || die "powerdnsadmin/docker_config.py exists in the source, refusing to package it"

log "Building powerdns-admin $VERSION for $DISTRO (Python $PYVER)"

rm -rf "$WORK"
mkdir -p "$WORK"

# ---------------------------------------------------------------------------
# 1. Build dependencies (compilers and -dev packages for the Python wheels
#    that are built from source: mysqlclient, python-ldap, lxml, xmlsec)
# ---------------------------------------------------------------------------

log "Installing build dependencies"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
    build-essential dpkg-dev pkg-config \
    ca-certificates curl xz-utils gpgv \
    "python${PYVER}" "python${PYVER}-dev" "python${PYVER}-venv" \
    libffi-dev libssl-dev \
    libldap-dev libsasl2-dev \
    libmariadb-dev libmariadb-dev-compat \
    libpq-dev \
    libxml2-dev libxslt1-dev libxmlsec1-dev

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

log "Creating the virtual environment in $APP/venv"
"python${PYVER}" -m venv "$APP/venv"
VPY="$APP/venv/bin/python"
[[ "$("$VPY" -c 'import sys; print("%d.%d" % sys.version_info[:2])')" == "$PYVER" ]] \
    || die "venv Python is not $PYVER"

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
# 7. Byte-compile, so that nothing tries to write __pycache__ under /opt at
#    run time (the directory is read-only for the service).
# ---------------------------------------------------------------------------

log "Byte-compiling"
"$VPY" -I -m compileall -q -j 0 "$APP/powerdnsadmin" "$APP/migrations" "$APP"/*.py
# Some third-party packages carry files that do not compile (templates,
# test data); that is harmless.
"$VPY" -I -m compileall -q -j 0 "$APP/venv/lib" >/dev/null || true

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
# of a Docker container's environment. The import tool keeps a plain
# "python3" shebang in the repository (it also runs on a Docker host); in
# the package it uses the interpreter of the private venv in isolated mode,
# because the package does not depend on /usr/bin/python3.
install -D -m 0755 "$D/powerdns-admin-init"   "$STAGE/usr/sbin/powerdns-admin-init"
install -D -m 0755 "$D/powerdns-admin-flask"  "$STAGE/usr/sbin/powerdns-admin-flask"
install -D -m 0755 "$D/run-as-app"            "$STAGE/usr/lib/powerdns-admin/run-as-app"
install -D -m 0644 "$D/pda-init-admin.py"     "$STAGE/usr/lib/powerdns-admin/pda-init-admin.py"
TOOL_SRC="$PACKAGING/tools/pda-import-docker-env"
[[ "$(head -n 1 "$TOOL_SRC")" == '#!/usr/bin/env python3' ]] \
    || die "unexpected first line in $TOOL_SRC"
install -d "$STAGE/usr/sbin"
{
    echo "#!$APP/venv/bin/python3 -I"
    tail -n +2 "$TOOL_SRC"
} > "$STAGE/usr/sbin/pda-import-docker-env"
chmod 0755 "$STAGE/usr/sbin/pda-import-docker-env"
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
gzip -9n < "$WORK/CHANGELOG.md" > "$DOC/changelog.gz"

if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    CHANGELOG_DATE="$(LC_ALL=C date -u -R -d "@${SOURCE_DATE_EPOCH}")"
else
    CHANGELOG_DATE="$(LC_ALL=C date -u -R)"
fi
sed -e "s|@VERSION@|${VERSION}|g" \
    -e "s|@UPSTREAM_VERSION@|${UPSTREAM_VERSION}|g" \
    -e "s|@DISTRO@|${DISTRO}|g" \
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
#    Shared libraries are found by dpkg-shlibdeps on every ELF object of the
#    venv, which gives the exact package names of this distribution
#    (libldap2, libmariadb3, libxmlsec1t64...). Libraries bundled inside
#    manylinux wheels (*.libs directories) are passed with -l and ignored.
#    Added by hand: things that are not ELF links.
#      python3.X              interpreter the venv points to
#      libpq5                 loaded by psycopg 3 with ctypes at run time
#      libxmlsec1t64-openssl  xmlsec crypto backend, may be loaded dynamically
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

SHLIB_DEPENDS="$(cd "$SHLIB_DIR" && dpkg-shlibdeps -O --ignore-missing-info \
    "${LIB_ARGS[@]}" "${ELF_OBJECTS[@]}" 2>"$WORK/shlibdeps.log" \
    | sed -n 's/^shlibs:Depends=//p')" \
    || { cat "$WORK/shlibdeps.log" >&2; die "dpkg-shlibdeps failed"; }
[[ -n "$SHLIB_DEPENDS" ]] || { cat "$WORK/shlibdeps.log" >&2; die "dpkg-shlibdeps found nothing"; }

MANUAL_DEPENDS="python${PYVER}, libpq5, libxmlsec1t64-openssl, adduser, init-system-helpers"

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

# ---------------------------------------------------------------------------
# 10. Control file, checksums, build
# ---------------------------------------------------------------------------

log "Writing DEBIAN/control and md5sums"
INSTALLED_SIZE="$(du -sk --apparent-size --exclude=DEBIAN "$STAGE" | cut -f1)"
sed -e "s|@VERSION@|${VERSION}|g" \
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
