import assert from 'node:assert/strict';
import { lookup } from 'node:dns/promises';
import { readFileSync } from 'node:fs';
import { isIPv4 } from 'node:net';

function range(cidr) {
  const [ip, bits, ...extra] = cidr.split('/');
  assert(isIPv4(ip) && /^\d{1,2}$/.test(bits) && Number(bits) <= 32 && !extra.length,
    `Expected an IPv4 CIDR: ${cidr}`);
  const size = 2 ** (32 - Number(bits));
  const address = ip.split('.').reduce((value, octet) => value * 256 + Number(octet), 0);
  return [Math.floor(address / size) * size, Math.floor(address / size) * size + size - 1];
}

const vnet = JSON.parse(readFileSync(process.argv[2], 'utf8'));
const prefixes = vnet.addressSpace.addressPrefixes.map(range);
const withinVnet = cidr => {
  const [first, last] = range(cidr);
  return prefixes.some(([low, high]) => first >= low && last <= high);
};

assert(prefixes.length && vnet.virtualNetworkPeerings?.length === 0, 'Preview VNet must not have any peerings');
if (process.argv[3] === '--dns') {
  for (const host of process.argv.slice(4)) {
    const addresses = await lookup(host, { all: true });
    assert(addresses.length && addresses.every(({ address }) => isIPv4(address) && withinVnet(`${address}/32`)),
      'A rehearsal endpoint resolves outside the Preview VNet');
  }
} else {
  const { items } = JSON.parse(readFileSync(process.argv[3], 'utf8'));
  const names = items.map(policy => policy.metadata.name).sort();
  assert.deepEqual(names, ['rehearsal-allowed-traffic', 'rehearsal-default-deny'],
    'Unexpected policies in the dedicated rehearsal namespace');
  for (const { metadata, spec } of items) {
    assert.deepEqual(spec.podSelector, {});
    assert.deepEqual([...spec.policyTypes].sort(), ['Egress', 'Ingress']);
    for (const [direction, peer] of [['ingress', 'from'], ['egress', 'to']]) {
      const rules = spec[direction] ?? [];
      if (metadata.name === 'rehearsal-default-deny') {
        assert.deepEqual(rules, []);
      } else {
        assert(rules.length, `Missing rehearsal ${direction} exceptions`);
        for (const rule of rules) {
          assert(rule[peer]?.length && rule.ports?.length && rule.ports.every(port => Number.isInteger(port.port)
            && port.port >= 1 && (port.endPort ?? port.port) === port.port),
          `Each rehearsal ${direction} rule needs explicit CIDRs and individual ports`);
          assert(rule[peer].every(entry => Object.keys(entry).length === 1 && entry.ipBlock?.cidr
            && withinVnet(entry.ipBlock.cidr)), `Rehearsal ${direction} allows traffic outside the Preview VNet`);
        }
      }
    }
  }
}
