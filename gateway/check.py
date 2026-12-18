"""HTTPS client for the dedicated lab namespace. Only fixed fixtures and hostnames."""
import hashlib
import http.client
import json
import socket
import ssl
import sys
import time
from pathlib import Path

CA = Path('/trust/ca.crt')
host = 'edge'
context = ssl.create_default_context(cafile=str(CA))
context.minimum_version = ssl.TLSVersion.TLSv1_2
spoof = {'X-Forwarded-For': '127.0.0.1', 'X-Real-IP': '127.0.0.1',
         'Forwarded': 'for=127.0.0.1', 'X-FlowRun-IP': '127.0.0.1'}


def send(path, expected, headers=None, rule=None, *, source=None, fingerprint=False):
    conn = http.client.HTTPSConnection(host, 8443, timeout=8, context=context,
                                       source_address=(source, 0) if source else None)
    try:
        conn.connect()
        key = hashlib.sha256(conn.sock.getpeercert(binary_form=True)).hexdigest()
        addr = conn.sock.getsockname()[0]
        if fingerprint:
            print('SHA256=' + key)
            return key
        conn.request('GET', path, headers=headers or {})
        response = conn.getresponse()
        data = response.read()
        if response.status != expected:
            raise SystemExit(f'{addr} {path}: expected {expected}, got {response.status}, retry-after={response.getheader("Retry-After")}')
        if rule is not None and response.getheader('X-FlowRun-Rule') != rule:
            raise SystemExit(f'Missing rule {rule}')
        if expected in (403, 429) and response.getheader('X-FlowRun-Backend'):
            raise SystemExit('Request unexpectedly reached backend')
        return addr, response, data
    finally:
        conn.close()


def main(mode):
    global host
    if mode in ('fingerprint', 'health'):
        host = '127.0.0.1'
        if mode == 'fingerprint':
            send('/', 200, fingerprint=True)
            return
        ip, response, data = send('/api/health', 200)
        assert json.loads(data)['status'] == 'ok'
        print('HTTPS verified: /api/health 200', response.getheader('X-FlowRun-Backend'))
    elif mode == 'deny':
        ip, _, _ = send('/api/health', 403, spoof, 'ACL-01')
        print('ACL-01 DENY', ip, '403 even with forged X-Forwarded-For')
    elif mode == 'rules':
        ip, r, body = send('/api/health', 200, spoof)
        assert json.loads(body)['status'] == 'ok'
        chain = [r.getheader(k) for k in ('X-FlowRun-Edge', 'X-FlowRun-Proxy', 'X-FlowRun-Seen')]
        if chain != [ip, ip, ip]:
            raise SystemExit(f'IP mismatch: client {ip}, edge/proxy/API {chain}')
        print('ACL ALLOW', ip, '200, edge/proxy/API', *chain)
        assert b'FlowRun' in send('/', 200)[2]
        send('/api/tasks', 401)
        _, r, tasks = send('/api/tasks?limit=1', 200, {'Authorization': 'Bearer ' + sys.stdin.readline().strip()})
        assert isinstance(json.loads(tasks), list)
        print('UI 200, anonymous 401, viewer 200')
        names = {send('/api/hello?q=FlowRun', 200)[1].getheader('X-FlowRun-Backend') for _ in range(3)}
        if names != {'api-a', 'api-b'}:
            raise SystemExit('Expected both HAProxy backends: ' + str(names))
        print('HTTPS -> HAProxy -> api-a and api-b OK')
        send('/api/hello?q=1%27%20OR%20%271%27%3D%271', 403)
        send('/api/demo/%2e%2e/hello', 403)
        print('Query and path fixtures rejected with 403, check ModSecurity IDs in logs')
    elif mode == 'rate':
        start = time.monotonic()
        for i in range(10):
            ip, _, _ = send('/api/health', 200, spoof if i % 2 else {})
        _, r, _ = send('/', 429, spoof, '10001')
        assert int(r.getheader('Retry-After')) > 0
        assert time.monotonic() - start < 60
        print('10001', ip, '10 x 200, request 11 -> 429')
    elif mode == 'after':
        print('After 61 seconds', send('/api/health', 200)[0], '200')
    else:
        raise SystemExit('Unknown check')


if __name__ == '__main__':
    main(sys.argv[1])
