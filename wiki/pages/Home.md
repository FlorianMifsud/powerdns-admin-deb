Debian and Ubuntu packages of [PowerDNS-Admin](https://github.com/PowerDNS-Admin/PowerDNS-Admin),
the web interface for the PowerDNS Authoritative Server. This is not an
official package of the PowerDNS-Admin project.

After `apt install powerdns-admin`, PowerDNS-Admin runs as a systemd service
on `127.0.0.1:9191` with an SQLite database.

## Pages

- [Installation](Installation): supported distributions, apt repository,
  first sign-in
- [Configuration](Configuration): where the files are, MySQL/MariaDB and
  PostgreSQL, nginx in front, listening on the network
- [Upgrade and removal](Upgrade-and-removal)
- [Troubleshooting](Troubleshooting): logs, a service that does not start,
  port in use, lost administrator password

Moving an existing installation to the package:

- [Migrate from Docker](Migrate-from-Docker): from the upstream Docker image
- [Migrate from a manual install](Migrate-from-a-manual-install): from an
  installation made by hand with `git clone` and a Python virtual
  environment

Report packaging problems in the
[issues of this repository](https://github.com/FlorianMifsud/powerdns-admin-deb/issues),
and application problems upstream.
