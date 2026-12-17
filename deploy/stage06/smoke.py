import collections, json, urllib.request, time
counts = collections.Counter()
open_url = urllib.request.build_opener(urllib.request.ProxyHandler({})).open
for attempt in range(10):
    try:
        with open_url('http://api-balancer:8080/health', timeout=4) as r:
            if json.load(r)['status'] == 'ok':
                break
    except OSError:
        time.sleep(1)
else:
    raise SystemExit('HAProxy health failed')
for i in range(10):
    with open_url('http://api-balancer:8080/tasks?limit=1', timeout=6) as r:
        name = r.headers.get('X-FlowRun-Backend')
        if r.status != 200 or not isinstance(json.load(r), list) or name not in ('api-a','api-b'):
            raise SystemExit('Unexpected response or missing backend header')
        counts[name] += 1
print('HTTP 200 /tasks:', dict(counts))
if len(counts) != 2:
    raise SystemExit('Only one backend answered')
