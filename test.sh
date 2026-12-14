#!/usr/bin/env bash
# Install, run and remove the powerdns-admin package in a clean container.
#
# Run as root in a fresh container of the same distribution as the package,
# with the built .deb files mounted (systemd is not needed and not used):
#
#   docker run --rm -v "$PWD/out:/debs:ro" -v "$PWD/packaging:/packaging:ro" \
#     debian:trixie bash /packaging/test.sh /debs
#
#   docker run --rm -v "$PWD/out:/debs:ro" -v "$PWD/packaging:/packaging:ro" \
#     ubuntu:24.04 bash /packaging/test.sh /debs
#
# Same with debian:bookworm and ubuntu:22.04.
#
# The argument is a .deb file or a directory; in a directory, the package
# whose version names the container's codename is used
# (powerdns-admin_<upstream>-<rev>~<release tag>.<codename><N>_amd64.deb).
#
# Exit codes: 0 all checks passed, 1 at least one check failed,
#             2 usage or environment error.
#
# The application is started without systemd, with the user, working
# directory, environment and command lines read from the installed unit file,
# so the test runs exactly what the service runs.

set -euo pipefail

ARG="${1:-}"
APP_USER=powerdns-admin
APP_GROUP=powerdns-admin
APP_DIR=/opt/powerdns-admin
CONF_DIR=/etc/powerdns-admin
SECRETS="$CONF_DIR/secrets.env"
PW_FILE="$CONF_DIR/initial-admin-password"
INIT_TOOL=/usr/sbin/powerdns-admin-init
STATE_DIR=/var/lib/powerdns-admin
DB_FILE="$STATE_DIR/pda.db"
UNIT_FILE=/usr/lib/systemd/system/powerdns-admin.service
BASE_URL=http://127.0.0.1:9191
T=/tmp/pda-test
FAILS=0
GUNICORN_PID=""

pass()  { printf 'PASS  %s\n' "$*"; }
fail()  { printf 'FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
abort() { printf 'FAIL  %s (cannot continue)\n' "$*"; FAILS=$((FAILS + 1)); finish; }
usage() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
check() { # check "description" command...
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}

stop_gunicorn() {
    if [[ -n "$GUNICORN_PID" ]] && kill -0 "$GUNICORN_PID" 2>/dev/null; then
        kill -TERM "$GUNICORN_PID" 2>/dev/null || true
        for _ in $(seq 1 30); do
            kill -0 "$GUNICORN_PID" 2>/dev/null || break
            sleep 1
        done
        kill -KILL "$GUNICORN_PID" 2>/dev/null || true
    fi
    GUNICORN_PID=""
    # Leftover workers would keep userdel from removing the user at purge.
    # procps (pkill) is not in the base images, so walk /proc.
    local p
    for p in /proc/[0-9]*; do
        if [[ "$(stat -c %U "$p" 2>/dev/null)" == "$APP_USER" ]]; then
            echo "note: killing leftover process ${p#/proc/} of $APP_USER"
            kill -KILL "${p#/proc/}" 2>/dev/null || true
        fi
    done
}

finish() {
    stop_gunicorn
    echo
    if [[ $FAILS -eq 0 ]]; then
        echo "RESULT: all checks passed"
        exit 0
    fi
    echo "RESULT: $FAILS check(s) failed"
    exit 1
}

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

[[ $EUID -eq 0 ]] || usage "run as root"
[[ -n "$ARG" ]] || usage "usage: $0 /path/to/powerdns-admin_*.deb | /path/to/dir"
# shellcheck disable=SC1091
. /etc/os-release
CODENAME="${VERSION_CODENAME:-}"

if [[ -d "$ARG" ]]; then
    shopt -s nullglob
    candidates=("$ARG"/powerdns-admin_*~*."${CODENAME}"[0-9]*_amd64.deb)
    shopt -u nullglob
    [[ ${#candidates[@]} -eq 1 ]] \
        || usage "expected exactly one powerdns-admin_*~*.${CODENAME}N_amd64.deb in $ARG, found ${#candidates[@]}"
    DEB="${candidates[0]}"
else
    DEB="$ARG"
fi
[[ -f "$DEB" ]] || usage "$DEB not found"
DEB="$(readlink -f "$DEB")"
DEB_DIR="$(dirname "$DEB")"
echo "Testing $DEB on ${PRETTY_NAME:-unknown}"

rm -rf "$T"
mkdir -p "$T"
export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------------
# 1. Installation (no Recommends, so that Depends alone must be enough)
# ---------------------------------------------------------------------------

apt-get update >/dev/null
if apt-get install -y --no-install-recommends "$DEB" > "$T/install.log" 2>&1; then
    pass "apt-get install of $(basename "$DEB")"
else
    cat "$T/install.log"
    abort "apt-get install failed"
fi
PKG_VERSION="$(dpkg-query -W -f='${Version}' powerdns-admin)"
check "dpkg reports the package as installed" \
    sh -c "dpkg-query -W -f='\${Status}' powerdns-admin | grep -qx 'install ok installed'"

# ---------------------------------------------------------------------------
# 2. Files, user, permissions, secrets
# ---------------------------------------------------------------------------

check "system user $APP_USER exists" getent passwd "$APP_USER"
check "system group $APP_GROUP exists" getent group "$APP_GROUP"
check "user $APP_USER has no login shell" \
    sh -c "getent passwd $APP_USER | cut -d: -f7 | grep -Eq '(nologin|false)\$'"
check "unit file is installed" test -f "$UNIT_FILE"
check "service enabled (multi-user.target.wants symlink)" \
    test -L /etc/systemd/system/multi-user.target.wants/powerdns-admin.service

stat_is() { [[ "$(stat -c '%a %U %G' "$2")" == "$1" ]]; }
check "$SECRETS is 640 root:$APP_GROUP" stat_is "640 root $APP_GROUP" "$SECRETS"
check "$CONF_DIR/config.py is 640 root:$APP_GROUP" stat_is "640 root $APP_GROUP" "$CONF_DIR/config.py"
check "$STATE_DIR is 750 $APP_USER:$APP_GROUP" stat_is "750 $APP_USER $APP_GROUP" "$STATE_DIR"
check "SECRET_KEY is 64 hex characters" \
    grep -Eq "^SECRET_KEY='[0-9a-f]{64}'\$" "$SECRETS"
check "SALT is a bcrypt salt" \
    grep -Eq "^SALT='\\\$2b\\\$[0-9]{2}\\\$[./A-Za-z0-9]{22}'\$" "$SECRETS"
check "SECRET_KEY is not a published upstream default" \
    sh -c "! grep -Eq 'e951e5a1f4b94151b360f47edf596dd2|yLUMTIfl21FKJQpTkRQXCu' '$SECRETS'"

# Initial administrator account (postinst -> powerdns-admin-init)
check "$PW_FILE exists, 600 root:root" stat_is "600 root root" "$PW_FILE"
check "$PW_FILE names the user admin" grep -qx 'username: admin' "$PW_FILE"
ADMIN_PW="$(sed -n 's/^password: //p' "$PW_FILE" 2>/dev/null || true)"
if [[ ${#ADMIN_PW} -ge 24 ]]; then
    pass "generated password has ${#ADMIN_PW} characters (24 or more)"
else
    fail "generated password has 24 characters or more (got ${#ADMIN_PW})"
fi
if [[ -n "$ADMIN_PW" ]] && grep -qF -- "$ADMIN_PW" "$T/install.log"; then
    fail "password does not appear in the apt output"
else
    pass "password does not appear in the apt output"
fi
check "apt output says where the password is" grep -qF "$PW_FILE" "$T/install.log"
check "no temporary password file left" \
    sh -c "! ls '$CONF_DIR'/.initial-admin-password.* >/dev/null 2>&1"

# users=N, administrators=N, signup_enabled=True|False
init_state() { "$INIT_TOOL" --check 2>/dev/null | tr '\n' ' '; }
STATE_AFTER_INSTALL="$(init_state || true)"
echo "Database state: $STATE_AFTER_INSTALL"
check "database has exactly one user, an Administrator" \
    sh -c "printf '%s' '$STATE_AFTER_INSTALL' | grep -q 'users=1 administrators=1 '"
check "sign-up is disabled (effective setting)" \
    sh -c "printf '%s' '$STATE_AFTER_INSTALL' | grep -q 'signup_enabled=False'"

# ---------------------------------------------------------------------------
# 3. Interpreter and shared libraries (venv, and the bundled interpreter in
#    /opt/powerdns-admin/python on Debian 12 and Ubuntu 22.04)
# ---------------------------------------------------------------------------

VENV_PY_REAL="$(readlink -f "$APP_DIR/venv/bin/python")"
echo "venv interpreter: $VENV_PY_REAL"
# Supported range from upstream app-support.json (requires_python >=3.12,<3.15).
check "venv interpreter is Python 3.12 to 3.14" \
    "$APP_DIR/venv/bin/python" -I -c 'import sys; sys.exit(0 if (3, 12) <= sys.version_info[:2] <= (3, 14) else 1)'

if [[ -d "$APP_DIR/python" ]]; then
    check "venv is based on the bundled interpreter in $APP_DIR/python" \
        "$APP_DIR/venv/bin/python" -I -c "import sys; sys.exit(0 if sys.base_prefix == '$APP_DIR/python' else 1)"
    DEPENDS_FIELD="$(dpkg-query -W -f='${Depends}' powerdns-admin)"
    if printf '%s' "$DEPENDS_FIELD" | grep -Eq '(^|, )(lib)?python[0-9]'; then
        fail "package with a bundled interpreter does not depend on a python3.x package ($DEPENDS_FIELD)"
    else
        pass "package with a bundled interpreter does not depend on a python3.x package"
    fi
fi

: > "$T/ldd.log"
while IFS= read -r -d '' so; do
    ldd "$so" 2>&1 | sed "s|^|$so: |" >> "$T/ldd.log" || true
done < <(find "$APP_DIR" -type f \( -name '*.so' -o -name '*.so.*' \) -print0)
ldd "$VENV_PY_REAL" 2>&1 | sed "s|^|$VENV_PY_REAL: |" >> "$T/ldd.log" || true
if grep -q 'not found' "$T/ldd.log"; then
    grep 'not found' "$T/ldd.log"
    fail "every shared library of the interpreter and the venv resolves (ldd)"
else
    pass "every shared library of the interpreter and the venv resolves (ldd)"
fi

# ---------------------------------------------------------------------------
# Helpers to run commands like the systemd unit does
# ---------------------------------------------------------------------------

unit_values() { sed -n "s/^$1=//p" "$UNIT_FILE"; }
SVC_USER="$(unit_values User)"
SVC_GROUP="$(unit_values Group)"
SVC_WD="$(unit_values WorkingDirectory)"
SVC_UMASK="$(unit_values UMask)"
mapfile -t SVC_ENV       < <(unit_values Environment)
mapfile -t SVC_ENV_FILES < <(unit_values EnvironmentFile)
mapfile -t SVC_PRE       < <(unit_values ExecStartPre)
SVC_START="$(unit_values ExecStart)"

# Write a script that sets up the unit's environment, then execs $1.
# systemd applies Environment= first; EnvironmentFile= values override them.
make_runner() {
    local cmdline="$1" file="$2" e f
    {
        echo 'set -e'
        [[ -n "$SVC_UMASK" ]] && echo "umask $SVC_UMASK"
        for e in "${SVC_ENV[@]}"; do
            echo "export ${e%%=*}='${e#*=}'"
        done
        for f in "${SVC_ENV_FILES[@]}"; do
            if [[ "$f" == -* ]]; then
                f="${f#-}"
                echo "if [ -r '$f' ]; then set -a; . '$f'; set +a; fi"
            else
                echo "set -a; . '$f'; set +a"
            fi
        done
        echo "cd '$SVC_WD'"
        echo "exec $cmdline"
    } > "$file"
    chmod 0644 "$file"
}

# Run a runner script as the service user with an empty environment.
# runuser is part of util-linux, which is Essential on Debian and Ubuntu.
as_service() {
    runuser -u "$SVC_USER" -g "$SVC_GROUP" -- \
        env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME="$STATE_DIR" LANG=C.UTF-8 \
        sh "$@"
}

flask_cmd() { # flask_cmd "db current"
    make_runner "$APP_DIR/venv/bin/flask $1" "$T/flask.sh"
    as_service "$T/flask.sh"
}

# ---------------------------------------------------------------------------
# 4. Compiled modules load as the service user
# ---------------------------------------------------------------------------

make_runner "$APP_DIR/venv/bin/python -I -c 'import _cffi_backend, bcrypt, cryptography.hazmat.bindings._rust, lxml.etree, xmlsec, ldap, MySQLdb, psycopg, yaml, onelogin.saml2.auth; psycopg.pq.version()'" "$T/imports.sh"
if as_service "$T/imports.sh" > "$T/imports.log" 2>&1; then
    pass "compiled Python modules import (lxml, xmlsec, ldap, MySQLdb, psycopg/libpq, bcrypt, cryptography)"
else
    cat "$T/imports.log"
    fail "compiled Python modules import"
fi

# ---------------------------------------------------------------------------
# 5. Database created and migrated by postinst
# ---------------------------------------------------------------------------

check "SQLite database $DB_FILE exists" test -s "$DB_FILE"
check "database is owned by $APP_USER" sh -c "[ \"\$(stat -c %U '$DB_FILE')\" = '$APP_USER' ]"
if flask_cmd "db current" > "$T/dbcurrent.log" 2>&1 && grep -q '(head)' "$T/dbcurrent.log"; then
    pass "database is at the latest migration (flask db current shows head)"
else
    cat "$T/dbcurrent.log"
    fail "database is at the latest migration"
fi

# ---------------------------------------------------------------------------
# 6. postinst can run again without changing anything (idempotence)
# ---------------------------------------------------------------------------

SECRETS_SUM_BEFORE="$(sha256sum "$SECRETS")"
PW_SUM_BEFORE="$(sha256sum "$PW_FILE" 2>/dev/null || echo missing)"
if /var/lib/dpkg/info/powerdns-admin.postinst configure "$PKG_VERSION" > "$T/postinst2.log" 2>&1; then
    pass "postinst configure runs a second time (upgrade path)"
else
    cat "$T/postinst2.log"
    fail "postinst configure runs a second time (upgrade path)"
fi
# Same as a first installation ($2 empty) on a database that has users.
if /var/lib/dpkg/info/powerdns-admin.postinst configure > "$T/postinst3.log" 2>&1; then
    pass "postinst configure runs again as a first installation"
else
    cat "$T/postinst3.log"
    fail "postinst configure runs again as a first installation"
fi
check "first-installation run reports existing users and creates nothing" \
    grep -q 'already has users' "$T/postinst3.log"
check "secrets.env unchanged by the second run" \
    sh -c "[ \"\$(sha256sum '$SECRETS')\" = '$SECRETS_SUM_BEFORE' ]"
check "$SECRETS still 640 root:$APP_GROUP" stat_is "640 root $APP_GROUP" "$SECRETS"
check "$PW_FILE unchanged by the later runs" \
    sh -c "[ \"\$(sha256sum '$PW_FILE')\" = '$PW_SUM_BEFORE' ]"
check "$PW_FILE still 600 root:root" stat_is "600 root root" "$PW_FILE"
INIT_RC=0
"$INIT_TOOL" > "$T/init-manual.log" 2>&1 || INIT_RC=$?
if [[ $INIT_RC -eq 3 ]]; then
    pass "powerdns-admin-init by hand refuses a database with users (exit 3)"
else
    cat "$T/init-manual.log"
    fail "powerdns-admin-init by hand refuses a database with users (exit $INIT_RC, expected 3)"
fi
check "$PW_FILE unchanged by powerdns-admin-init" \
    sh -c "[ \"\$(sha256sum '$PW_FILE')\" = '$PW_SUM_BEFORE' ]"
STATE_AFTER_RERUNS="$(init_state || true)"
if [[ "$STATE_AFTER_RERUNS" == "$STATE_AFTER_INSTALL" ]]; then
    pass "accounts and sign-up setting unchanged by the later runs ($STATE_AFTER_RERUNS)"
else
    fail "accounts and sign-up setting unchanged (before: $STATE_AFTER_INSTALL, after: $STATE_AFTER_RERUNS)"
fi
if [[ -n "$ADMIN_PW" ]] && cat "$T"/postinst2.log "$T"/postinst3.log "$T"/init-manual.log \
        | grep -qF -- "$ADMIN_PW"; then
    fail "password does not appear in the output of the later runs"
else
    pass "password does not appear in the output of the later runs"
fi

# ---------------------------------------------------------------------------
# 7. Start the application with the unit's command lines
# ---------------------------------------------------------------------------

i=0
for pre in "${SVC_PRE[@]}"; do
    i=$((i + 1))
    make_runner "$pre" "$T/pre$i.sh"
    if as_service "$T/pre$i.sh" > "$T/pre$i.log" 2>&1; then
        pass "ExecStartPre: $pre"
    else
        cat "$T/pre$i.log"
        fail "ExecStartPre: $pre"
    fi
done

touch "$T/marker"
sleep 1
make_runner "$SVC_START" "$T/start.sh"
# exec in a subshell so that $! is the runuser process; runuser passes
# SIGTERM on to gunicorn when the test stops it.
( exec runuser -u "$SVC_USER" -g "$SVC_GROUP" -- \
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME="$STATE_DIR" LANG=C.UTF-8 \
    sh "$T/start.sh" ) > "$T/gunicorn.log" 2>&1 &
GUNICORN_PID=$!
echo "Started: $SVC_START (pid $GUNICORN_PID)"

VPY="$APP_DIR/venv/bin/python"
up=0
for _ in $(seq 1 60); do
    if ! kill -0 "$GUNICORN_PID" 2>/dev/null; then
        break
    fi
    if "$VPY" -I -c "import urllib.request,sys; urllib.request.urlopen('$BASE_URL/login', timeout=2)" 2>/dev/null; then
        up=1
        break
    fi
    sleep 1
done
if [[ $up -eq 1 ]]; then
    pass "gunicorn answers on $BASE_URL"
else
    cat "$T/gunicorn.log"
    abort "gunicorn did not answer on $BASE_URL within 60 s"
fi

# Listening on the loopback address only (port 9191 = 0x23E7).
if awk 'NR > 1 && $4 == "0A" { print $2 }' /proc/net/tcp /proc/net/tcp6 2>/dev/null \
        | grep -i ':23E7$' > "$T/listen.txt" \
   && ! grep -qivE '^(0100007F|00000000000000000000000001000000):23E7$' "$T/listen.txt" \
   && grep -qi '^0100007F:23E7$' "$T/listen.txt"; then
    pass "listens on the loopback addresses only, port 9191 ($(sort -u "$T/listen.txt" | wc -l) address(es))"
else
    cat "$T/listen.txt" 2>/dev/null || true
    fail "listens on the loopback addresses only, port 9191"
fi
# With IPv6 available, the service must also answer on [::1].
if [[ -e /proc/net/if_inet6 ]] && grep -q '^00000000000000000000000000000001 ' /proc/net/if_inet6; then
    check "answers on [::1]:9191" \
        sh -c "grep -qi '^00000000000000000000000001000000:23E7$' '$T/listen.txt'"
fi

# ---------------------------------------------------------------------------
# 8. HTTP checks: / and the generated assets
# ---------------------------------------------------------------------------

cat > "$T/http.py" <<'PY'
import posixpath
import re
import sys
import urllib.error
import urllib.request

base = sys.argv[1]
fails = 0


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


opener = urllib.request.build_opener(NoRedirect)


def get(path):
    try:
        resp = opener.open(base + path, timeout=15)
        return resp.status, resp.headers, resp.read()
    except urllib.error.HTTPError as err:
        return err.code, err.headers, err.read()


def report(ok, msg):
    global fails
    print(('PASS  ' if ok else 'FAIL  ') + msg)
    if not ok:
        fails += 1


status, _, _ = get('/')
report(status in (200, 302), 'GET / answers 200 or 302 (got %s)' % status)

status, _, body = get('/login')
report(status == 200, 'GET /login answers 200 (got %s)' % status)
html = body.decode('utf-8', 'replace')
assets = sorted(set(re.findall(r'(?:href|src)="(/static/generated/[^"]+)"', html)))
report(any(a.split('?')[0].endswith('.css') for a in assets)
       and any(a.split('?')[0].endswith('.js') for a in assets),
       'login page links generated CSS and JS: %s' % ', '.join(assets))

for asset in assets:
    status, headers, data = get(asset)
    report(status == 200 and len(data) > 1000,
           'GET %s answers 200 with content (%s, %d bytes)' % (asset, status, len(data)))
    path = asset.split('?')[0]
    if not path.endswith('.css') or status != 200:
        continue
    css = data.decode('utf-8', 'replace')
    refs = set()
    for ref in re.findall(r'''url\(\s*['"]?([^'")]+)''', css):
        ref = ref.strip()
        if ref.startswith(('data:', 'http:', 'https:', '//', '#')):
            continue
        ref = ref.split('#')[0].split('?')[0]
        if ref:
            refs.add(posixpath.normpath(posixpath.join(posixpath.dirname(path), ref)))
    for ref in sorted(refs):
        status, _, data = get(ref)
        report(status == 200 and len(data) > 0,
               'file referenced by %s: GET %s answers 200 (%s)' % (path, ref, status))

sys.exit(1 if fails else 0)
PY

run_py_checks() { # run_py_checks logname script args...
    local log="$T/$1.log"; shift
    if "$VPY" -I "$@" > "$log" 2>&1; then
        cat "$log"
    else
        cat "$log"
        FAILS=$((FAILS + $(grep -c '^FAIL' "$log" || true)))
        grep -q '^FAIL' "$log" || FAILS=$((FAILS + 1))
    fi
}

run_py_checks http "$T/http.py" "$BASE_URL"

# ---------------------------------------------------------------------------
# 8b. Sign-in with the generated account and closed sign-up, like a browser:
#     cookies kept, CSRF token taken from the form.
# ---------------------------------------------------------------------------

cat > "$T/auth.py" <<'PY'
import http.cookiejar
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

base, mode, pw_file = sys.argv[1], sys.argv[2], sys.argv[3]
fails = 0


def report(ok, msg):
    global fails
    print(('PASS  ' if ok else 'FAIL  ') + msg)
    if not ok:
        fails += 1


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def browser():
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        NoRedirect, urllib.request.HTTPCookieProcessor(jar))

    def call(path, form=None):
        data = urllib.parse.urlencode(form).encode() if form is not None else None
        try:
            resp = opener.open(urllib.request.Request(base + path, data=data),
                               timeout=60)
            return resp.status, resp.headers, resp.read().decode('utf-8', 'replace')
        except urllib.error.HTTPError as err:
            return err.code, err.headers, err.read().decode('utf-8', 'replace')
    return call


def csrf_token(html):
    match = re.search(r'name="_csrf_token"\s+value="([^"]+)"', html)
    return match.group(1) if match else None


creds = {}
with open(pw_file, encoding='utf-8') as fh:
    for line in fh:
        if line.startswith(('username: ', 'password: ')):
            key, value = line.rstrip('\n').split(': ', 1)
            creds[key] = value

if mode == 'login':
    call = browser()
    status, headers, _ = call('/admin/setting/pdns')
    report(status == 302 and '/login' in (headers.get('Location') or ''),
           'admin page redirects to /login before sign-in (got %s)' % status)

    status, _, html = call('/login')
    token = csrf_token(html)
    report(status == 200 and token is not None,
           'login form has a CSRF token (status %s)' % status)
    report('Create an account' not in html and '/register' not in html,
           'login page has no link to the registration page')

    status, _, html = call('/login', {
        '_csrf_token': token or '', 'username': creds.get('username', ''),
        'password': creds.get('password', ''), 'auth_method': 'LOCAL'})
    report(status == 302 and 'Invalid credentials' not in html,
           'POST /login with the generated credentials is accepted (got %s)' % status)

    status, _, html = call('/admin/setting/pdns')
    report(status == 200 and 'pdns_api_url' in html,
           'signed in as Administrator: /admin/setting/pdns answers 200 (got %s)' % status)

    # The check is real: a wrong password is refused (one attempt only, far
    # below the throttle limits).
    call2 = browser()
    _, _, html = call2('/login')
    status, _, html = call2('/login', {
        '_csrf_token': csrf_token(html) or '', 'username': creds.get('username', ''),
        'password': 'wrong-' + creds.get('password', ''), 'auth_method': 'LOCAL'})
    report(status != 302 and 'Invalid credentials' in html,
           'a wrong password is refused (got %s)' % status)

elif mode == 'register':
    call = browser()
    status, _, html = call('/register')
    report(status != 200 and 'name="rpassword"' not in html,
           'GET /register shows no registration form (got %s)' % status)
    # Token from the login form: same browser session, as a forged
    # submission would do.
    _, _, html = call('/login')
    status, _, html = call('/register', {
        '_csrf_token': csrf_token(html) or '', 'username': 'intruder',
        'password': 'Intruder-Passw0rd-123', 'rpassword': 'Intruder-Passw0rd-123',
        'firstname': 'In', 'lastname': 'Truder', 'email': 'intruder@example.org',
        'captcha': ''})
    report(status != 302, 'POST /register does not redirect to sign-in (got %s)' % status)
    print('note: POST /register answered %s' % status)

sys.exit(1 if fails else 0)
PY

run_py_checks auth-login "$T/auth.py" "$BASE_URL" login "$PW_FILE"

# The registration checks go last: with sign-up disabled, the upstream view
# returns nothing and Flask logs a traceback. Remember where
# that part of the log starts.
LOG_LINES_BEFORE_REGISTER="$(wc -l < "$T/gunicorn.log")"
run_py_checks auth-register "$T/auth.py" "$BASE_URL" register "$PW_FILE"
STATE_AFTER_REGISTER="$(init_state || true)"
if [[ "$STATE_AFTER_REGISTER" == "$STATE_AFTER_INSTALL" ]]; then
    pass "registration attempt created no account ($STATE_AFTER_REGISTER)"
else
    fail "registration attempt created no account (before: $STATE_AFTER_INSTALL, after: $STATE_AFTER_REGISTER)"
fi

# ---------------------------------------------------------------------------
# 9. Nothing written outside the state directory, no errors in the log
# ---------------------------------------------------------------------------

stop_gunicorn

find "$APP_DIR" "$CONF_DIR" -newer "$T/marker" > "$T/written.txt" 2>/dev/null || true
if [[ -s "$T/written.txt" ]]; then
    cat "$T/written.txt"
    fail "no file written under $APP_DIR or $CONF_DIR at run time"
else
    pass "no file written under $APP_DIR or $CONF_DIR at run time"
fi
head -n "$LOG_LINES_BEFORE_REGISTER" "$T/gunicorn.log" > "$T/gunicorn-main.log"
tail -n +"$((LOG_LINES_BEFORE_REGISTER + 1))" "$T/gunicorn.log" > "$T/gunicorn-register.log"
if grep -Eq 'Traceback|Permission denied|Read-only file system' "$T/gunicorn-main.log"; then
    grep -E -B2 -A8 'Traceback|Permission denied|Read-only file system' "$T/gunicorn-main.log" | head -n 60
    fail "gunicorn log has no traceback or permission error"
else
    pass "gunicorn log has no traceback or permission error"
fi
# Registration part: the only traceback allowed is the known upstream one
# (view "index.register" returns None when sign-up is disabled).
REG_TB="$(grep -c 'Traceback' "$T/gunicorn-register.log" || true)"
REG_KNOWN="$(grep -c 'did not return a valid response' "$T/gunicorn-register.log" || true)"
if grep -Eq 'Permission denied|Read-only file system' "$T/gunicorn-register.log" \
   || [[ "$REG_TB" -gt "$REG_KNOWN" ]]; then
    grep -E -B2 -A12 'Traceback|Permission denied|Read-only file system' "$T/gunicorn-register.log" | head -n 80
    fail "registration attempts caused no unexpected error in the log"
else
    pass "registration attempts caused no unexpected error in the log ($REG_TB known upstream traceback(s))"
fi

# ---------------------------------------------------------------------------
# 9b. pda-import-config with a Docker environment, called by its former
#     name pda-import-docker-env (symbolic link), on a copy of the
#     configuration directory
# ---------------------------------------------------------------------------

check "pda-import-docker-env is a link to pda-import-config" \
    sh -c "[ \"\$(readlink /usr/sbin/pda-import-docker-env)\" = pda-import-config ]"

IMP="$T/import-conf"
rm -rf "$IMP"; mkdir -p "$IMP"
cp -a "$SECRETS" "$CONF_DIR/config.py" "$IMP/"
cat > "$T/docker.env" <<'EOF'
# environment of a Docker container (docker run --env-file format)
SECRET_KEY=0123456789abcdef0123456789abcdef-from-docker
SALT=$2b$12$abcdefghijklmnopqrstuu
SQLALCHEMY_DATABASE_URI=sqlite:////data/powerdns-admin.db
SIGNUP_ENABLED=true
PDNS_API_KEY=pdns-api-key-from-docker
GUNICORN_WORKERS=4
FLASK_CONF=/app/configs/docker_config.py
EOF
IMP_SUMS_BEFORE="$(cd "$IMP" && sha256sum secrets.env config.py)"
IMP_RC=0
/usr/sbin/pda-import-docker-env --dry-run --conf-dir "$IMP" "$T/docker.env" \
    > "$T/import-dry.log" 2>&1 || IMP_RC=$?
check "pda-import-docker-env --dry-run exits 0" test "$IMP_RC" -eq 0
check "dry run writes nothing" \
    sh -c "[ \"\$(cd '$IMP' && sha256sum secrets.env config.py)\" = '$IMP_SUMS_BEFORE' ]"
check "dry run masks the secrets" \
    sh -c "! grep -Eq 'from-docker|abcdefghijklmnopqrstuu' '$T/import-dry.log'"
IMP_RC=0
/usr/sbin/pda-import-docker-env --conf-dir "$IMP" "$T/docker.env" \
    > "$T/import1.log" 2>&1 || IMP_RC=$?
/usr/sbin/pda-import-docker-env --conf-dir "$IMP" "$T/docker.env" \
    > "$T/import2.log" 2>&1 || IMP_RC=$((IMP_RC + $?))
if [[ $IMP_RC -eq 0 ]]; then
    pass "pda-import-docker-env writes (run twice)"
else
    cat "$T/import1.log" "$T/import2.log"
    fail "pda-import-docker-env writes (run twice)"
fi
check "import: SECRET_KEY replaced, one line only" \
    sh -c "[ \"\$(grep -c '^SECRET_KEY=' '$IMP/secrets.env')\" = 1 ] && grep -qx \"SECRET_KEY='0123456789abcdef0123456789abcdef-from-docker'\" '$IMP/secrets.env'"
check "import: SALT written with its \$ signs" \
    grep -qxF "SALT='\$2b\$12\$abcdefghijklmnopqrstuu'" "$IMP/secrets.env"
check "import: PDNS_API_KEY in secrets.env" \
    grep -qxF "PDNS_API_KEY='pdns-api-key-from-docker'" "$IMP/secrets.env"
check "import: container SQLite URI not imported" \
    sh -c "! grep -q '/data/powerdns-admin.db' '$IMP/secrets.env' '$IMP/config.py'"
check "import: FLASK_CONF and GUNICORN_WORKERS not imported" \
    sh -c "! grep -Eq '^[[:space:]]*(FLASK_CONF|GUNICORN_WORKERS)[[:space:]]*=' '$IMP/secrets.env' '$IMP/config.py'"
check "import: one imported block in config.py, SIGNUP_ENABLED = True" \
    sh -c "[ \"\$(grep -c '^# BEGIN settings imported by pda-import-config' '$IMP/config.py')\" = 1 ] && grep -qx 'SIGNUP_ENABLED = True' '$IMP/config.py'"
check "import: config.py is still valid Python" \
    "$VPY" -I -c "import sys; compile(open(sys.argv[1]).read(), sys.argv[1], 'exec')" "$IMP/config.py"
check "import: files stay 640 root:$APP_GROUP, backups written" \
    sh -c "[ \"\$(stat -c '%a %U %G' '$IMP/secrets.env')\" = '640 root $APP_GROUP' ] && ls '$IMP'/secrets.env.before-import.* >/dev/null"
check "import: secrets not shown on screen" \
    sh -c "! grep -Eq 'from-docker|abcdefghijklmnopqrstuu' '$T/import1.log' '$T/import2.log'"
check "import: the real $CONF_DIR was not touched" \
    sh -c "! ls '$CONF_DIR'/*.before-import.* >/dev/null 2>&1"

# ---------------------------------------------------------------------------
# 9c. pda-import-config with a manual installation: a systemd unit as in the
#     upstream gunicorn + nginx example, and a configuration file derived
#     from configs/development.py. The file must be parsed, never run.
# ---------------------------------------------------------------------------

OLD="$T/old-install"
rm -rf "$OLD" "$T/executed"
mkdir -p "$OLD/configs" "$OLD/powerdnsadmin" "$OLD/instance"
cat > "$OLD/configs/production.py" <<EOF
import os
import urllib.parse

SALT = '\$2b\$12\$abcdefghijklmnopqrstuu'
SECRET_KEY = 'fedcba9876543210fedcba9876543210-xyzzy'
BIND_ADDRESS = '0.0.0.0'
PORT = 9191
SERVER_EXTERNAL_SSL = os.getenv('SERVER_EXTERNAL_SSL', None)
SQLA_DB_USER = 'pda'
SQLA_DB_PASSWORD = 'p@ss:word-xyzzy'
SQLA_DB_HOST = '127.0.0.1'
SQLA_DB_NAME = 'pda'
SQLALCHEMY_TRACK_MODIFICATIONS = True
SESSION_TYPE = 'sqlalchemy'
SQLALCHEMY_DATABASE_URI = 'mysql://{}:{}@{}/{}'.format(
    urllib.parse.quote_plus(SQLA_DB_USER),
    urllib.parse.quote_plus(SQLA_DB_PASSWORD),
    SQLA_DB_HOST,
    SQLA_DB_NAME
)
SAML_ENABLED = False
LDAP_ENABLED = True
TESTING = True
open('$T/executed', 'w').write('the configuration file was run')
if os.path.exists('/nonexistent'):
    SIGNUP_ENABLED = True
MAIL_SERVER = os.environ['PDA_TEST_MAIL_SERVER']
EOF
cat > "$T/old-unit.txt" <<EOF
# $OLD/powerdns-admin.service
[Unit]
Description=PowerDNS-Admin
Requires=powerdns-admin.socket

[Service]
Type=notify
User=pdnsa
Group=pdnsa
WorkingDirectory=$OLD
RuntimeDirectory=powerdns-admin
ExecStart=/usr/local/bin/gunicorn --bind unix:/run/powerdns-admin/socket 'powerdnsadmin:create_app()'

# $OLD/override.conf
[Service]
Environment="FLASK_CONF=../configs/production.py"
Environment=PDA_TEST_MAIL_SERVER=mail.example.org

# $OLD/powerdns-admin.socket
[Socket]
ListenStream=/run/powerdns-admin/socket
EOF
rm -rf "$IMP"; mkdir -p "$IMP"
cp -a "$SECRETS" "$CONF_DIR/config.py" "$IMP/"
IMP_SUMS_BEFORE="$(cd "$IMP" && sha256sum secrets.env config.py)"
IMP_RC=0
/usr/sbin/pda-import-config --dry-run --conf-dir "$IMP" --from-unit "$T/old-unit.txt" \
    > "$T/import-host-dry.log" 2>&1 || IMP_RC=$?
check "pda-import-config --from-unit --dry-run exits 0" test "$IMP_RC" -eq 0
check "host dry run writes nothing" \
    sh -c "[ \"\$(cd '$IMP' && sha256sum secrets.env config.py)\" = '$IMP_SUMS_BEFORE' ]"
check "host dry run finds the file named by FLASK_CONF" \
    grep -qF "$OLD/configs/production.py" "$T/import-host-dry.log"
check "host dry run reports the old socket" \
    grep -qF 'unix:/run/powerdns-admin/socket' "$T/import-host-dry.log"
check "host dry run masks the secrets" \
    sh -c "! grep -Eq 'xyzzy|abcdefghijklmnopqrstuu|p%40ss' '$T/import-host-dry.log'"
check "host dry run reports the statements it did not run" \
    grep -q 'statement not run' "$T/import-host-dry.log"
IMP_RC=0
/usr/sbin/pda-import-config --conf-dir "$IMP" --from-unit "$T/old-unit.txt" \
    > "$T/import-host.log" 2>&1 || IMP_RC=$?
if [[ $IMP_RC -eq 0 ]]; then
    pass "pda-import-config --from-unit writes"
else
    cat "$T/import-host.log"
    fail "pda-import-config --from-unit writes"
fi
check "configuration file was parsed, not run" test ! -e "$T/executed"
check "host import: SECRET_KEY from the file" \
    grep -qxF "SECRET_KEY='fedcba9876543210fedcba9876543210-xyzzy'" "$IMP/secrets.env"
check "host import: SALT from the file" \
    grep -qxF "SALT='\$2b\$12\$abcdefghijklmnopqrstuu'" "$IMP/secrets.env"
check "host import: URI computed from .format() and quote_plus()" \
    grep -qxF "SQLALCHEMY_DATABASE_URI='mysql://pda:p%40ss%3Aword-xyzzy@127.0.0.1/pda'" "$IMP/secrets.env"
check "host import: LDAP_ENABLED = True in config.py" \
    grep -qx 'LDAP_ENABLED = True' "$IMP/config.py"
check "host import: os.environ[] resolved from the unit" \
    grep -qx "MAIL_SERVER = 'mail.example.org'" "$IMP/config.py"
check "host import: TESTING, BIND_ADDRESS, PORT and SQLA_DB_* not imported" \
    sh -c "! sed -n '/^# BEGIN settings imported/,\$p' '$IMP/config.py' | grep -Eq '^(TESTING|BIND_ADDRESS|PORT|SQLA_DB_[A-Z]+)[[:space:]]*=' && ! grep -Eq '^(TESTING|BIND_ADDRESS|PORT|SQLA_DB_[A-Z]+)=' '$IMP/secrets.env'"
check "host import: name set inside an if block not imported" \
    sh -c "! grep -q '^SIGNUP_ENABLED = True' '$IMP/config.py'"
check "host import: config.py is still valid Python" \
    "$VPY" -I -c "import sys; compile(open(sys.argv[1]).read(), sys.argv[1], 'exec')" "$IMP/config.py"
check "host import: secrets not shown on screen" \
    sh -c "! grep -Eq 'xyzzy|abcdefghijklmnopqrstuu|p%40ss' '$T/import-host.log'"
check "host import: the real $CONF_DIR was not touched" \
    sh -c "! ls '$CONF_DIR'/*.before-import.* >/dev/null 2>&1"
cat > "$OLD/configs/sqlite.py" <<'EOF'
SECRET_KEY = 'short'
SQLALCHEMY_DATABASE_URI = 'sqlite:///pdns.db'
EOF
touch "$OLD/instance/pdns.db"
IMP_RC=0
/usr/sbin/pda-import-config --dry-run --conf-dir "$IMP" --from-config "$OLD/configs/sqlite.py" \
    > "$T/import-sqlite.log" 2>&1 || IMP_RC=$?
check "SQLite dry run exits 0" test "$IMP_RC" -eq 0
check "SQLite dry run finds the file in instance/" \
    grep -qF "$OLD/instance/pdns.db: found" "$T/import-sqlite.log"
check "SQLite dry run refuses a short SECRET_KEY" \
    grep -q 'shorter than 32 characters' "$T/import-sqlite.log"

# ---------------------------------------------------------------------------
# 10. apt-get remove keeps data, configuration, secrets and user
# ---------------------------------------------------------------------------

if apt-get remove -y powerdns-admin > "$T/remove.log" 2>&1; then
    pass "apt-get remove"
else
    cat "$T/remove.log"
    abort "apt-get remove failed"
fi
check "after remove: package state is config-files" \
    sh -c "dpkg-query -W -f='\${Status}' powerdns-admin | grep -qx 'deinstall ok config-files'"
check "after remove: $APP_DIR is gone" test ! -e "$APP_DIR"
check "after remove: unit file is gone" test ! -e "$UNIT_FILE"
check "after remove: administration tools are gone" \
    sh -c "! ls /usr/sbin/powerdns-admin-init /usr/sbin/powerdns-admin-flask /usr/sbin/pda-import-config /usr/sbin/pda-import-docker-env /usr/lib/powerdns-admin >/dev/null 2>&1"
check "after remove: database kept" test -s "$DB_FILE"
check "after remove: secrets kept" test -s "$SECRETS"
check "after remove: initial password file kept" test -s "$PW_FILE"
check "after remove: config.py kept" test -s "$CONF_DIR/config.py"
check "after remove: user kept" getent passwd "$APP_USER"
if grep -qi 'warning' "$T/remove.log"; then
    grep -i 'warning' "$T/remove.log"
    fail "after remove: no dpkg warning (for example a directory not empty)"
else
    pass "after remove: no dpkg warning"
fi

# ---------------------------------------------------------------------------
# 11. apt-get purge leaves nothing behind
# ---------------------------------------------------------------------------

if apt-get purge -y powerdns-admin > "$T/purge.log" 2>&1; then
    pass "apt-get purge"
else
    cat "$T/purge.log"
    abort "apt-get purge failed"
fi
check "after purge: package unknown to dpkg" \
    sh -c "! dpkg-query -W -f='\${Status}' powerdns-admin 2>/dev/null | grep -q installed"
check "after purge: $PW_FILE is gone" test ! -e "$PW_FILE"
check "after purge: $CONF_DIR is gone" test ! -e "$CONF_DIR"
check "after purge: $STATE_DIR is gone" test ! -e "$STATE_DIR"
check "after purge: $APP_DIR is gone" test ! -e "$APP_DIR"
check "after purge: user removed" sh -c "! getent passwd $APP_USER"
check "after purge: group removed" sh -c "! getent group $APP_GROUP"
check "after purge: enable symlink removed" \
    test ! -e /etc/systemd/system/multi-user.target.wants/powerdns-admin.service

find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path "$T" -o -path "$DEB_DIR" -o -path /packaging \) -prune \
    -o \( -name '*powerdns-admin*' -o -name '*powerdnsadmin*' \) -print > "$T/leftovers.txt" 2>/dev/null || true
if [[ -s "$T/leftovers.txt" ]]; then
    cat "$T/leftovers.txt"
    fail "after purge: no file or directory named after the package left"
else
    pass "after purge: no file or directory named after the package left"
fi

finish
