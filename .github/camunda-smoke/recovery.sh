#!/usr/bin/env bash
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }

namespace=camunda-rehearsal
db_user=camunda_rehearsal
kube=(--context "$KUBE_CONTEXT" --namespace "$namespace")
helm_target=(--kube-context "$KUBE_CONTEXT" --namespace "$namespace")

[[ "$RESTORE_TIME" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail 'Use an explicit UTC restore point'
[[ -n "$KUBE_CONTEXT" && "$RESOURCE_GROUP" == *rehearsal* && -n "$APP_DB_PASSWORD" ]] ||
  fail 'The dedicated rehearsal environment must be configured'
[[ "$SOURCE_ID" == /subscriptions/*/resourceGroups/*/providers/Microsoft.DBforPostgreSQL/flexibleServers/* &&
   "$SUBNET_ID" == /subscriptions/*/resourceGroups/*/providers/Microsoft.Network/virtualNetworks/*/subnets/* &&
   "$DNS_ZONE_ID" == /subscriptions/*/resourceGroups/*/providers/Microsoft.Network/privateDnsZones/* ]] ||
  fail 'Configure full Azure resource IDs for the approved source, subnet and private DNS zone'

node --input-type=module <<'JS'
import assert from 'node:assert/strict';
const e = process.env;
const api = new URL(e.API_URL);
const ui = new URL(e.COCKPIT_URL);
for (const url of [api, ui]) {
  assert(url.protocol === 'https:' && url.hostname.includes('rehearsal') && !url.port &&
    !url.username && !url.password && !url.search && !url.hash, 'Use dedicated rehearsal HTTPS URLs');
}
assert(api.hostname !== ui.hostname && api.pathname === '/' && /^\/app\/cockpit\/[^/]+\/?$/.test(ui.pathname));
assert(/@sha256:[a-f0-9]{64}$/.test(e.CAMUNDA_IMAGE), 'Pin an image containing the rehearsal access restrictions');
assert(/^camunda_rehearsal_[a-z0-9_]+$/.test(e.S2S_SERVICE), 'Use a dedicated rehearsal service identity');
const s2s = new URL(e.S2S_URL);
assert(['http:', 'https:'].includes(s2s.protocol) && !s2s.username && !s2s.password,
  'Configure the approved rehearsal service-auth endpoint');
JS

# These are prerequisites owned by PlatOps, not permissions for this workflow to change networking.
kubectl "${kube[@]}" get networkpolicy rehearsal-default-deny -o json |
  jq -e '.spec | .podSelector == {} and
    ((.policyTypes | sort) == ["Egress","Ingress"]) and
    ((.ingress // []) == []) and ((.egress // []) == [])' >/dev/null ||
  fail 'Missing default-deny rehearsal network policy'
kubectl "${kube[@]}" get networkpolicy rehearsal-allowed-traffic >/dev/null
az network vnet subnet show --ids "$SUBNET_ID" -o json |
  jq -e '.networkSecurityGroup.id and
    any(.delegations[]; .serviceName == "Microsoft.DBforPostgreSQL/flexibleServers")' >/dev/null ||
  fail 'The dedicated database subnet must be delegated and have an NSG'
existing_releases=$(helm list "${helm_target[@]}" --all --filter '^camunda-rehearsal-(api|ui)$' --short)
[[ -z "$existing_releases" ]] ||
  fail 'Remove the previous rehearsal Helm releases before starting another run'
helm dependency build ../../charts/camunda-bpm

source=${SOURCE_ID##*/}
[[ ! "$source" =~ (^|[-_])(prod|production|preprod)([-_]|$) ]] || fail 'Production and preproduction sources are excluded'
source_network=$(az postgres flexible-server show --ids "$SOURCE_ID" --query network.publicNetworkAccess -o tsv)
[[ "$source_network" == Disabled ]] || fail 'The approved source must be a private-access server'
server="camunda-rehearsal-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
printf '### Rehearsal resources\n\n- Azure server: `%s` in `%s`\n- AKS namespace: `%s`\n- Releases: `camunda-rehearsal-api`, `camunda-rehearsal-ui`\n- Cockpit: %s\n' \
  "$server" "$RESOURCE_GROUP" "$namespace" "$COCKPIT_URL" >> "$GITHUB_STEP_SUMMARY"
az postgres flexible-server restore --source-server "$SOURCE_ID" --resource-group "$RESOURCE_GROUP" \
  --name "$server" --restore-time "$RESTORE_TIME" --subnet "$SUBNET_ID" --private-dns-zone "$DNS_ZONE_ID" \
  --yes --only-show-errors --output none

target=$(az postgres flexible-server show --resource-group "$RESOURCE_GROUP" --name "$server" --output json)
jq -e --arg subnet "$SUBNET_ID" --arg dns "$DNS_ZONE_ID" '
  .state == "Ready" and .network.publicNetworkAccess == "Disabled" and
  (.network.delegatedSubnetResourceId | ascii_downcase) == ($subnet | ascii_downcase) and
  (.network.privateDnsZoneArmResourceId | ascii_downcase) == ($dns | ascii_downcase)' <<< "$target" >/dev/null ||
  fail 'The restored server did not match the approved private network configuration'

unset PGSERVICE PGHOSTADDR PGOPTIONS
export PGHOST PGUSER PGPORT=5432 PGSSLMODE=verify-full PGCONNECT_TIMEOUT=10
export PGSSLROOTCERT="${PGSSLROOTCERT:-system}"
PGHOST=$(jq -er '.fullyQualifiedDomainName' <<< "$target")
PGUSER=$(jq -er '.administratorLogin' <<< "$target")
[[ "$PGHOST" == "$server".* && -n "$PGUSER" ]] || fail 'The restore returned an unexpected database endpoint'

# The source administrator password is never used. Rotate the restored server only.
admin_password="Aa1!$(node -p "require('node:crypto').randomBytes(24).toString('hex')")"
echo "::add-mask::$admin_password"
az postgres flexible-server update --resource-group "$RESOURCE_GROUP" --name "$server" \
  --admin-password "$admin_password" --only-show-errors --output none
PGPASSWORD="$admin_password" psql -X -v ON_ERROR_STOP=1 --dbname=camunda <<'SQL'
\getenv app_password APP_DB_PASSWORD
BEGIN;
CREATE ROLE camunda_rehearsal LOGIN PASSWORD :'app_password';
REVOKE CONNECT ON DATABASE camunda FROM PUBLIC;
GRANT CONNECT ON DATABASE camunda TO camunda_rehearsal;
GRANT USAGE ON SCHEMA public TO camunda_rehearsal;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO camunda_rehearsal;
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO camunda_rehearsal;
COMMIT;
SQL
unset admin_password APP_DB_PASSWORD

values_dir=$(mktemp -d)
trap 'rm -f -- "$values_dir/api.json" "$values_dir/ui.json"; rmdir -- "$values_dir"' EXIT
for role in api ui; do
  ROLE="$role" APP_DB_USER="$db_user" node --input-type=module > "$values_dir/$role.json" <<'JS'
const e = process.env;
const ui = e.ROLE === 'ui';
const key = (name) => ({ secretRef: 'camunda-rehearsal-runtime', key: name });
const apiSettings = {
  'camunda.api.auth.allowed-service': e.S2S_SERVICE,
  camundaGroups: {
    'rehearsal-smoke': {
      adGroupId: '00000000-0000-0000-0000-000000000000',
      tenantId: 'rehearsal-smoke', groupId: 'rehearsal-smoke', accessControl: 'user',
      s2sServiceNames: [e.S2S_SERVICE],
    },
  },
};
console.log(JSON.stringify({
  global: { environment: 'rehearsal' },
  java: {
    image: e.CAMUNDA_IMAGE,
    replicas: 1,
    autoscaling: { enabled: false },
    ingressHost: new URL(ui ? e.COCKPIT_URL : e.API_URL).hostname,
    disableKeyVaults: true,
    secrets: {
      CAMUNDA_DB_PASSWORD: key('database-password'),
      ...(ui ? { CLIENT_ID: key('openid-client-id'), CLIENT_SECRET: key('openid-client-secret') } : {}),
    },
    environment: {
      CAMUNDA_DB_HOST: e.PGHOST,
      CAMUNDA_DB_NAME: 'camunda',
      CAMUNDA_DB_USER_NAME: e.APP_DB_USER,
      CAMUNDA_DB_CONN_OPTIONS: '?sslmode=verify-full&sslfactory=org.postgresql.ssl.DefaultJavaSSLFactory&gssEncMode=disable',
      CAMUNDA_BPM_DATABASE_SCHEMA_UPDATE: 'false',
      CAMUNDA_BPM_JOB_EXECUTION_ENABLED: 'false',
      SPRING_FLYWAY_ENABLED: 'false',
      SPRING_PROFILES_ACTIVE: ui ? 'springauth' : 'default',
      ...(ui ? { SERVER_FORWARD_HEADERS_STRATEGY: 'framework' } : {}),
      SPRING_APPLICATION_JSON: JSON.stringify(ui ? { 'camunda.ui.inspection-only': true } : apiSettings),
      CAMUNDA_API_AUTH_ENABLED: String(!ui),
      S2S_URL: e.S2S_URL,
      WA_AUTO_CONFIGURE_TASKS_ENABLED: 'false',
      WA_INITIATE_TASKS_ON_CREATE_ENABLED: 'false',
    },
  },
}));
JS
  helm install "camunda-rehearsal-$role" ../../charts/camunda-bpm "${helm_target[@]}" \
    --values "$values_dir/$role.json" --wait --timeout 5m
  kubectl "${kube[@]}" get deployments -l "app.kubernetes.io/instance=camunda-rehearsal-$role" -o json |
    jq -e --arg host "$PGHOST" '
      (.items | length) == 1 and
      any(.items[0].spec.template.spec.containers[];
        any(.env[]?; .name == "CAMUNDA_DB_HOST" and .value == $host) and
        any(.env[]?; .name == "CAMUNDA_BPM_JOB_EXECUTION_ENABLED" and .value == "false"))' >/dev/null ||
    fail 'The deployment did not render the restored database endpoint and executor-off setting'
done
