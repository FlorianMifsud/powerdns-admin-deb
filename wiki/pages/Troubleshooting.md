## Logs

```sh
systemctl status powerdns-admin
journalctl -u powerdns-admin -b --no-pager | tail -n 100
```

The service runs `flask db upgrade` and `flask check-auth-throttle` before
gunicorn starts; their errors are in the same journal. For more detail, add
`PDNS_ADMIN_LOG_LEVEL='DEBUG'` to `/etc/powerdns-admin/secrets.env` and
restart. Debug logs may contain user names and directory data: remove the
line afterwards.

## The service does not start

Find the first error in the journal, then:

- **`Refusing to start because SECRET_KEY ... is missing, too short,
  malformed, or still a published PowerDNS-Admin default`**: the
  `SECRET_KEY` or `SALT` in `/etc/powerdns-admin/secrets.env` (or in
  `config.py`, but `secrets.env` wins) is not accepted. `SECRET_KEY` needs
  32 characters or more and must not be a value published in the
  PowerDNS-Admin repository. A new key:
  `/opt/powerdns-admin/venv/bin/python -I -c 'import secrets; print(secrets.token_hex(32))'`.
  Changing `SECRET_KEY` signs every user out. Do not change `SALT` unless
  you accept that every API key stops working.
- **`Database configuration is required`**: no database setting reached the
  application. The package's `config.py` sets the SQLite URI; check that
  the line `SQLALCHEMY_DATABASE_URI = ...` is still there, or that
  `secrets.env` has the `DATABASE_*` variables.
- **Database connection errors**: check the host, port, user and password in
  `secrets.env`, and that the database server accepts connections from this
  machine. While the database is not reachable, systemd tries again every 5
  seconds.
- **The migration fails** (`flask db upgrade`): run it by hand to see the
  whole message:

  ```sh
  powerdns-admin-flask db current
  powerdns-admin-flask db upgrade
  ```

  If `db current` prints a revision that is not in
  `/opt/powerdns-admin/migrations/versions/`, the database comes from a
  newer PowerDNS-Admin than the package. Schema downgrades are not
  supported: wait for a newer package.
- **`config.py` has an error**: check its syntax with

  ```sh
  /opt/powerdns-admin/venv/bin/python -I -c "import sys; compile(open(sys.argv[1]).read(), sys.argv[1], 'exec')" /etc/powerdns-admin/config.py
  ```

- **The package unit is not the one that runs**: `systemctl cat powerdns-admin`
  must show `/usr/lib/systemd/system/powerdns-admin.service` first. A file
  `/etc/systemd/system/powerdns-admin.service` or a directory
  `/etc/systemd/system/powerdns-admin.service.d/` left by a manual
  installation hides or changes it. See step 6 of
  [Migrate from a manual install](Migrate-from-a-manual-install).
- **After a distribution upgrade**: the package built for the old release
  may use a Python that is gone. Install the package built for the new
  release, see [Upgrade and removal](Upgrade-and-removal).

## Port 9191 already in use

```sh
ss -ltnp 'sport = :9191'
```

shows the process that holds the port. Common cases: a Docker container
publishing `9191:80` (the upstream examples), or an old `run.py` listening
on `0.0.0.0:9191`. Stop it, or choose another port in `bind` in
`/etc/powerdns-admin/gunicorn.conf.py` and in your reverse proxy, then
`systemctl restart powerdns-admin`.

## nginx answers 502 Bad Gateway

The service is stopped, or nginx still points to the address of an old
installation (for example `proxy_pass http://unix:/run/powerdns-admin/socket;`).
Check `systemctl status powerdns-admin` and the `proxy_pass` line; the
package listens on `127.0.0.1:9191` unless you changed `bind`.

## Sign-in fails over plain HTTP

With `SESSION_COOKIE_SECURE = True` or `CSRF_COOKIE_SECURE = True` in
`config.py`, browsers may not send the cookies back over plain HTTP (the SSH
tunnel to `http://localhost:9191`), and sign-in fails. Use the site over
HTTPS, or remove these lines and restart. `HSTS_ENABLED = True` redirects
every HTTP request to HTTPS, so the tunnel stops working too.

## API keys are refused after a migration

The journal shows `Rejected API key from ...`. API keys are hashed with
`SALT`: the `SALT` in `secrets.env` is not the one of the old installation.
Put the old value back (see the migration guides), or create new API keys.

## Many failed sign-ins, or HTTP 429

Sign-in attempts are limited per client address. Behind a reverse proxy on
another machine, add its address to `AUTH_TRUSTED_PROXIES` in `config.py`;
otherwise every client is counted as the proxy and a few failed sign-ins
lock everyone out. The package already trusts a proxy on the same host.

## Lost administrator password

The package has no command that resets a password.

- Another account with the Administrator role can set a new password for
  the user in the web interface (user list, edit the user).
- `powerdns-admin-init` does not help here: it only creates an account on a
  database that has no user at all, and refuses otherwise (exit code 3)
  without changing anything.
- If no other administrator exists, resetting a password directly in the
  database is not covered here.

The file `/etc/powerdns-admin/initial-admin-password` only holds the password
of the account created at installation, as long as you have not changed it
or deleted the file.
