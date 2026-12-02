const { setTimeout: sleep } = require('node:timers/promises');

async function waitForCleanup() {
  const { GITHUB_API_URL, GITHUB_REPOSITORY, GITHUB_SHA, GH_TOKEN, SAMPLE } = process.env;
  const url = new URL(GITHUB_API_URL + '/repos/' + GITHUB_REPOSITORY + '/commits/' + GITHUB_SHA + '/statuses?per_page=100');
  const start = Date.now();
  while (Date.now() - start < 240_000) {
    const response = await fetch(url, {
      headers: { authorization: 'Bearer ' + GH_TOKEN },
      signal: AbortSignal.timeout(8_000),
    }).catch(() => undefined);
    if (response?.ok) {
      const records = await response.json();
      const status = records.find(s => s.context === 'capacity-experiment/' + SAMPLE);
      if (status?.state === 'success') {
        console.log('Experiment released after ' + ((Date.now() - start) / 1000).toFixed(2) + 's');
        return;
      }
    }
    await sleep(2_000);
  }
  throw new Error('Experiment reservation deadline elapsed');
}
waitForCleanup().catch(e => { console.error(e.message); process.exitCode = 1; });
