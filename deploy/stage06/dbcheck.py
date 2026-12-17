import os
import psycopg
import redis
errors = []
try:
    with psycopg.connect(host=os.environ['POSTGRES_HOST'], user=os.environ['POSTGRES_USER'],
                         dbname=os.environ['POSTGRES_DB'], password=os.environ['POSTGRES_PASSWORD'],
                         connect_timeout=7, options='-c statement_timeout=3000') as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT id FROM tasks LIMIT 1")
    print("PostgreSQL SELECT OK", flush=True)
except Exception as exc:
    errors.append("PostgreSQL FAILED: " + type(exc).__name__)
try:
    if not redis.Redis.from_url(os.environ['REDIS_URL'], socket_timeout=6,
                                socket_connect_timeout=5).ping():
        raise RuntimeError()
    print("Redis PING OK", flush=True)
except Exception as exc:
    errors.append("Redis FAILED: " + type(exc).__name__)
if errors:
    raise SystemExit("\n".join(errors))
