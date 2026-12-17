import base64, json, os
keys = ('POSTGRES_USER', 'POSTGRES_DB', 'POSTGRES_PASSWORD')
values = {k: base64.b64encode(os.environ[k].encode()).decode() for k in keys}
assert all(values.values())
assert os.environ['REDIS_URL'] == 'redis://redis:6379/0', 'Unexpected Redis configuration'
print(json.dumps(dict(apiVersion='v1', kind='Secret', metadata=dict(name='api-db', namespace='flowrun-s6'), data=values)))
