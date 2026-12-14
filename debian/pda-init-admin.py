#!/opt/powerdns-admin/venv/bin/python
"""Create the first PowerDNS-Admin administrator and close sign-up.

Installed as /usr/lib/powerdns-admin/pda-init-admin.py. Do not run it
directly: use /usr/sbin/powerdns-admin-init, which runs it as the
powerdns-admin user with the service environment and keeps the password
in a root-only file.

The script works inside the application (create_app() and the upstream
models), never with hand-written SQL:

  * it refuses to do anything when the database already holds a user;
  * it stores sign-up as disabled (setting "signup_enabled" = "False");
  * it creates a local user with the Administrator role through
    User.create_local_user(), which hashes the password with bcrypt and a
    fresh salt (powerdnsadmin/models/user.py);
  * it checks that the stored hash matches the password.

The password is read from the first line of standard input, so that it
never appears in a process list, a log or the output of apt.

Usage:
  pda-init-admin.py [--username NAME]      password on standard input
  pda-init-admin.py --check                print users=N, administrators=N
                                           and signup_enabled=True|False

Exit codes:
  0  account created (or --check done)
  1  error
  2  usage error
  3  the database already has at least one user: nothing was changed
  4  a user appeared while this script was running: sign-up was closed,
     no account was created, check the user list
"""

import argparse
import os
import re
import sys

APP_DIR = os.environ.get('PDA_APP_DIR', '/opt/powerdns-admin')
MIN_PASSWORD_LENGTH = 24
USERNAME_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}')

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_USAGE = 2
EXIT_HAS_USERS = 3
EXIT_RACE = 4


def fail(msg, code=EXIT_ERROR):
    print('pda-init-admin: ' + msg, file=sys.stderr)
    return code


def main(argv):
    parser = argparse.ArgumentParser(
        prog='pda-init-admin.py',
        description='Create the first PowerDNS-Admin administrator.')
    parser.add_argument('--username', default='admin',
                        help='name of the account to create (default: admin)')
    parser.add_argument('--check', action='store_true',
                        help='only print the number of users and the '
                             'sign-up setting, change nothing')
    args = parser.parse_args(argv)

    if not USERNAME_RE.fullmatch(args.username):
        return fail('invalid user name %r' % args.username, EXIT_USAGE)

    password = None
    if not args.check:
        password = sys.stdin.readline().rstrip('\r\n')
        if len(password) < MIN_PASSWORD_LENGTH or re.search(r'\s', password):
            return fail('expected a password of at least %d characters '
                        'without spaces on standard input'
                        % MIN_PASSWORD_LENGTH, EXIT_USAGE)

    # The application is not installed as a Python distribution: it lives
    # in APP_DIR, which is also the service's working directory.
    sys.path.insert(0, APP_DIR)
    from powerdnsadmin import create_app

    app = create_app()
    with app.app_context():
        from powerdnsadmin.lib.settings import AppSettings
        from powerdnsadmin.lib.setting_audit import queue_setting_change
        from powerdnsadmin.models.base import db
        from powerdnsadmin.models.role import Role
        from powerdnsadmin.models.setting import Setting
        from powerdnsadmin.models.user import User

        admin_role = Role.query.filter_by(name='Administrator').first()

        if args.check:
            admins = 0
            if admin_role is not None:
                admins = User.query.filter(
                    User.role_id == admin_role.id).count()
            print('users=%d' % User.query.count())
            print('administrators=%d' % admins)
            print('signup_enabled=%s' % bool(Setting().get('signup_enabled')))
            return EXIT_OK

        # 1. Never touch a database that already has accounts.
        existing = User.query.count()
        if existing:
            print('pda-init-admin: the database already has %d user(s); '
                  'nothing changed' % existing, file=sys.stderr)
            return EXIT_HAS_USERS

        if admin_role is None:
            return fail('role "Administrator" not found: apply the database '
                        'migrations first (flask db upgrade)')

        # 2. Close sign-up first, so that nobody can register (and become
        #    Administrator as the first user) while the account is created.
        #    Same row and audit entry as Setting.set(), but the value is
        #    stored as the string "False", the form used by Setting.toggle().
        row = Setting.query.filter(Setting.name == 'signup_enabled').first()
        if row is None:
            old_value = str(AppSettings.defaults['signup_enabled'])
            row = Setting(name='signup_enabled', value='False')
            db.session.add(row)
        else:
            old_value = row.value
            row.value = 'False'
        queue_setting_change('signup_enabled', old_value, 'False')
        db.session.commit()

        # 3. Check again: a registration may have slipped in before step 2.
        existing = User.query.count()
        if existing:
            return fail('%d user(s) appeared while sign-up was being closed; '
                        'no account created. Check the user list in the web '
                        'interface.' % existing, EXIT_RACE)

        # 4. Create the account with the upstream model.
        user = User(username=args.username,
                    plain_text_password=password,
                    firstname='Administrator',
                    lastname='',
                    email=None,
                    role_id=admin_role.id,
                    confirmed=True,
                    reload_info=False)
        result = user.create_local_user()
        if not result or not result.get('status'):
            return fail('could not create the account: %s'
                        % (result or {}).get('msg', 'unknown error'))

        from powerdnsadmin.routes.auth_session import record_user_event
        record_user_event('Created user {0}'.format(args.username),
                          args.username, 'powerdns-admin-init',
                          source_ip='', role='Administrator')

        # 5. Verify what was stored.
        stored = User.query.filter(User.username == args.username).first()
        if stored is None or stored.role_id != admin_role.id:
            return fail('the account was not stored as expected')
        probe = User(username=args.username, plain_text_password=password,
                     reload_info=False)
        if not probe.check_password(stored.password):
            return fail('the stored password hash does not match')

    print('pda-init-admin: account "%s" created with the Administrator role; '
          'sign-up disabled' % args.username)
    return EXIT_OK


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
