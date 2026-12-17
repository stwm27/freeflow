"""Role and session checks shared by the Compose and Kubernetes instances."""
import hashlib
import hmac
import logging
import secrets
from threading import BoundedSemaphore
from typing import Literal

from fastapi import APIRouter, Depends, HTTPException, Response
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel, ConfigDict, Field, SecretStr
from sqlalchemy import text

Role = Literal['viewer', 'operator', 'admin']
bearer = HTTPBearer(auto_error=False)
log = logging.getLogger('uvicorn.error')
# Bound memory use for concurrent logins on the 256 MiB API pods.
slots = BoundedSemaphore(2)


class StrictBody(BaseModel):
    model_config = ConfigDict(extra='forbid')


class Login(StrictBody):
    username: str = Field(pattern=r'^[A-Za-z0-9._-]{3,40}$')
    password: SecretStr = Field(min_length=12, max_length=128)


class NewUser(Login):
    role: Role


class ChangeRole(StrictBody):
    role: Role


def hash_password(password, salt=None):
    salt = salt if salt is not None else secrets.token_bytes(16)
    with slots:
        key = hashlib.scrypt(password.encode(), salt=salt, n=32768, r=8, p=3,
                             maxmem=64 * 1024 * 1024, dklen=32)
    return 'scrypt-v1$' + salt.hex() + '$' + key.hex()


def verify_password(password, encoded):
    salt = bytes.fromhex(encoded.split('$')[1]) if encoded else bytes(16)
    candidate = hash_password(password, salt)
    return hmac.compare_digest(candidate, encoded or '')


def fingerprint(token):
    return hashlib.sha256(token.encode()).hexdigest()


def issue_session(conn, user_id, minutes=480):
    token = secrets.token_urlsafe(32)
    conn.execute(text('DELETE FROM flow_sessions WHERE expires_at <= now()'))
    conn.execute(text("""
        INSERT INTO flow_sessions (token_hash, user_id, expires_at)
        VALUES (:digest, :uid, now() + :minutes * interval '1 minute')
    """), dict(digest=fingerprint(token), uid=user_id, minutes=minutes))
    return token


def insert_user(conn, username, encoded, role):
    row = conn.execute(text("""
        INSERT INTO flow_users (username, password_hash, role)
        VALUES (:username, :encoded, :role)
        ON CONFLICT (username) DO NOTHING RETURNING id, username, role
    """), dict(username=username.lower(), encoded=encoded, role=role)).mappings().one_or_none()
    if row is None:
        raise HTTPException(409, 'Username already exists')
    return dict(row)


def unauthorized():
    return HTTPException(401, 'Sign in required', headers={'WWW-Authenticate': 'Bearer'})


def register_access(app, engine):
    router = APIRouter()

    def current(auth: HTTPAuthorizationCredentials | None = Depends(bearer)):
        if not auth or auth.scheme.lower() != 'bearer':
            raise unauthorized()
        with engine.connect() as conn:
            row = conn.execute(text("""
                SELECT u.id, u.username, u.role FROM flow_sessions s
                JOIN flow_users u ON u.id = s.user_id
                WHERE token_hash = :digest AND expires_at > now()
            """), dict(digest=fingerprint(auth.credentials))).mappings().one_or_none()
        if row is None:
            raise unauthorized()
        return dict(row)

    def permit(*roles):
        def check(user=Depends(current)):
            if user['role'] not in roles:
                log.warning('rbac_denied uid=%s role=%s', user['id'], user['role'])
                raise HTTPException(403, 'Insufficient permissions')
            return user
        return check

    admin = permit('admin')
    write = permit('admin', 'operator')

    @router.post('/auth/login')
    def login(data: Login, response: Response):
        with engine.connect() as conn:
            row = conn.execute(text("""
                SELECT id, username, role, password_hash FROM flow_users
                WHERE username = :name
            """), dict(name=data.username.lower())).mappings().one_or_none()
        if not verify_password(data.password.get_secret_value(), row['password_hash'] if row else None):
            log.warning('login_failed')
            raise unauthorized()
        with engine.begin() as conn:
            user = conn.execute(text("""
                SELECT id, username, role FROM flow_users
                WHERE id=:uid AND password_hash=:ph FOR SHARE
            """), dict(uid=row['id'], ph=row['password_hash'])).mappings().one_or_none()
            if user is None:
                raise unauthorized()
            token = issue_session(conn, user['id'])
        response.headers['Cache-Control'] = 'no-store'
        return {'access_token': token, 'token_type': 'bearer', 'user': dict(user)}

    @router.get('/auth/me')
    def profile(user=Depends(current)):
        return user

    @router.post('/auth/logout', status_code=204)
    def logout(auth=Depends(bearer), user=Depends(current)):
        with engine.begin() as conn:
            conn.execute(text('DELETE FROM flow_sessions WHERE token_hash=:digest'),
                         dict(digest=fingerprint(auth.credentials)))
        return Response(status_code=204)

    @router.get('/users')
    def users(user=Depends(admin)):
        with engine.connect() as conn:
            return [dict(r) for r in conn.execute(text(
                "SELECT id, username, role FROM flow_users ORDER BY id"
            )).mappings()]

    @router.post('/users', status_code=201)
    def create(data: NewUser, user=Depends(admin)):
        if data.username.lower() == 'stage06-probe':
            raise HTTPException(409, 'Reserved account')
        encoded = hash_password(data.password.get_secret_value())
        with engine.begin() as conn:
            return insert_user(conn, data.username, encoded, data.role)

    @router.patch('/users/{uid}/role')
    def change(uid: int, data: ChangeRole, user=Depends(admin)):
        if uid == user['id']:
            raise HTTPException(409, 'Cannot change your own role')
        with engine.begin() as conn:
            # Serialize changes and recheck the caller to keep at least one admin.
            conn.execute(text('LOCK TABLE flow_users IN SHARE ROW EXCLUSIVE MODE'))
            if conn.execute(text("SELECT role FROM flow_users WHERE id=:uid"),
                            dict(uid=user['id'])).scalar_one_or_none() != 'admin':
                raise HTTPException(403, 'Insufficient permissions')
            row = conn.execute(text("""
                UPDATE flow_users SET role=:role WHERE id=:uid
                RETURNING id, username, role
            """), dict(uid=uid, role=data.role)).mappings().one_or_none()
            if row is None:
                raise HTTPException(404, 'User not found')
            if row['username'] == 'stage06-probe':
                raise HTTPException(409, 'Reserved account')
            conn.execute(text('DELETE FROM flow_sessions WHERE user_id=:uid'), dict(uid=uid))
        return dict(row)

    app.include_router(router)
    return current, write, admin
