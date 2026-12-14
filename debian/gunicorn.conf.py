# /etc/powerdns-admin/gunicorn.conf.py
#
# gunicorn settings for the powerdns-admin service. This file is a conffile:
# your changes are kept on upgrade. Restart the service after editing:
#   systemctl restart powerdns-admin
#
# Reference: https://docs.gunicorn.org/en/stable/settings.html

# Listen on the loopback interface only. Put a reverse proxy (nginx, Apache)
# in front of it for remote access, see
# /usr/share/doc/powerdns-admin/nginx.conf.example
# To listen on a Unix socket instead, use for example:
#   bind = 'unix:/run/powerdns-admin/gunicorn.sock'
bind = '127.0.0.1:9191'

# Number of worker processes. Two is enough for a small team.
workers = 2

# Same timeout as the upstream Docker image (docker/production/entrypoint.sh).
timeout = 120

# Logs go to stderr, which systemd sends to the journal:
#   journalctl -u powerdns-admin
loglevel = 'info'
accesslog = '-'
errorlog = '-'
