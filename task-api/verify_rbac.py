"""Local end-to-end checks for the running Compose API. Run from task-api."""
import json
import secrets
from urllib import request, error
from sqlalchemy import text
from main import engine
from access import fingerprint, issue_session


def check(method, path, expected, token=None, data=None):
    headers = {'Content-Type': 'application/json'}
    if token:
        headers['Authorization'] = 'Bearer ' + token
    req = request.Request('http://127.0.0.1:8000' + path,
                          data=json.dumps(data).encode() if data else None,
                          headers=headers, method=method)
    try:
        with request.urlopen(req, timeout=10) as response:
            status = response.status
            obj = json.load(response) if status != 204 else None
    except error.HTTPError as exc:
        status, obj = exc.code, None
    if status != expected:
        raise SystemExit(f'{method} {path}: expected {expected}, got {status}')
    print(method, path, status)
    return obj


def verify():
    # Docker exec already has DB privileges. Never put admin credentials in scripts.
    with engine.begin() as conn:
        admin_id = conn.execute(text("SELECT id FROM flow_users WHERE role='admin' LIMIT 1")).scalar_one()
        admin = issue_session(conn, admin_id, minutes=2)
    login = dict(username='check-' + secrets.token_hex(10), password=secrets.token_urlsafe(24))
    uid = None
    try:
        check('GET', '/tasks', 401)
        uid = check('POST', '/users', 201, admin, dict(**login, role='viewer'))['id']
        viewer = check('POST', '/auth/login', 200, data=login)['access_token']
        check('GET', '/tasks?limit=1', 200, viewer)
        check('GET', '/users', 403, viewer)
        check('POST', '/tasks/0/runs', 403, viewer)
        check('PATCH', f'/users/{uid}/role', 200, admin, {'role': 'operator'})
        check('GET', '/tasks', 401, viewer)
        operator = check('POST', '/auth/login', 200, data=login)['access_token']
        assert check('GET', '/auth/me', 200, operator)['role'] == 'operator'
        check('DELETE', '/tasks/0', 403, operator)
        check('POST', '/auth/logout', 204, operator)
        check('GET', '/tasks', 401, operator)
    finally:
        with engine.begin() as conn:
            conn.execute(text('DELETE FROM flow_sessions WHERE token_hash=:h'), {'h': fingerprint(admin)})
            if uid is not None:
                conn.execute(text('DELETE FROM flow_users WHERE id=:uid AND username=:name'),
                             {'uid': uid, 'name': login['username']})
    print('COMPOSE RBAC OK')


if __name__ == '__main__':
    verify()
