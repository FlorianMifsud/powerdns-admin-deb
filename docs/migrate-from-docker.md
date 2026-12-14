# Moving PowerDNS-Admin from Docker to the Debian/Ubuntu package

This guide moves an existing PowerDNS-Admin installation that runs in the
upstream Docker image (`powerdnsadmin/pda-legacy`, or an image built from
`docker/common/Dockerfile.app`) to the `powerdns-admin` apt package, on the
same host or on a new one. Users, zones, accounts, API keys, history and
settings are kept.

Commands are run as root. `C` is the name of the application container, for
example `powerdns_admin` with the upstream Compose file:

```sh
C=powerdns_admin
```

## 1. What changes

| | Docker image | apt package |
|---|---|---|
| Application directory | `/app` | `/opt/powerdns-admin` |
| Runs as | root (the image has no `USER`) | system user `powerdns-admin` |
| Listens on | `0.0.0.0:80` in the container, published with `-p` (`9191:80` in the upstream examples) | `127.0.0.1:9191` only (`/etc/powerdns-admin/gunicorn.conf.py`) |
| Gunicorn workers / timeout | `GUNICORN_WORKERS` (default 4), `GUNICORN_TIMEOUT` (default 120) | `workers = 2`, `timeout = 120` in `gunicorn.conf.py` |
| Settings | environment variables, optionally a file named by `FLASK_CONF` | `/etc/powerdns-admin/config.py` and the environment file `/etc/powerdns-admin/secrets.env` |
| Default database | none, must be configured | SQLite, `/var/lib/powerdns-admin/pda.db` |
| Logs | `docker logs` | `journalctl -u powerdns-admin` |
| Migrations | `flask db upgrade` at each container start | `flask db upgrade` at each package upgrade and each service start |
| Updates | pull a new image, recreate the container | `apt upgrade` (stops the service, migrates, starts it) |
| Sign-up | on, unless changed in the web interface | off by default (`SIGNUP_ENABLED = False` in `config.py`) |

The package serves plain HTTP on the loopback interface. To reach it from
other machines, put nginx or Apache with HTTPS in front of it, see
`/usr/share/doc/powerdns-admin/nginx.conf.example`. If a proxy on the host
already forwards to `127.0.0.1:9191` (the port published by the upstream
examples), it keeps working unchanged.

Sign-up: the package default only applies when the database holds no saved
value. If sign-up was ever saved in **Settings > Authentication**, the saved
value is kept. Otherwise sign-up is now off. Turn it on again in the web
interface if you need it.

## 2. Why SECRET_KEY and SALT must come from the container

The package generates a new `SECRET_KEY` and `SALT` at installation. Replace
them with the container's values before starting the service on the
imported data:

- **SALT** is the fixed bcrypt salt used to hash API keys. An API key is
  checked by hashing the presented key with the current `SALT` and looking
  for that exact hash in the database. With another `SALT`, no hash matches
  and **every existing API key is refused**. It is also the signing context
  of email-confirmation links, so outstanding links stop working.
- **SECRET_KEY** signs the session cookie and email-confirmation links.
  With another key, users sign in again and outstanding confirmation links
  are refused.
- **User passwords do not depend on either value.** Each password hash
  carries its own random bcrypt salt, so passwords keep working whatever
  `SALT` is. Two-factor (TOTP) secrets are stored in the database and are not
  affected either.

If the container had no `SALT` variable and no `FLASK_CONF` file setting
it, it used the built-in salt `$2b$12$yLUMTIfl21FKJQpTkRQXCu`. The
application accepts that value with a warning in the log. Keep it if your
API keys must keep working (`pda-import-config --keep-default-salt`), or
keep the new salt and create new API keys.

If the container's `SECRET_KEY` is shorter than 32 characters or one of the
values published in the PowerDNS-Admin repository, the application refuses
to start with it. Keep the generated key in that case.

## 3. Versions

Find the version of the container and the schema revision of its database
while it runs:

```sh
docker exec "$C" cat /app/powerdnsadmin/VERSION
docker exec "$C" flask db current
```

The package version is shown by `apt policy powerdns-admin` (before
installation) or `dpkg-query -W powerdns-admin`. The part before the first
`-` is the upstream version.

- **Same version**: nothing special.
- **Container older than the package**: the package upgrades the schema on
  its first start. This cannot be undone: keep the backup from step 6 if you
  may need to go back to the container.
- **Container newer than the package**: the database has a schema revision
  the package does not know, and `flask db upgrade` fails. Check before you
  switch: after installing the package, the revision printed by
  `flask db current` above (12 hexadecimal characters) must appear in

  ```sh
  ls /opt/powerdns-admin/migrations/versions/ | grep REVISION
  ```

  If it does not, wait for a package of the same or a newer version, or
  first move the container to the package's version. Schema downgrades are
  not supported.

## 4. Collect the container's configuration

While the container runs:

```sh
mkdir -m 700 /root/pda-migration && cd /root/pda-migration
docker inspect "$C" > container.json
docker inspect -f '{{range .Mounts}}{{.Type}} {{.Source}} -> {{.Destination}}{{println}}{{end}}' "$C"
```

`container.json` contains every secret of the container. Keep it in this
directory (mode 0700) and delete it at the end.

Also collect:

- **`FLASK_CONF`**: if the container used a configuration file of its own
  (not the upstream `/app/configs/docker_config.py`, which only sets
  `PORT = 80`), copy it out and keep its settings for step 7:
  `docker exec "$C" sh -c 'cat "$FLASK_CONF"' > flask_conf.py`
- **`*_FILE` variables** (Docker secrets): every setting also accepts
  `NAME_FILE`, a path to a file that holds the value. Copy the files:
  `mkdir -m 700 secrets && docker exec "$C" cat /run/secrets/NAME > secrets/NAME`
  (use the paths shown in `container.json`).
- **SAML**: if SAML is enabled without `SAML_CERT`/`SAML_KEY`, the
  application generated a certificate in the container. Copy it so that the
  identity provider keeps trusting it:
  `docker cp "$C":/app/saml_cert.crt . && docker cp "$C":/app/saml_cert.key .`

## 5. Install the package

Add the repository and install the package as described in the README, then
stop the service at once:

```sh
apt install powerdns-admin
systemctl stop powerdns-admin
```

The installation creates a new, empty SQLite database with an account
`admin` and writes its password to
`/etc/powerdns-admin/initial-admin-password`. That database and that account
are not used after the migration; the file is deleted in step 11.

If the container publishes port 9191 on this host, the service could not
start during installation (address in use). That is expected; it is
started in step 9.

Preview the import. Nothing is written and secret values are masked:

```sh
pda-import-config --dry-run container.json
```

`pda-import-config` was called `pda-import-docker-env` before; the old name
still works.

## 6. Stop the container and back up

From here on, the application is unavailable until step 9.

```sh
docker stop "$C"
docker update --restart=no "$C"
```

With Compose, use `docker compose stop app` (the service name in the
upstream file) and keep a database container running if you use case C
below.

Back up the database now:

- SQLite: the copy made in step 8 is the backup; the file in the volume is
  not modified by this procedure.
- MySQL/MariaDB: `mysqldump --single-transaction DBNAME > backup.sql`
- PostgreSQL: `pg_dump DBNAME > backup.sql`

## 7. Import the settings

```sh
pda-import-config container.json                          # or the .env file
pda-import-config --secret-dir secrets container.json     # with *_FILE variables
pda-import-config --from-config flask_conf.py container.json   # with a FLASK_CONF file
```

The tool:

- writes `SECRET_KEY`, `SALT`, the database settings, passwords, keys and
  `PDNS_ADMIN_LOG_LEVEL` to `/etc/powerdns-admin/secrets.env`, replacing the
  generated `SECRET_KEY` and `SALT`;
- writes the other application settings to a block at the end of
  `/etc/powerdns-admin/config.py`, converted with the application's own
  rules (a second run replaces the block);
- keeps a copy of both files (`*.before-import.<time>`);
- does not import a SQLite URI that points inside the container, `FLASK_CONF`,
  `PDA_ALLOW_INSECURE_SECRETS`, `FLASK_DEBUG`, or the variables set by the
  image;
- with `--from-config`, also reads the `FLASK_CONF` file without running it
  (see [migrate-from-source.md](migrate-from-source.md), step 7); the
  container's environment wins over it, as in the container;
- only reports the gunicorn settings.

Read its warnings and "to do" lines. Then, by hand:

1. **Host names**: a Docker service name such as `mysql` or `pdns` does not
   resolve on the host. Change `DATABASE_HOST` (or the host in
   `SQLALCHEMY_DATABASE_URI`) in `secrets.env` to an address reachable from
   the host.
2. **FLASK_CONF file**: if you did not pass it with `--from-config`, copy
   the settings you need from `flask_conf.py` to
   `/etc/powerdns-admin/config.py`. Values from `secrets.env` win over
   `config.py`.
3. **Gunicorn**: if you need more workers, set `workers` in
   `/etc/powerdns-admin/gunicorn.conf.py`. Keep `bind = '127.0.0.1:9191'`.
4. **SAML certificate** collected in step 4:

   ```sh
   install -o powerdns-admin -g powerdns-admin -m 0640 saml_cert.crt saml_cert.key /var/lib/powerdns-admin/
   ```

### Doing it by hand

`secrets.env` is read by systemd and by the package scripts. Write one
`NAME='value'` per line, in single quotes, without a comment at the end of
the line. A value cannot contain a single quote or a line break. The `$`
signs of a bcrypt salt need no escaping inside single quotes.

| Docker variable | In the package |
|---|---|
| `SECRET_KEY`, `SECRET_KEY_FILE` | `SECRET_KEY` in `secrets.env` |
| `SALT`, `SALT_FILE` | `SALT` in `secrets.env` |
| `SQLALCHEMY_DATABASE_URI` (+ `_FILE`) | `secrets.env`, except a SQLite URI inside the container (see step 8, case A) |
| `DATABASE_DRIVER`, `DATABASE_HOST`, `DATABASE_PORT`, `DATABASE_NAME`, `DATABASE_USER`, `DATABASE_PASSWORD`, `DATABASE_EXTRA_PARAMS` (+ `_FILE`) | `secrets.env` only: the application reads them from the environment |
| `PDNS_API_URL`, `PDNS_API_KEY` (+ `_FILE`) | `secrets.env`. As in the container, they are then read-only in **Settings > Server** |
| `PDNS_ADMIN_LOG_LEVEL` | `secrets.env` (read from the environment at start) |
| Other passwords and keys: `MAIL_PASSWORD`, `LDAP_ADMIN_PASSWORD`, `*_OAUTH_SECRET`, `*_OAUTH_KEY`, `GOOGLE_OAUTH_CLIENT_SECRET` | `secrets.env` |
| Other application settings (`SIGNUP_ENABLED`, `LOCAL_DB_ENABLED`, `LDAP_*`, `SAML_*`, `OIDC_OAUTH_*`, `MAIL_SERVER`, `SESSION_TYPE`, `SERVER_EXTERNAL_SSL`, `SESSION_COOKIE_SECURE`, `CSRF_COOKIE_SECURE`, `HSTS_ENABLED`, `REMOTE_USER_*`...) | `config.py`, same name, as a Python value (`True`, `False`, numbers, quoted strings), or `secrets.env` as text |
| `AUTH_TRUSTED_PROXIES` (comma-separated) | `config.py`, as a list: `AUTH_TRUSTED_PROXIES = ['127.0.0.1/32', '::1/128']` (the package default) |
| `GUNICORN_WORKERS`, `GUNICORN_TIMEOUT`, `GUNICORN_LOGLEVEL` | `workers`, `timeout`, `loglevel` in `gunicorn.conf.py` |
| `BIND_ADDRESS` (in Docker: the gunicorn address, default `0.0.0.0:80`) | `bind` in `gunicorn.conf.py`; keep `127.0.0.1:9191` |
| `PORT` | not used by the service |
| `FLASK_CONF` | not used: the package always loads `/etc/powerdns-admin/config.py` |
| `PDA_ALLOW_INSECURE_SECRETS`, `FLASK_DEBUG` | do not carry over |
| `FLASK_APP`, `POWERDNSADMIN_ASSETS_PREBUILT`, `PATH`, `LANG`, `LC_ALL`, `LANGUAGE`, `DEBIAN_FRONTEND` | set by the image; the systemd unit sets what the application needs |
| `OFFLINE_MODE` | listed in the upstream variable table, but not read by the application |

Every application setting accepts the `_FILE` form. In the package, put the
value itself in `secrets.env` rather than keeping `NAME_FILE`. If you keep
`NAME_FILE`, the file must be readable by the `powerdns-admin` group (for
example `/etc/powerdns-admin/NAME`, mode 0640, `root:powerdns-admin`), and
`NAME` itself must not be set too: the application refuses both at once. The
application removes a trailing newline from the file for `SECRET_KEY`,
`SALT`, `SQLALCHEMY_DATABASE_URI`, `DATABASE_USER`, `DATABASE_PASSWORD` and
`DATABASE_NAME` only; for other settings the newline is part of the value.

## 8. Move or point to the database

### Case A: SQLite in a Docker volume

The upstream example uses `SQLALCHEMY_DATABASE_URI=sqlite:////data/powerdns-admin.db`
and a volume mounted on `/data`. Adapt the path to the URI shown by the
dry run. Copy the file out of the stopped container:

```sh
cd /root/pda-migration
docker cp "$C":/data/powerdns-admin.db ./pda-import.db
```

If files ending in `-wal` or `-shm` exist next to the database in the
volume, the container was not stopped cleanly: start and stop it once, then
copy again. You can also read the file directly from the volume, shown by
`docker volume inspect` (`Mountpoint`).

Check the copy, then put it in place of the package's database:

```sh
/opt/powerdns-admin/venv/bin/python -I -c 'import sqlite3, sys; print(sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True).execute("PRAGMA integrity_check").fetchone()[0])' pda-import.db
# must print: ok

mv /var/lib/powerdns-admin/pda.db /var/lib/powerdns-admin/pda.db.created-by-package
install -o powerdns-admin -g powerdns-admin -m 0640 pda-import.db /var/lib/powerdns-admin/pda.db
```

The package's `config.py` already points to `/var/lib/powerdns-admin/pda.db`.
Make sure `secrets.env` has no `SQLALCHEMY_DATABASE_URI` and no `DATABASE_*`
line, since they would take precedence.

### Case B: MySQL/MariaDB or PostgreSQL outside Docker

Nothing to copy. The database settings were imported in step 7. Check that:

- the host in `secrets.env` is reachable from this machine;
- the database server accepts this machine (MySQL/MariaDB `GRANT ... TO
  'user'@'host'`, PostgreSQL `pg_hba.conf`), if the package runs on a new
  host;
- the container is stopped: the package migrates the same database when it
  starts.

### Case C: database in a neighbouring container

The upstream Compose file runs MySQL 8.4 in a service `mysql` with the
volume `pda-mysql`. Two choices.

**C1. Keep the database container.** Publish its port on the loopback
interface only, start only the database service, and point the package to
it:

```yaml
  mysql:
    ports:
      - "127.0.0.1:3306:3306"
```

```sh
docker compose up -d mysql
```

In `secrets.env`, set `DATABASE_HOST='127.0.0.1'` and keep the other
`DATABASE_*` values. The service retries every 5 seconds while the database
is not reachable (for example during boot). To order it after Docker, run
`systemctl edit powerdns-admin` and add:

```ini
[Unit]
After=docker.service
```

**C2. Move the data to a database server on the host.**

MySQL to MariaDB or MySQL on the host:

```sh
docker exec MYSQL_CONTAINER sh -c 'exec mysqldump --single-transaction --no-tablespaces -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE"' > pda.sql

mariadb -e "CREATE DATABASE powerdnsadmin CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
  CREATE USER 'pdnsadmin'@'localhost' IDENTIFIED BY 'a long password';
  GRANT ALL PRIVILEGES ON powerdnsadmin.* TO 'pdnsadmin'@'localhost';"
mariadb powerdnsadmin < pda.sql
```

The `MYSQL_*` variables are those of the upstream MySQL container. If the
import into MariaDB stops with `Unknown collation: 'utf8mb4_0900_ai_ci'`,
replace that collation in the dump with `utf8mb4_unicode_ci` and run the
import again on an empty database.

PostgreSQL:

```sh
docker exec PG_CONTAINER pg_dump -U PGUSER --no-owner --no-privileges PGDATABASE > pda.sql

sudo -u postgres createuser --pwprompt pdnsadmin
sudo -u postgres createdb --owner=pdnsadmin powerdnsadmin
psql -h 127.0.0.1 -U pdnsadmin -d powerdnsadmin -v ON_ERROR_STOP=1 --single-transaction -f pda.sql
```

Restore as the application's database user, so that it owns the tables and
can apply later migrations. A dump made by a newer PostgreSQL than the one
on the host may contain settings the older server does not know; use the
same major version or edit those lines.

Then set the new values in `secrets.env`:

```sh
DATABASE_DRIVER='mysql'          # or 'postgresql'
DATABASE_HOST='127.0.0.1'
DATABASE_NAME='powerdnsadmin'
DATABASE_USER='pdnsadmin'
DATABASE_PASSWORD='a long password'
```

## 9. Start

Apply the migrations by hand first, to see their output, then start the
service:

```sh
powerdns-admin-flask db upgrade
powerdns-admin-flask db current        # must end with (head)
systemctl start powerdns-admin
systemctl status powerdns-admin
journalctl -u powerdns-admin -b --no-pager | tail -n 50
```

The service also runs `flask db upgrade` before each start, so a plain
`systemctl start` is enough; the manual step only makes errors easier to
read.

## 10. Check

```sh
powerdns-admin-init --check
```

prints the number of users and administrators of the imported database
(not `users=1` unless you really had a single account) and the effective
sign-up setting. It changes nothing.

Then, through an SSH tunnel (`ssh -L 9191:127.0.0.1:9191 root@server`) or
your proxy:

1. Sign in with an existing account and its usual password.
2. Open **Settings > Server**. The PowerDNS API URL may still name a Docker
   service (for example `http://pdns:8081`); change it to an address
   reachable from the host, and check that the PowerDNS `webserver-allow-from`
   setting accepts this host. If the field is read-only, the value comes
   from `PDNS_API_URL` in `secrets.env`: change it there and restart the
   service.
3. Open the dashboard: the zone list loads.
4. Call the API with an existing API key, for example
   `curl -s -H 'X-API-Key: KEY' http://127.0.0.1:9191/api/v1/servers/localhost/zones`.
   If the key is refused, the journal shows `Rejected API key from ...`:
   `SALT` is not the container's.

## 11. Clean up

```sh
rm /etc/powerdns-admin/initial-admin-password      # belongs to the unused database
rm /var/lib/powerdns-admin/pda.db.created-by-package   # case A only
rm -r /root/pda-migration                           # holds secrets
```

Keep the stopped container and its volumes until you are sure; then remove
them with `docker rm "$C"` and `docker volume rm ...`.

## 12. Going back

As long as the container and its volumes exist, you can go back:

```sh
systemctl disable --now powerdns-admin
docker update --restart=unless-stopped "$C"      # or the policy you used
docker start "$C"
```

- Case A: the database in the volume was copied, not modified; the
  container finds it unchanged. Changes made through the package since
  then are lost.
- Cases B and C: if the package version is newer than the container, the
  schema was upgraded at step 9 and the old container may fail. Restore the
  backup from step 6 first.

Remove the package with `apt purge powerdns-admin` if you do not keep it.
This deletes `/etc/powerdns-admin` and `/var/lib/powerdns-admin`, not the
container's data.
