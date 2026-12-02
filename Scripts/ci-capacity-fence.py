"""Keep a measured peer's reservation until the external guest is gone."""

import json
import os
import time
import urllib.error
import urllib.request

context = 'capacity-experiment/' + os.environ['SAMPLE']
url = f"{os.environ['GITHUB_API_URL']}/repos/{os.environ['GITHUB_REPOSITORY']}/commits/{os.environ['GITHUB_SHA']}/statuses?per_page=100"
request = urllib.request.Request(url, headers={'Authorization': 'Bearer ' + os.environ['GH_TOKEN']})
start = time.monotonic()
while time.monotonic() - start < 240:
    try:
        with urllib.request.urlopen(request, timeout=8) as response:
            status = next((s for s in json.load(response) if s['context'] == context), None)
        if status and status['state'] == 'success':
            print(f'Experiment released after {time.monotonic() - start:.2f}s')
            break
    except (TimeoutError, urllib.error.URLError):
        pass
    time.sleep(2)
else:
    raise SystemExit('Experiment reservation deadline elapsed')
