# Moving a manual PowerDNS-Admin installation to the Debian/Ubuntu package

> **Verified on 2026-12-14** with package 2026.11.3-2 on Debian 13: an installation made by hand from the upstream pages (virtual environment, `configs/production.py`, the gunicorn socket unit and nginx, SQLite) was migrated by following this guide step by step. The existing account and API key kept working. The MySQL/MariaDB, PostgreSQL, Apache, uWSGI, mod_wsgi and supervisord variants are written from the upstream documentation and have not been run.

This guide moves a PowerDNS-Admin installation made by hand from the
upstream wiki (`git clone`, a Python virtual environment, a configuration
file such as `configs/production.py`, then gunicorn, uWSGI, mod_wsgi,
supervisord or `run.py`) to the `powerdns-admin` apt package on the same
host. Users, zones, accounts, API keys, history and settings are kept.

Commands are run as root. `OLD` is the directory of the old installation.
The upstream Debian/Ubuntu page uses `/opt/web/powerdns-admin`; the Apache
and systemd example pages use `/opt/powerdns-admin`:

```sh
OLD=/opt/web/powerdns-admin
```

If your old installation is in `/opt/powerdns-admin`, read step 6 before
installing anything: the package uses that same directory.

## 1. What changes

| | Manual installation (upstream wiki) | apt package |
|---|---|---|
| Application directory | `/opt/web/powerdns-admin` or `/opt/powerdns-admin`, a git checkout | `/opt/powerdns-admin`, managed by dpkg |
| Python | a venv you created (`venv/` or `flask/`) with the host's Python | a venv in the package, Python 3.12 or 3.13 (see README) |
| Runs as | the user of your unit: `pdnsa`, `powerdnsadmin`, `www-data`, `pdnsadmin`, or root if `User=` is missing | system user `powerdns-admin` |
| Listens on | gunicorn examples: Unix socket `/run/powerdns-admin/socket`; `run.py`: `BIND_ADDRESS:PORT` from the configuration (`0.0.0.0:9191` in `configs/development.py`); uWSGI: its own socket | `127.0.0.1:9191` only (`/etc/powerdns-admin/gunicorn.conf.py`) |
| Settings | the file named by `FLASK_CONF` (often `configs/production.py`) or by `create_app(config=...)`, plus `Environment=` lines | `/etc/powerdns-admin/config.py` and the environment file `/etc/powerdns-admin/secrets.env` |
| Database | whatever `SQLALCHEMY_DATABASE_URI` says | SQLite `/var/lib/powerdns-admin/pda.db` by default, or your MySQL/MariaDB/PostgreSQL |
| Static files behind nginx | `$OLD/powerdnsadmin/static/` | `/opt/powerdns-admin/powerdnsadmin/static/`, prebuilt |
| Migrations | `flask db upgrade` by hand | at each package upgrade and each service start |
| Updates | `git pull`, `pip install`, `yarn install`, `flask assets build` | `apt upgrade` |
| systemd unit | `/etc/systemd/system/powerdns-admin.service` (+ `.socket`) | `/usr/lib/systemd/system/powerdns-admin.service` |
| Logs | `journalctl -u powerdns-admin`, supervisord or uWSGI log files | `journalctl -u powerdns-admin` |
| Sign-up | on, unless changed in the web interface | off by default (`SIGNUP_ENABLED = False` in `config.py`) |

Sign-up: the package default only applies when the database holds no saved
value. If sign-up was ever saved in **Settings > Authentication**, the saved
value is kept. Otherwise sign-up is now off. Turn it on again in the web
interface if you need it.

Local changes to the code of the old checkout are not carried over: the
package ships the upstream release unchanged. `git -C "$OLD" status --short`
lists them.

## 2. Find the existing installation

While the old service runs:

```sh
systemctl list-unit-files | grep -Ei 'powerdns|pdns'
ps -eo pid,user,args | grep -E 'gunicorn|run\.py|uwsgi|powerdnsadmin' | grep -v grep
ss -lxnp | grep -i powerdns          # Unix sockets
ss -ltnp | grep -E ':9191 |python|gunicorn'
ls /etc/supervisor.d/ /etc/supervisor/conf.d/ /etc/uwsgi/apps-enabled/ 2>/dev/null
grep -rlE 'powerdns|pdns' /etc/nginx/ /etc/apache2/ 2>/dev/null
```

What the upstream examples set up, so you know what to look for:

| Upstream page (`docs/wiki/`) | Service | User | Listens on | Settings |
|---|---|---|---|---|
| `install/Running-PowerDNS-Admin-on-Ubuntu-or-Debian.md` | none (`./run.py` by hand) | your shell user | `BIND_ADDRESS:PORT` | `export FLASK_CONF=../configs/production.py` |
| `install/Running-PowerDNS-Admin-as-a-service-(Systemd).md` | `powerdns-admin.service`, runs `flask/bin/python run.py` | `powerdnsadmin` | `BIND_ADDRESS:PORT` | no `FLASK_CONF` in the unit |
| `web-server/Running-PowerDNS-Admin-with-Systemd-Gunicorn-and-Nginx.md` | `powerdns-admin.service` + `powerdns-admin.socket`, `/usr/local/bin/gunicorn` | `pdnsa` | `unix:/run/powerdns-admin/socket` | `Environment="FLASK_CONF=../configs/production.py"` added with `systemctl edit` |
| `web-server/Running-PowerDNS-Admin-with-Systemd,-Gunicorn-and-Apache.md` | same, `/usr/bin/gunicorn-3.6`, directory `/opt/powerdns-admin` | `pdnsa` | `unix:/run/powerdns-admin/socket` | `create_app(config='config.py')` |
| `web-server/Systemd-example.md` | same, plus `/etc/tmpfiles.d/powerdns-admin.conf` | `pdnsa` (`/run/powerdns-admin` owned by `pdns`) | `unix:/run/powerdns-admin/socket` | `create_app(config='config.py')` |
| `web-server/Supervisord-example.md` | supervisord program `powerdnsadmin` in `/etc/supervisor.d/powerdnsadmin.conf` | the supervisord user | `BIND_ADDRESS:PORT` (`run.py`) | none in the example |
| `web-server/uWSGI-example.md` | an `.ini` in `/etc/uwsgi/apps-enabled/`, mounted on `/pdns` | `www-data` | `/run/uwsgi/app/%n/%n.socket` | none in the example |
| `web-server/WSGI-Apache-example.md` | Apache `mod_wsgi`, `WSGIDaemonProcess` | `pdnsadmin` | inside Apache | none in the example |

Two things about the configuration file:

- A relative path is resolved from the `powerdnsadmin/` directory of the
  application, not from the working directory. `FLASK_CONF=../configs/production.py`
  therefore means `$OLD/configs/production.py`, and
  `create_app(config='config.py')` means `$OLD/powerdnsadmin/config.py`.
- When the service was started by hand or by supervisord, read its
  environment from the running process (it contains secrets, do not paste
  it anywhere):

  ```sh
  tr '\0' '\n' < /proc/PID/environ | grep -E '^(FLASK_CONF|SECRET_KEY|SALT|SQLALCHEMY|DATABASE_|PDNS_)' | cut -d= -f1
  ```

## 3. Versions

Find the version of the old installation:

```sh
cat "$OLD/powerdnsadmin/VERSION" 2>/dev/null || cat "$OLD/VERSION"
git -C "$OLD" describe --tags
```

(The version file moved from `VERSION` to `powerdnsadmin/VERSION` in
2026.08.1.) The package version is shown by `apt policy powerdns-admin`;
the part before the first `-` is the upstream version.

Find the schema revision of the database. It is stored in the table
`alembic_version`:

```sh
# SQLite (FILE is the database file, see step 2 and step 7)
"$OLD/venv/bin/python" -I -c 'import sqlite3, sys; print(sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True).execute("SELECT version_num FROM alembic_version").fetchone()[0])' FILE
# MySQL / MariaDB
mysql -N -e 'SELECT version_num FROM alembic_version' DBNAME
# PostgreSQL
psql -At -c 'SELECT version_num FROM alembic_version' DBNAME
```

Use `flask/bin/python` instead of `venv/bin/python` if your virtual
environment has that name.

- **Same version**: nothing special.
- **Old installation older than the package**: the package upgrades the
  schema on its first start. This cannot be undone: keep the backup from
  step 6 if you may need to go back.
- **Old installation newer than the package**: after installing the
  package, the revision must appear in
  `ls /opt/powerdns-admin/migrations/versions/ | grep REVISION`. If it does
  not, `flask db upgrade` fails: wait for a package of the same or a newer
  version. Schema downgrades are not supported.
- **No `alembic_version` table**: the database was not created by
  `flask db upgrade`. Stop here; this guide does not cover it.

### Very old installations

Python 3.10 and 3.11 were dropped in upstream 0.6.0, and 0.5.1 was the last
release that supported them (upstream `CHANGELOG.md`). An installation that
still runs on Python 3.8 to 3.11 is therefore 0.5.1 or older. The Python
version itself does not matter for the move: the package brings its own
Python, and the database does not depend on it.

What is known:

- The package applies the upstream migrations from the database revision
  to the newest one. The chain starts at `787bdba9e147` (`init_db`) and
  every step is in `/opt/powerdns-admin/migrations/versions/`.
- A database at a revision older than `31a4ed468b18` (August 2018) loses
  all settings saved in the web interface during the upgrade: that
  migration runs `DELETE FROM setting`. Note your settings first.
- Since 0.6.0, PowerDNS Authoritative Server versions older than 5.0 are
  not supported. Upgrade PowerDNS first if it is older.
- Since 2026.11.0, all browser sessions are signed out at the upgrade and
  startup refuses a published or short `SECRET_KEY` (step 4).
- Since 2026.11.2, PostgreSQL uses psycopg 3: a URI starting with
  `postgresql+psycopg2://` must become `postgresql://`.

What is not known: these jumps have not been tested from every old release.
Test the upgrade on a copy before switching (step 10 shows how). If the
upgrade of the copy fails, keep the old installation, and upgrade it step
by step along the upstream releases first, following the upstream
changelog; this guide cannot tell you which steps are needed.

## 4. SECRET_KEY and SALT

The upstream pages tell you to copy `configs/development.py` to
`configs/production.py` and to replace `SECRET_KEY`. Many installations
kept other values of that file. It contains the published values

```python
SALT = '$2b$12$yLUMTIfl21FKJQpTkRQXCu'
SECRET_KEY = 'e951e5a1f4b94151b360f47edf596dd2'
```

which are also the built-in defaults of `powerdnsadmin/default_config.py`,
used when no configuration file sets them.

What the application does at start (`powerdnsadmin/lib/deployment_secrets.py`):

- `SECRET_KEY` shorter than 32 characters, or one of the values published
  in the PowerDNS-Admin repository (the one above included): **refuses to
  start**.
- `SALT` that is not a valid bcrypt salt (29 characters, `$2b$12$` and 22
  salt characters): **refuses to start**. The published salt above is
  accepted, with a warning in the log.

What they protect:

- **SALT** hashes API keys (`powerdnsadmin/models/api_key.py`). An API key
  is checked by hashing the presented key with the current `SALT`. With
  another `SALT`, **every existing API key is refused**. It also signs
  email-confirmation links (`powerdnsadmin/services/token.py`).
- **SECRET_KEY** signs the session cookie and email-confirmation links.
  With another key, users sign in again.
- **User passwords do not depend on either value**: each password hash has
  its own random bcrypt salt (`powerdnsadmin/models/user.py`).

So: keep the old `SALT`, even the published one, if your API keys must
keep working. Keep the old `SECRET_KEY` if it is accepted; if it is a
published or short value, keep the key generated by the package. The
import tool does exactly this. A published `SECRET_KEY` was known to
anyone: changing it is the right thing to do.

## 5. Collect, while the old service runs

```sh
mkdir -m 700 /root/pda-migration && cd /root/pda-migration
systemctl cat powerdns-admin.service powerdns-admin.socket > unit.txt 2>/dev/null
cp -a "$OLD/configs" old-configs 2>/dev/null
cp -a "$OLD/powerdnsadmin/config.py" old-config.py 2>/dev/null
```

Adapt the unit name if yours is different. These files contain secrets:
keep them in this directory (mode 0700) and delete it at the end.

Also keep:

- **SAML certificate**: if SAML is enabled without `SAML_CERT`/`SAML_KEY`,
  the application generated a pair in the application directory
  (`powerdnsadmin/lib/certutil.py`): `$OLD/saml_cert.crt` and
  `$OLD/saml_cert.key`. The identity provider trusts that certificate.
  `cp -a "$OLD"/saml_cert.* . 2>/dev/null`
- **Files named by `SAML_CERT`, `SAML_KEY`** or other path settings: they
  stay where they are, but the `powerdns-admin` user must be able to read
  them, and the service cannot read `/home`, `/root` or `/tmp`
  (`ProtectHome=yes`, `PrivateTmp=yes` in the unit). Move them to
  `/etc/powerdns-admin/` if needed (step 8).
- **Uploaded files**: the upstream SSL nginx sample also serves `/upload/`
  from the application directory. The application code of this version
  does not write there. If you put files there yourself, keep them.

## 6. Stop the old service and clear the way

From here on, the application is unavailable until step 11.

Stop and disable the old service, then move its files out of the way.
Moving (rather than deleting) keeps a way back.

**systemd units from the upstream examples.** Stop the socket first, or a
connection starts the service again:

```sh
systemctl disable --now powerdns-admin.socket powerdns-admin.service
mkdir -p /root/pda-migration/old-systemd
mv /etc/systemd/system/powerdns-admin.service \
   /etc/systemd/system/powerdns-admin.socket \
   /etc/systemd/system/powerdns-admin.service.d \
   /etc/tmpfiles.d/powerdns-admin.conf \
   /root/pda-migration/old-systemd/ 2>/dev/null
systemctl daemon-reload
systemctl reset-failed powerdns-admin.service powerdns-admin.socket 2>/dev/null
systemctl cat powerdns-admin.service        # must now say: No files found
```

This step is required, not cosmetic: the upstream unit has the same name
as the package unit, and a file in `/etc/systemd/system/` takes precedence
over the package's `/usr/lib/systemd/system/powerdns-admin.service`. A
drop-in in `powerdns-admin.service.d/` would also apply to the package
unit (its `FLASK_CONF=../configs/production.py` would replace the
package's). The old `powerdns-admin.socket` would hand its socket to the
package's gunicorn.

**supervisord**: `supervisorctl stop powerdnsadmin`, move the program file
(`/etc/supervisor.d/powerdnsadmin.conf` in the upstream example,
`/etc/supervisor/conf.d/` on Debian), then `supervisorctl reread &&
supervisorctl update`.

**uWSGI**: move the `.ini` file out of `/etc/uwsgi/apps-enabled/` and
restart uWSGI.

**mod_wsgi**: the application runs inside Apache. Remove the
`WSGIDaemonProcess`, `WSGIScriptAlias` and `WSGIProcessGroup` lines from
the virtual host now; step 9 replaces them with a proxy.

**run.py by hand** (in a terminal, `screen` or `tmux`): stop it.

Check that nothing listens any more (step 2 commands).

**Old installation in `/opt/powerdns-admin`**: the package installs into
that directory and `apt purge` deletes it. Move the old one away first:

```sh
mv /opt/powerdns-admin /opt/powerdns-admin.old
OLD=/opt/powerdns-admin.old
```

Its virtual environment stops working after the move (a venv contains
absolute paths); the data, configuration and files stay usable. To go back,
move it back (step 14).

Back up the database now:

- SQLite: the copy made in step 8 is the backup; the old file is not
  modified by this procedure.
- MySQL/MariaDB: `mysqldump --single-transaction DBNAME > backup.sql`
- PostgreSQL: `pg_dump DBNAME > backup.sql`

## 7. Install the package and import the settings

Add the repository and install the package as described in the README,
then stop the service at once:

```sh
apt install powerdns-admin
systemctl stop powerdns-admin
```

The installation creates a new, empty SQLite database with an account
`admin` and writes its password to
`/etc/powerdns-admin/initial-admin-password`. That database and that account
are not used after the migration; the file is deleted in step 13.

Preview the import. The tool reads the unit, finds the configuration file
through `FLASK_CONF` or `create_app(config=...)`, and **parses it without
running it**. Nothing is written and secret values are masked:

```sh
cd /root/pda-migration
pda-import-config --dry-run --from-unit unit.txt
```

Variants:

```sh
# old directory moved in step 6 (the unit still names the old path)
pda-import-config --dry-run --from-unit unit.txt --old-app-dir /opt/powerdns-admin.old
# no systemd unit (run.py, supervisord, uWSGI, mod_wsgi): name the file
pda-import-config --dry-run --from-config "$OLD/configs/production.py"
# no configuration file at all, only the built-in defaults
pda-import-config --dry-run --from-unit unit.txt --keep-default-salt
```

The output shows:

- the old installation (directory, user, how it was started, listen
  address or socket);
- one line per setting with its destination (`secrets.env`, `config.py`,
  `same as the package`, `not imported`) and where it came from
  (`production.py:12`, `unit`);
- `warning:` and `to do:` lines. Read them all. Every statement of the
  file that is not a simple assignment (`if`, `try`, function calls...) is
  listed as "not run", and every setting computed by code the tool does not
  evaluate is listed as "not a constant", with its line number: copy those
  by hand.

The file is not run because it is your code and the tool runs as root. Only
assignments built from constants are evaluated: literals, earlier names,
`+`, `%` and `.format()` on strings, f-strings, `urllib.parse.quote_plus`,
`os.path.join` and `os.getenv`/`os.environ.get` (read from the unit's
environment, else the default written in the file). This covers the
`SQLALCHEMY_DATABASE_URI = 'mysql://{}:{}@{}/{}'.format(...)` lines of
`configs/development.py`.

When the preview is right, import:

```sh
pda-import-config --from-unit unit.txt          # same options as the preview
```

The tool:

- writes `SECRET_KEY`, `SALT`, the database URI, passwords and keys to
  `/etc/powerdns-admin/secrets.env`, replacing the generated `SECRET_KEY`
  and `SALT` (except a refused `SECRET_KEY`, see step 4);
- writes the other settings to a block at the end of
  `/etc/powerdns-admin/config.py` (a second run replaces the block), and
  leaves out the values that are the same as the package's;
- does not import `BIND_ADDRESS`, `PORT` (only used by `run.py`), `TESTING`
  and `DEBUG` (they turn off security checks), the `SQLA_DB_*` helpers of
  `development.py` (the URI built from them is imported), a SQLite URI
  (step 8), `FLASK_CONF`;
- keeps a copy of both files (`*.before-import.<time>`).

### Doing it by hand

Copy each setting of the old configuration file to
`/etc/powerdns-admin/config.py`, with the same name and Python value,
except:

| Old setting | In the package |
|---|---|
| `SECRET_KEY`, `SALT` | `secrets.env`, `NAME='value'` (step 4 for which ones) |
| `SQLALCHEMY_DATABASE_URI` (MySQL/PostgreSQL) | `secrets.env`, the final URI with the password percent-encoded, or the `DATABASE_*` variables of the README |
| `SQLALCHEMY_DATABASE_URI` (SQLite) | not copied: step 8 |
| Passwords and keys (`MAIL_PASSWORD`, `LDAP_ADMIN_PASSWORD`, `*_OAUTH_SECRET`...) | `secrets.env` or `config.py` (both are mode 0640, group `powerdns-admin`) |
| `BIND_ADDRESS`, `PORT` | not used by the service: `bind` in `gunicorn.conf.py` |
| `SQLA_DB_USER`, `SQLA_DB_PASSWORD`, `SQLA_DB_HOST`, `SQLA_DB_NAME` | not read by the application; only the URI built from them counts |
| `TESTING`, `DEBUG`, `PDA_ALLOW_INSECURE_SECRETS`, `FLASK_DEBUG` | do not carry over |
| `Environment=` lines of the old unit | `secrets.env` (one `NAME='value'` per line, single quotes, no comment at the end of a line) |
| gunicorn `--workers`, `--timeout` | `workers`, `timeout` in `gunicorn.conf.py` |

`secrets.env` values win over `config.py`, as environment variables won
over the old configuration file.

## 8. The database

### SQLite

The dry run prints the path of the old file and whether it exists. Where
SQLite files are:

- an absolute URI such as `sqlite:////var/lib/pda/pda.db` (four slashes)
  names the file directly;
- a relative URI such as `sqlite:///pdns.db` (three slashes) is relative to
  the `instance/` directory of the application with Flask-SQLAlchemy 3
  (current versions), so `$OLD/instance/pdns.db`, and to the working
  directory of the service with older versions, so `$OLD/pdns.db`;
- with no database setting at all, versions 0.5.1 up to 2026.08.1 used
  `/data/powerdns-admin.db` (upstream `CHANGELOG.md`); 2026.08.1 and later
  refuse to start without a setting.

When in doubt, the running service shows the file it has open (step 2,
before stopping it): `ls -l /proc/PID/fd | grep '\.db'` for a gunicorn
worker PID.

Copy the file, check the copy, and put it in place of the package's
database:

```sh
cd /root/pda-migration
cp -a "$OLD/instance/pdns.db" ./pda-import.db       # your path
/opt/powerdns-admin/venv/bin/python -I -c 'import sqlite3, sys; print(sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True).execute("PRAGMA integrity_check").fetchone()[0])' pda-import.db
# must print: ok

mv /var/lib/powerdns-admin/pda.db /var/lib/powerdns-admin/pda.db.created-by-package
install -o powerdns-admin -g powerdns-admin -m 0640 pda-import.db /var/lib/powerdns-admin/pda.db
```

If files ending in `-wal` or `-shm` exist next to the old database, the old
service did not stop cleanly: start and stop it once, then copy again.

The package's `config.py` already points to `/var/lib/powerdns-admin/pda.db`.
Make sure `secrets.env` has no `SQLALCHEMY_DATABASE_URI` and no `DATABASE_*`
line (the tool does not write one for SQLite).

### MySQL/MariaDB or PostgreSQL on this host

Nothing to move: the package uses the same database. The URI was imported
in step 7. Check that:

- the URI in `secrets.env` starts with `mysql://` or `postgresql://`
  (not `postgres://` or `postgresql+psycopg2://`; the tool says so);
- the database accepts the new service. The connection now comes from the
  `powerdns-admin` user. With a password and `127.0.0.1` (as in the
  upstream examples), nothing changes. If the old URI had no host and
  relied on PostgreSQL peer authentication as the old service user, give
  the database user a password and use `127.0.0.1`.

### Other files

```sh
install -o powerdns-admin -g powerdns-admin -m 0640 saml_cert.crt saml_cert.key /var/lib/powerdns-admin/   # if collected
```

Files named by `SAML_CERT`/`SAML_KEY`: if they were inside `$OLD`, copy
them to `/etc/powerdns-admin/` (`root:powerdns-admin`, mode 0640) and
change the paths in `config.py`.

## 9. Web server

The package listens on `127.0.0.1:9191` and its static files are in
`/opt/powerdns-admin/powerdnsadmin/static/`. Two changes in the existing
site are enough. The complete example
`/usr/share/doc/powerdns-admin/nginx.conf.example` also adds security
headers.

**nginx** (upstream gunicorn + nginx page):

```nginx
  location ~ ^/static/  {
    include  /etc/nginx/mime.types;
    root /opt/powerdns-admin/powerdnsadmin;            # was /opt/web/powerdns-admin/powerdnsadmin
  }

  location / {
    proxy_pass            http://127.0.0.1:9191;       # was http://unix:/run/powerdns-admin/socket
    proxy_set_header      X-Forwarded-Proto $scheme;
    proxy_read_timeout    120;
    proxy_connect_timeout 120;
    proxy_redirect        off;
  }
```

Remove a `root /opt/web/powerdns-admin;` line at `server` level and an
`/upload/` location that points to the old directory if you no longer need
them. Then `nginx -t && systemctl reload nginx`.

**nginx in front of uWSGI**: replace the `uwsgi_pass` location with the
`proxy_pass` location above. The upstream uWSGI example serves the
application under `/pdns`; the package serves it at the root of the site.
Serving it under a sub-path is not covered by this guide.

**Apache** (upstream gunicorn + Apache page, `a2enmod proxy_http`):

```apache
  Alias /static/ "/opt/powerdns-admin/powerdnsadmin/static/"
  Alias /favicon.ico "/opt/powerdns-admin/powerdnsadmin/static/favicon.ico"
  <Directory "/opt/powerdns-admin/powerdnsadmin/static">
    Require all granted
  </Directory>
  ProxyRequests Off
  ProxyPreserveHost On
  ProxyPass /static/ !
  ProxyPass /favicon.ico !
  ProxyPass / http://127.0.0.1:9191/
  ProxyPassReverse / http://127.0.0.1:9191/
```

For mod_wsgi, add these lines where the `WSGI*` lines were.

`config.py` already trusts a proxy on `127.0.0.1` and `::1` for the login
throttle (`AUTH_TRUSTED_PROXIES`). Once HTTPS works, set
`SESSION_COOKIE_SECURE = True` and `CSRF_COOKIE_SECURE = True` in
`config.py`.

### Keeping the Unix socket instead

The package's gunicorn can listen on the same socket, so that the web
server configuration keeps `proxy_pass http://unix:/run/powerdns-admin/socket;`.
In `/etc/powerdns-admin/gunicorn.conf.py`:

```python
bind = 'unix:/run/powerdns-admin/socket'
```

and `systemctl edit powerdns-admin`:

```ini
[Service]
RuntimeDirectoryMode=0755
```

Why this works: systemd creates `/run/powerdns-admin` at each start for the
`powerdns-admin` user (`RuntimeDirectory=` in the unit) and keeps it
writable despite `ProtectSystem=strict`; `AF_UNIX` is allowed. gunicorn
creates the socket with its own `umask` setting (default 0), so every local
user can connect, which is the same as `127.0.0.1:9191`. The directory mode
of the unit, 0750, would keep nginx (`www-data`) out; 0755 lets it in. Do
not add `www-data` to the `powerdns-admin` group instead: that group can
read `secrets.env` and `config.py`.

With a socket, `127.0.0.1:9191` is gone: the SSH tunnel of the README and
the `curl` checks below go through your web server instead. The directory
and the socket disappear while the service is stopped (the web server then
answers 502).

## 10. Test the upgrade on a copy (recommended for old versions)

For SQLite, the database in `/var/lib/powerdns-admin/` is already a copy.
For MySQL/MariaDB or PostgreSQL, restore the backup of step 6 into a new,
empty database (for example `powerdnsadmin_test`), point `secrets.env` to
it, and run step 11. When it works, point `secrets.env` back to the real
database and run step 11 again.

## 11. Start

```sh
powerdns-admin-flask db upgrade
powerdns-admin-flask db current        # must end with (head)
systemctl start powerdns-admin
systemctl status powerdns-admin
journalctl -u powerdns-admin -b --no-pager | tail -n 50
```

The service also runs `flask db upgrade` before each start; the manual step
only makes errors easier to read. `Refusing to start because SECRET_KEY...`
means a published or short key reached `secrets.env`: see step 4.

## 12. Check

```sh
powerdns-admin-init --check
```

prints the number of users and administrators of the imported database
(not `users=1` unless you really had a single account) and the effective
sign-up setting. It changes nothing.

Then, through your web server, or an SSH tunnel to `127.0.0.1:9191`
(`ssh -L 9191:127.0.0.1:9191 root@server`):

1. Sign in with an existing account and its usual password.
2. Open the dashboard: the zone list loads (the PowerDNS API URL and key
   are in the database and did not change).
3. Call the API with an existing API key, for example
   `curl -s -H 'X-API-Key: KEY' http://127.0.0.1:9191/api/v1/servers/localhost/zones`.
   If the key is refused, the journal shows `Rejected API key from ...`:
   `SALT` is not the old one.
4. If you use SAML, sign in through the identity provider.

## 13. Clean up

```sh
rm /etc/powerdns-admin/initial-admin-password          # belongs to the unused database
rm /var/lib/powerdns-admin/pda.db.created-by-package   # SQLite only
```

Keep the old directory until you are sure. Then:

```sh
rm -r "$OLD"                          # code, venv/ or flask/, node_modules/, old SQLite file
rm -r /root/pda-migration             # holds secrets and the old unit files
```

The old service user (`pdnsa`, `powerdnsadmin`, `pdnsadmin`...) can be
removed when nothing else uses it: `ps -u NAME` prints nothing and
`find / -xdev -user NAME` finds nothing you need. Then `userdel NAME`.
Never remove `www-data`.

Also, if they were installed only for PowerDNS-Admin: a gunicorn installed
system-wide (`/usr/local/bin/gunicorn` in the upstream nginx example),
Node.js and its NodeSource apt source, and the build packages of the
upstream Debian/Ubuntu page (`python3-dev`, `libsasl2-dev`, `libldap2-dev`,
`libmariadb-dev`, `libpq-dev`, `build-essential`...). Remove them the way
you installed them, after checking nothing else needs them.

## 14. Going back

As long as the old directory, its database and the files in
`/root/pda-migration` exist:

```sh
systemctl disable --now powerdns-admin
# Only if the old installation was moved away from /opt/powerdns-admin in
# step 6: remove the package first (purge deletes /opt/powerdns-admin,
# /etc/powerdns-admin and /var/lib/powerdns-admin), then move it back.
apt purge powerdns-admin
mv /opt/powerdns-admin.old /opt/powerdns-admin

mv /root/pda-migration/old-systemd/powerdns-admin.service \
   /root/pda-migration/old-systemd/powerdns-admin.socket /etc/systemd/system/
mv /root/pda-migration/old-systemd/powerdns-admin.service.d /etc/systemd/system/ 2>/dev/null
mv /root/pda-migration/old-systemd/powerdns-admin.conf /etc/tmpfiles.d/ 2>/dev/null
systemctl daemon-reload
systemctl enable --now powerdns-admin.socket
```

Restore the web server configuration, or the supervisord, uWSGI or
mod_wsgi files, as they were.

- SQLite: the old file was copied, not modified. Changes made through the
  package since then are lost.
- MySQL/MariaDB or PostgreSQL: if the package version is newer than the
  old installation, the schema was upgraded at step 11 and the old code
  may fail. Restore the backup from step 6 first.

Otherwise, remove the package with `apt purge powerdns-admin` if you do
not keep it. This deletes `/etc/powerdns-admin`, `/var/lib/powerdns-admin`
and `/opt/powerdns-admin`, not the old installation's data.
