"""Local administrator commands. No bootstrap HTTP endpoint."""
from getpass import getpass
from pathlib import Path
import secrets
import sys
from sqlalchemy import text
from main import engine
from access import hash_password, insert_user, issue_session


def setup():
    with engine.begin() as conn:
        conn.exec_driver_sql(Path(__file__).with_name('rbac.sql').read_text(encoding='utf-8'))
        if conn.execute(text("SELECT 1 FROM flow_users WHERE role='admin' LIMIT 1")).first():
            print('RBAC schema OK. Existing administrator kept.')
            return
    if not sys.stdin.isatty():
        raise SystemExit('Run docker compose exec task-api python manage.py setup with an interactive terminal.')
    secret = getpass('New password for admin (12-128 characters): ')
    if not 12 <= len(secret) <= 128 or secret != getpass('Repeat password: '):
        raise SystemExit('Invalid length or passwords differ. Run setup again.')
    encoded = hash_password(secret)
    with engine.begin() as conn:
        conn.execute(text('LOCK TABLE flow_users IN SHARE ROW EXCLUSIVE MODE'))
        if not conn.execute(text("SELECT 1 FROM flow_users WHERE role='admin' LIMIT 1")).first():
            insert_user(conn, 'admin', encoded, 'admin')
    print('RBAC schema OK. Administrator ready.')


def test_session():
    # The stage 6 test runner can issue a short-lived read-only session locally.
    with engine.begin() as conn:
        row = conn.execute(text("""
            SELECT id FROM flow_users WHERE username='stage06-probe' AND role='viewer'
        """)).first()
        if row is None:
            if conn.execute(text("SELECT 1 FROM flow_users WHERE username='stage06-probe'")).first():
                raise SystemExit('stage06-probe must be a viewer')
            uid = insert_user(conn, 'stage06-probe', hash_password(secrets.token_urlsafe(48)), 'viewer')['id']
        else:
            uid = row[0]
        if conn.execute(text("SELECT role FROM flow_users WHERE id=:uid FOR SHARE"),
                        dict(uid=uid)).scalar_one() != 'viewer':
            raise SystemExit('stage06-probe must be a viewer')
        token = issue_session(conn, uid, minutes=10)
    print(token)


if __name__ == '__main__':
    cmd = sys.argv[1:]
    if cmd == ['setup']:
        setup()
    elif cmd == ['test-session']:
        test_session()
    else:
        raise SystemExit('Expected setup or test-session')
