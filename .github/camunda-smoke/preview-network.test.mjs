import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(new URL('./preview-network.mjs', import.meta.url));

function run(t, { cidr = '10.10.2.0/24', peered = false, extraPolicy = false } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'preview-network-'));
  const vnet = join(dir, 'vnet.json');
  const policies = join(dir, 'policies.json');
  t.after(() => {
    rmSync(vnet);
    rmSync(policies);
    rmdirSync(dir);
  });
  writeFileSync(vnet, JSON.stringify({
    addressSpace: { addressPrefixes: ['10.10.0.0/16'] },
    virtualNetworkPeerings: peered ? [{ name: 'hub' }] : [],
  }));
  const policy = (name, rules = {}) => ({
    metadata: { name },
    spec: { podSelector: {}, policyTypes: ['Ingress', 'Egress'], ...rules },
  });
  const ingress = [{ from: [{ ipBlock: { cidr: '10.10.1.0/24' } }], ports: [{ port: 8999 }] }];
  const egress = [{ to: [{ ipBlock: { cidr } }], ports: [{ port: 5432 }] }];
  const items = [policy('rehearsal-default-deny'), policy('rehearsal-allowed-traffic', { ingress, egress })];
  if (extraPolicy) items.push(policy('other-policy', { egress: [{}] }));
  writeFileSync(policies, JSON.stringify({ items }));
  return spawnSync(process.execPath, [script, vnet, policies], { encoding: 'utf8' });
}

test('allows an unpeered Preview VNet with the restricted policies', t => {
  const result = run(t);
  assert.equal(result.status, 0, result.stderr);
});

test('rejects peering even when the policies are restricted', t => {
  const result = run(t, { peered: true });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /must not have any peerings/);
});

test('rejects a range that crosses the Preview VNet boundary', t => {
  const result = run(t, { cidr: '10.10.0.0/15' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /allows traffic outside the Preview VNet/);
});

test('rejects extra policies that may add wider access', t => {
  const result = run(t, { extraPolicy: true });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Unexpected policies/);
});
