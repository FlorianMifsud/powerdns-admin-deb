# /etc/powerdns-admin/config.py
#
# Production configuration for PowerDNS-Admin, installed by the
# powerdns-admin Debian package. This file is a conffile: your changes are
# kept on upgrade. Restart the service after editing it:
#   systemctl restart powerdns-admin
#
# How settings are combined (see powerdnsadmin/__init__.py in the
# application):
#   1. powerdnsadmin/default_config.py (built-in defaults)
#   2. this file (loaded through the FLASK_CONF environment variable)
#   3. environment variables, from /etc/powerdns-admin/secrets.env and the
#      systemd unit. An environment variable always wins over this file.
#
# Secrets are NOT stored here. SECRET_KEY and SALT were generated at
# installation time and live in /etc/powerdns-admin/secrets.env
# (mode 0640, root:powerdns-admin).

import os

### Secrets ###################################################################

# Read from the environment (secrets.env). The application refuses to start
# if SECRET_KEY is missing, shorter than 32 characters or a published
# default, or if SALT is not a valid bcrypt salt.
SECRET_KEY = os.environ.get('SECRET_KEY')
SALT = os.environ.get('SALT')

### Database ##################################################################

# Default: SQLite file in the state directory owned by the powerdns-admin
# user. Four slashes: "sqlite:///" followed by an absolute path.
SQLALCHEMY_DATABASE_URI = 'sqlite:////var/lib/powerdns-admin/pda.db'

# To use MySQL/MariaDB or PostgreSQL, the simplest way is to leave this file
# alone and add DATABASE_* variables to /etc/powerdns-admin/secrets.env, so the
# password stays in the protected file. The application builds the URI and
# percent-encodes the user and password itself. They override the SQLite
# line above. Example for secrets.env (one variable per line, values in
# single quotes, no comment at the end of a line):
#
#   DATABASE_DRIVER='mysql'
#   DATABASE_HOST='127.0.0.1'
#   DATABASE_PORT='3306'
#   DATABASE_NAME='powerdnsadmin'
#   DATABASE_USER='pdnsadmin'
#   DATABASE_PASSWORD='change this'
#   DATABASE_EXTRA_PARAMS='charset=utf8mb4'
#
# DATABASE_DRIVER accepts mysql, mariadb, postgres, postgresql or sqlite.
# DATABASE_PORT and DATABASE_EXTRA_PARAMS are optional; the extra parameters
# must already be URL-encoded.
#
# You can also write the URI here. Special characters in the password must
# then be percent-encoded.
#
# MySQL / MariaDB (driver: mysqlclient, included):
# SQLALCHEMY_DATABASE_URI = 'mysql://pdnsadmin:PASSWORD@127.0.0.1/powerdnsadmin?charset=utf8mb4'
#
# PostgreSQL (driver: psycopg 3, included; "postgresql://" selects it):
# SQLALCHEMY_DATABASE_URI = 'postgresql://pdnsadmin:PASSWORD@127.0.0.1/powerdnsadmin'

SQLALCHEMY_TRACK_MODIFICATIONS = True

### Sessions ##################################################################

# Server-side sessions stored in the application database.
SESSION_TYPE = 'sqlalchemy'

### Sign-up ###################################################################

# Self-registration is off. On a new database the first registered account
# becomes Administrator, so an open sign-up page is a risk as soon as the
# site is reachable. The package creates the first administrator itself
# (see /etc/powerdns-admin/initial-admin-password and powerdns-admin-init).
#
# This value is only a default: once an administrator saves the
# Authentication settings in the web interface, the value stored in the
# database is used instead.
SIGNUP_ENABLED = False

### Listen address ############################################################

# The service listens where /etc/powerdns-admin/gunicorn.conf.py says
# (127.0.0.1:9191 by default). These two values are only used by run.py,
# the upstream development server.
BIND_ADDRESS = '127.0.0.1'
PORT = 9191

### Reverse proxy and HTTPS ###################################################

# Proxies allowed to tell the login throttle the real client address
# (X-Forwarded-For). The default trusts a proxy on this host (nginx or
# Apache on the loopback interface): without it, every client behind the
# proxy shares one throttle bucket and a few failed logins can lock out
# everyone. If no proxy runs on this host, you may set it to [] so that
# local processes cannot choose their throttle bucket. Add the address of a
# proxy running on another machine if you use one.
AUTH_TRUSTED_PROXIES = ['127.0.0.1/32', '::1/128']

# Cookie flags. HttpOnly and SameSite=Lax are already the defaults.
SESSION_COOKIE_HTTPONLY = True
SESSION_COOKIE_SAMESITE = 'Lax'
CSRF_COOKIE_HTTPONLY = True

# Once the site is served over HTTPS (reverse proxy), mark the cookies as
# secure. Do not set them while you use plain HTTP (for example the SSH
# tunnel to http://localhost:9191): the session and CSRF cookies would no
# longer be sent back by every browser and sign-in would fail.
# SESSION_COOKIE_SECURE = True
# CSRF_COOKIE_SECURE = True

# HSTS_ENABLED = True makes the application itself redirect plain HTTP
# requests to HTTPS and send the Strict-Transport-Security header. It breaks
# access through the SSH tunnel. Prefer the header in the nginx site
# (/usr/share/doc/powerdns-admin/nginx.conf.example).
# HSTS_ENABLED = True

# Scheme used for external OAuth redirect URIs. True forces https.
# SERVER_EXTERNAL_SSL = True

### PowerDNS API ##############################################################

# Enter the PowerDNS API URL and key in Settings > Server (stored in the
# database). To manage them here instead, put PDNS_API_URL and PDNS_API_KEY
# in /etc/powerdns-admin/secrets.env; they then appear read-only in the web
# interface. Do not set them to an empty string here: an empty value in
# the configuration also locks the field in the web interface.

### Debugging #################################################################

# Never set FLASK_DEBUG, SAML_DEBUG or MAIL_DEBUG on a production system.
# For more log output, set PDNS_ADMIN_LOG_LEVEL='DEBUG' in secrets.env and
# restart; debug logs may contain user names and directory data.

### CAPTCHA ###################################################################

CAPTCHA_ENABLE = True
CAPTCHA_LENGTH = 6
CAPTCHA_WIDTH = 160
CAPTCHA_HEIGHT = 60
CAPTCHA_SESSION_KEY = 'captcha_image'

### Mail (account confirmation, optional) #####################################

# MAIL_SERVER = 'localhost'
# MAIL_PORT = 25
# MAIL_DEBUG = False
# MAIL_USE_TLS = False
# MAIL_USE_SSL = False
# MAIL_USERNAME = None
# MAIL_PASSWORD = None
# MAIL_DEFAULT_SENDER = ('PowerDNS-Admin', 'noreply@example.org')

### SAML (optional) ###########################################################

# SAML_ENABLED = False
# SAML_METADATA_URL = 'https://idp.example.org/FederationMetadata/2007-06/FederationMetadata.xml'
# SAML_SP_ENTITY_ID = 'https://powerdns-admin.example.org'
#
# Use your own certificate and key. They must be readable by the
# powerdns-admin user. Without them, a self-signed pair is generated in
# /var/lib/powerdns-admin/ on first use.
# SAML_CERT = '/etc/powerdns-admin/saml.crt'
# SAML_KEY = '/etc/powerdns-admin/saml.key'

# Other settings (LDAP, OIDC, PowerDNS API URL and key...) are documented in
# the upstream wiki: docs/wiki/configuration/ in the PowerDNS-Admin
# repository. Most of them can also be set from the web interface.
