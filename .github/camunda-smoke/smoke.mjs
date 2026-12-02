import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { appendFile, readFile } from 'node:fs/promises';
import { setTimeout as sleep } from 'node:timers/promises';
import { chromium } from 'playwright';

const { env } = process;
const rehearsal = env.RECOVERY_REHEARSAL === 'true';
const runId = randomUUID();
const deploymentName = `camunda-smoke-${runId}`;
const processKey = `Smoke_${runId.replaceAll('-', '')}`;
const summary = [];

function required(name) {
  const value = env[name];
  if (!value?.trim()) throw new Error(`${name} is required`);
  return value;
}

function httpsUrl(name) {
  const url = new URL(required(name));
  assert(url.protocol === 'https:' && !url.username && !url.password && !url.search && !url.hash,
    `${name} must be an HTTPS URL without user info, query or fragment`);
  return url;
}

async function check(marker, test) {
  if (!test) {
    summary.push([marker, 'SKIP']);
    console.log(`${marker}: SKIP (prerequisite failed)`);
    return false;
  }
  try {
    await test();
    summary.push([marker, 'PASS']);
    console.log(`${marker}: PASS`);
    return true;
  } catch (error) {
    summary.push([marker, 'FAIL']);
    // Keep diagnostics on one line and do not print response bodies, credentials or browser state.
    console.error(`${marker}: FAIL - ${String(error.message).split('\n')[0]}`);
    process.exitCode = 1;
    return false;
  }
}

const api = httpsUrl('API_URL').href.replace(/\/+$/, '');
const cockpit = httpsUrl('COCKPIT_URL');
console.log(`API: ${api}; Cockpit: ${cockpit.href}`);
console.log(`Smoke deployment: ${deploymentName}`);

async function request(path, { method = 'GET', status = 200, json, form, auth = true } = {}) {
  const headers = { Accept: 'application/json' };
  if (auth && rehearsal) {
    headers.Authorization = `Basic ${Buffer.from(`rehearsal-smoke-operator:${required('OPERATOR_PASSWORD')}`).toString('base64')}`;
  } else if (auth) {
    headers.ServiceAuthorization = required('SERVICE_AUTHORIZATION');
  }
  if (json !== undefined) headers['Content-Type'] = 'application/json';
  const response = await fetch(`${api}${path}`, {
    method,
    headers,
    body: form ?? (json === undefined ? undefined : JSON.stringify(json)),
    redirect: 'manual',
    signal: AbortSignal.timeout(15_000),
  });
  if (response.status !== status) {
    await response.body?.cancel();
    throw new Error(`${method} ${path.split('?')[0]} returned HTTP ${response.status}; expected ${status}`);
  }
  if (status === 204 || status === 404) {
    await response.body?.cancel();
    return;
  }
  return response.json();
}

const rest = '/engine-rest';
const param = encodeURIComponent;
let deploymentId;
let definitionId;
let instanceId;
let uploadAttempted = false;
const definitions = () => request(`${rest}/process-definition?deploymentId=${param(deploymentId)}`);

const healthy = await check('APP_HEALTH', async () => {
  for (const path of ['/health/liveness', '/health']) {
    const result = await request(path, { auth: false });
    assert(result.status === 'UP', `${path} did not report UP`);
  }
});

await check('UI_COCKPIT', async () => {
  const options = {};
  if (rehearsal) {
    options.httpCredentials = {
      username: 'rehearsal-reviewer',
      password: required('REVIEWER_PASSWORD'),
      origin: cockpit.origin,
    };
  } else {
    const sessionVariable = env.DEPLOY_FRESH === 'true' ? 'ENTRA_STATE' : 'COCKPIT_STATE';
    const session = required(sessionVariable);
    try {
      options.storageState = JSON.parse(session);
    } catch (error) {
      if (!(error instanceof SyntaxError)) throw error;
      throw new Error(`${sessionVariable} is not valid Playwright storage-state JSON`);
    }
    assert(Array.isArray(options.storageState?.cookies) && Array.isArray(options.storageState?.origins),
      `${sessionVariable} must contain Playwright cookies and origins`);
  }
  const selector = required('COCKPIT_READY_SELECTOR');
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage(options);
    const response = await page.goto(cockpit.href, { waitUntil: 'domcontentloaded', timeout: 30_000 });
    const ready = page.locator(selector).first();
    if (env.DEPLOY_FRESH === 'true') {
      // The new Spring app has no existing session; start its normal Azure OAuth login.
      const login = page.locator('a[href="/oauth2/authorization/azure"]').first();
      if (new URL(page.url()).origin === cockpit.origin) {
        await login.or(ready).first().waitFor({ state: 'visible', timeout: 15_000 });
        if (await login.isVisible()) await login.click({ timeout: 15_000 });
      }
      try {
        await page.waitForURL(url => url.origin === cockpit.origin && url.pathname === cockpit.pathname,
          { timeout: 30_000 });
      } catch {
        throw new Error('HMCTS sign-in did not return to Cockpit; check the Entra session and callback registration');
      }
    } else {
      assert(response?.ok() && new URL(page.url()).origin === cockpit.origin,
        'Cockpit did not load at the approved origin; check the URL and test session');
    }
    try {
      await ready.waitFor({ state: 'visible', timeout: 15_000 });
    } catch (error) {
      if (error.name !== 'TimeoutError') throw error;
      throw new Error('Authenticated Cockpit marker did not appear; check the session and selector');
    }
    assert(new URL(page.url()).origin === cockpit.origin, 'Cockpit navigated away from the approved origin');
    if (rehearsal) {
      const forbidden = await page.request.post(new URL('/app/cockpit/default/__inspection_probe__', cockpit).href, {
        maxRedirects: 0,
        timeout: 15_000,
      });
      assert(forbidden.status() === 403, 'Rehearsal Cockpit did not block a write request');
    }
  } finally {
    await browser.close();
  }
});

try {
  const deployed = await check('BPMN_DEPLOYMENT', healthy ? async () => {
    if (rehearsal) await request(`${rest}/deployment`, { auth: false, status: 401 });
    const fixture = await readFile(new URL('./workflow.bpmn', import.meta.url), 'utf8');
    const bpmn = fixture.replace('SMOKE_PROCESS_KEY', processKey).replace('SMOKE_MESSAGE_NAME', runId);
    const form = new FormData();
    form.set('deployment-name', deploymentName);
    if (env.SMOKE_TENANT) form.set('tenant-id', env.SMOKE_TENANT);
    form.set('data', new Blob([bpmn], { type: 'application/xml' }), 'smoke.bpmn');
    required(rehearsal ? 'OPERATOR_PASSWORD' : 'SERVICE_AUTHORIZATION');
    uploadAttempted = true;
    const deployment = await request(`${rest}/deployment/create`, { method: 'POST', form });
    deploymentId = deployment.id;
    assert(deploymentId, 'Deployment response did not contain an ID');
    const found = await definitions();
    assert(found.length === 1 && found[0].key === processKey, 'Expected one definition with the smoke process key');
    definitionId = found[0].id;
    assert(definitionId, 'Definition response did not contain an ID');
  } : null);

  const started = await check('WORKFLOW_EXECUTION', deployed ? async () => {
    const response = await request(`${rest}/process-definition/${param(definitionId)}/start`, {
      method: 'POST',
      json: { businessKey: runId, variables: { smokeMarker: { value: runId, type: 'String' } } },
    });
    instanceId = response.id;
    assert(instanceId, 'Start response did not contain an instance ID');
    const instancePath = `${rest}/process-instance/${param(instanceId)}`;
    const active = await request(`${instancePath}/activity-instances`);
    assert(active.childActivityInstances?.some(activity => activity.activityId === 'WaitForMessage'),
      'Process is not waiting at the expected message event');
    const variable = await request(`${instancePath}/variables/smokeMarker`);
    assert(variable.value === runId, 'Runtime variable did not survive a separate API request');
    await request(`${rest}/message`, {
      method: 'POST',
      status: 204,
      json: { messageName: runId, processInstanceId: instanceId },
    });
  } : null);

  await check(rehearsal ? 'TARGETED_TIMER' : 'JOB_EXECUTOR', started ? async () => {
    if (rehearsal) {
      const jobs = await request(`${rest}/job?processInstanceId=${param(instanceId)}&timers=true`);
      assert(jobs.length === 1 && jobs[0].processInstanceId === instanceId && jobs[0].id,
        'Expected exactly one timer for the synthetic instance');
      await request(`${rest}/job/${param(jobs[0].id)}/execute`, { method: 'POST', status: 204 });
    }
    const deadline = Date.now() + 90_000;
    do {
      const instance = await request(`${rest}/history/process-instance/${param(instanceId)}`);
      if (instance.state === 'COMPLETED' && instance.endTime) return;
      await sleep(2_000);
    } while (Date.now() < deadline);
    throw new Error('Process did not complete through the timer within 90 seconds');
  } : null);
} finally {
  await check('CLEANUP', uploadAttempted ? async () => {
    if (!deploymentId) {
      const query = new URLSearchParams({ name: deploymentName });
      if (env.SMOKE_TENANT) query.set('tenantIdIn', env.SMOKE_TENANT);
      const found = await request(`${rest}/deployment?${query}`);
      assert(found.length === 1 && found[0].name === deploymentName && found[0].id,
        'Could not identify an exact deployment to clean up after the upload failure');
      deploymentId = found[0].id;
    }
    const path = `${rest}/deployment/${param(deploymentId)}`;
    await request(`${path}?cascade=true`, { method: 'DELETE', status: 204 });
    await request(path, { status: 404 });
    assert((await definitions()).length === 0, 'Definitions still exist for the deleted deployment');
  } : null);
  if (env.GITHUB_STEP_SUMMARY) {
    await appendFile(env.GITHUB_STEP_SUMMARY, [
      '## Camunda environment smoke', '', '| Check | Result |', '| --- | --- |',
      ...summary.map(([marker, result]) => `| ${marker} | ${result} |`), '',
      `Smoke deployment: \`${deploymentName}\``, '',
    ].join('\n'));
  }
}
