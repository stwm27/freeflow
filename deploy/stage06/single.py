import urllib.request, json
open_url = urllib.request.build_opener(urllib.request.ProxyHandler({})).open
for i in range(5):
    with open_url(urllib.request.Request('http://api-balancer:8080/tasks?limit=1', headers={'Authorization': 'Bearer ' + token}), timeout=6) as r:
        if r.status != 200 or r.headers.get('X-FlowRun-Backend') != 'api-b' or not isinstance(json.load(r),list):
            raise SystemExit('Unexpected backend or response')
print('api-a stopped; api-b answered 5/5')
