"""Small, bounded, read-only HTTP load test using the Python standard library."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import math
import time
import urllib.request

URL = 'http://api-balancer:8080/tasks?limit=1'

def batch(n):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    rows = []
    for _ in range(n):
        t = time.perf_counter()
        try:
            with opener.open(urllib.request.Request(URL, headers={'Authorization': 'Bearer ' + token}), timeout=4) as r:
                body = json.load(r)
                backend = r.headers.get('X-FlowRun-Backend')
                result = backend if r.status == 200 and isinstance(body, list) and backend in ('api-a','api-b') else 'invalid'
        except Exception as exc:
            result = type(exc).__name__
        rows.append((result, (time.perf_counter()-t)*1000))
    return rows

if __name__ == '__main__':
    if any(b not in ('api-a','api-b') for b,_ in batch(4)):
        raise SystemExit('Warm-up failed')
    for concurrency in (1, 4, 8):
        t = time.perf_counter()
        with ThreadPoolExecutor(max_workers=concurrency) as pool:
            rows = [item for chunk in pool.map(batch,[80//concurrency]*concurrency) for item in chunk]
        elapsed = time.perf_counter()-t
        counts = Counter(b for b,_ in rows)
        ok = sorted(ms for b,ms in rows if b in ('api-a','api-b'))
        pct = {f'p{p}_ms':round(ok[math.ceil(p*len(ok)/100)-1],2) if ok else None for p in (50,95,99)}
        print(json.dumps(dict(clients=concurrency, requests=len(rows), seconds=round(elapsed,3),
              ok_rps=round(len(ok)/elapsed,2), errors=len(rows)-len(ok), counts=counts, **pct)), flush=True)
        if len(ok)!=len(rows) or not all(counts[b] for b in ('api-a','api-b')):
            raise SystemExit('Stopped: errors or missing backend')
