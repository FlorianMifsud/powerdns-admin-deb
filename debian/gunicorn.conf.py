# /etc/powerdns-admin/gunicorn.conf.py
#
# gunicorn settings for the powerdns-admin service. This file is a conffile:
# your changes are kept on upgrade. Restart the service after editing:
#   systemctl restart powerdns-admin
#
# Reference: https://docs.gunicorn.org/en/stable/settings.html

# Listen on the loopback interface only, over IPv4 and IPv6. Put a reverse
# proxy (nginx, Apache) in front of it for remote access, see
# /usr/share/doc/powerdns-admin/nginx.conf.example
# To listen on every address of the machine, IPv4 and IPv6 (plain HTTP,
# trusted networks only, see README.Debian):
#   bind = '[::]:9191'
# To listen on a Unix socket instead, use for example:
#   bind = 'unix:/run/powerdns-admin/socket'
# /run/powerdns-admin is created by systemd with mode 0750 for the
# powerdns-admin user, so a web server running as another user cannot reach
# the socket until you also run "systemctl edit powerdns-admin" and add:
#   [Service]
#   RuntimeDirectoryMode=0755
# See /usr/share/doc/powerdns-admin/migrate-from-source.md, "Web server".
import socket as _socket

bind = ['127.0.0.1:9191']
# Add the IPv6 loopback address when the machine has IPv6. A machine with
# IPv6 disabled cannot bind [::1], and gunicorn would refuse to start.
try:
    _probe = _socket.socket(_socket.AF_INET6, _socket.SOCK_STREAM)
    try:
        _probe.bind(('::1', 0))
        bind.append('[::1]:9191')
    finally:
        _probe.close()
except OSError:
    pass

# Number of worker processes. Two is enough for a small team.
workers = 2

# Same timeout as the upstream Docker image (docker/production/entrypoint.sh).
timeout = 120

# Logs go to stderr, which systemd sends to the journal:
#   journalctl -u powerdns-admin
loglevel = 'info'
accesslog = '-'
errorlog = '-'
