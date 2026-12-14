# powerdns-admin packages for Debian and Ubuntu

This repository builds `.deb` packages of [PowerDNS-Admin](https://github.com/PowerDNS-Admin/PowerDNS-Admin),
the web interface for the PowerDNS Authoritative Server, and publishes them
in a signed apt repository.

After `apt install powerdns-admin`, PowerDNS-Admin runs as a systemd service
on `127.0.0.1:9191` with an SQLite database. Nothing is compiled on your
machine.

**This is not an official package of the PowerDNS-Admin project.** Report
packaging problems here, and application problems upstream.

## Supported distributions

| Distribution        | Codename | Python | Architecture |
|---------------------|----------|--------|--------------|
| Debian 13           | trixie   | 3.13   | amd64        |
| Ubuntu 24.04 LTS    | noble    | 3.12   | amd64        |

Debian 12 (bookworm) is not supported: it ships Python 3.11, and
PowerDNS-Admin requires Python 3.12 or newer.

Each package contains a Python virtual environment built for the Python
version of its distribution, so a package only works on the distribution it
was built for.

## Installation

Replace `https://florianmifsud.github.io/powerdns-admin-deb` with the address of this repository's
GitHub Pages site.

```sh
sudo curl -fsSL --create-dirs -o /etc/apt/keyrings/powerdns-admin.gpg https://florianmifsud.github.io/powerdns-admin-deb/powerdns-admin.gpg
echo "deb [signed-by=/etc/apt/keyrings/powerdns-admin.gpg] https://florianmifsud.github.io/powerdns-admin-deb $(. /etc/os-release && echo "$VERSION_CODENAME") main" | sudo tee /etc/apt/sources.list.d/powerdns-admin.list
sudo apt update && sudo apt install powerdns-admin
```

`curl` is not installed on minimal systems: `sudo apt install curl` first if
needed.

Then open an SSH tunnel to the server and browse to `http://localhost:9191`:

```sh
ssh -L 9191:127.0.0.1:9191 user@server
```

The installation creates an administrator account `admin` with a random
password and turns sign-up off. Read the credentials as root, sign in,
change the password, then delete the file:

```sh
sudo cat /etc/powerdns-admin/initial-admin-password
sudo rm /etc/powerdns-admin/initial-admin-password   # after changing the password
```

Then enter the URL and API key of your PowerDNS server in
**Settings > Server**.

Coming from the Docker image? See [docs/migrate-from-docker.md](docs/migrate-from-docker.md).

## What gets installed

| Path | Content |
|------|---------|
| `/opt/powerdns-admin/` | application, virtual environment (`venv/`), prebuilt web assets |
| `/etc/powerdns-admin/config.py` | application settings |
| `/etc/powerdns-admin/gunicorn.conf.py` | listen address, number of workers |
| `/etc/powerdns-admin/secrets.env` | `SECRET_KEY` and `SALT`, generated at installation |
| `/etc/powerdns-admin/initial-admin-password` | first administrator's credentials, root only |
| `/var/lib/powerdns-admin/pda.db` | SQLite database |
| `powerdns-admin.service` | systemd unit, runs as the `powerdns-admin` user |
| `/usr/sbin/powerdns-admin-init` | creates the first administrator on an empty database |
| `/usr/sbin/powerdns-admin-flask` | runs the `flask` command line as the service user |
| `/usr/sbin/pda-import-docker-env` | imports the environment of a Docker container |

`SECRET_KEY` (32 random bytes, hex), `SALT` (bcrypt) and the first
administrator's password are generated on the machine at first
installation. The package contains no secret. Sign-up is off, the service
listens on the loopback interface only, and an existing database (upgrade
or import) is never given a new account or a changed setting.

The service runs with systemd sandboxing: read-only system, private `/tmp`,
no new privileges, write access to `/var/lib/powerdns-admin` only.

## Configuration

- Application settings: `/etc/powerdns-admin/config.py`. The file is
  commented. Environment variables from `secrets.env` take precedence over it.
- Listen address and workers: `/etc/powerdns-admin/gunicorn.conf.py`.
- Restart after a change: `sudo systemctl restart powerdns-admin`.
- Logs: `journalctl -u powerdns-admin`.

### MySQL, MariaDB or PostgreSQL

Both drivers are included. Create an empty database and a user, then add to
`/etc/powerdns-admin/secrets.env`:

```sh
DATABASE_DRIVER='mysql'
DATABASE_HOST='127.0.0.1'
DATABASE_NAME='powerdnsadmin'
DATABASE_USER='pdnsadmin'
DATABASE_PASSWORD='a long password'
```

Use `DATABASE_DRIVER='postgresql'` for PostgreSQL. Restart the service: the
tables are created at start. Data already in the SQLite database is not
copied.

### Reverse proxy

The service only listens on the loopback interface. To serve it to other
machines, put nginx or Apache in front with HTTPS. An nginx example is
installed in `/usr/share/doc/powerdns-admin/nginx.conf.example`; it also adds
security headers. `config.py` already trusts a proxy on the same host for the
login throttle (`AUTH_TRUSTED_PROXIES`). Once HTTPS works, set
`SESSION_COOKIE_SECURE = True` and `CSRF_COOKIE_SECURE = True` in `config.py`
(not before: over plain HTTP, sign-in would fail).

### Empty MySQL, MariaDB or PostgreSQL database

No account is created automatically on a database configured after
installation. Once the service has created the tables, run
`sudo powerdns-admin-init`.

More details: `/usr/share/doc/powerdns-admin/README.Debian`.

## Upgrading

```sh
sudo apt update && sudo apt upgrade
```

The service is stopped, the new version installed, the database migrated
and the service started again. Your configuration and secrets are kept.
Back up the database before upgrading.

After a distribution upgrade (for example Ubuntu 24.04 to a later release),
the Python version changes and the installed package stops working until a
package for the new release is installed. Only the distributions listed
above are built.

## Removal

```sh
sudo apt remove powerdns-admin   # keeps the database, configuration, secrets and user
sudo apt purge powerdns-admin    # deletes all of them
```

## Limitations

- amd64 only.
- The repository only holds the latest build for each distribution.
- The upstream Python dependencies are installed from PyPI at build time, at
  the versions pinned in upstream `requirements.txt`. Security fixes in
  these dependencies arrive with new upstream releases, not through Debian
  or Ubuntu security updates.
- The SQLite default suits a small installation. Use MySQL, MariaDB or
  PostgreSQL for several administrators working at the same time.

## Building

```sh
mkdir -p out
docker run --rm -v "$PWD/upstream:/src:ro" -v "$PWD:/packaging:ro" -v "$PWD/out:/out" \
  debian:trixie bash /packaging/build.sh trixie
docker run --rm -v "$PWD/out:/debs:ro" -v "$PWD:/packaging:ro" \
  debian:trixie bash /packaging/test.sh /debs
```

`upstream/` is a checkout of the PowerDNS-Admin release to package. Use
`ubuntu:24.04` and `noble` for Ubuntu. `repo/make-repo.sh` builds the signed
apt repository; `.github/workflows/build.yml` does all of it daily.

## License

PowerDNS-Admin is distributed under the MIT license. The packaging files in
this repository are under the MIT license too. The bundled Python and
JavaScript components keep their own licenses, listed in
`/usr/share/doc/powerdns-admin/`.

Maintainer: Florian Mifsud <contact@florianmifsud.fr>
