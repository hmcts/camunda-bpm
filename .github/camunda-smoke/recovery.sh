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
   "$PREVIEW_VNET_ID" == /subscriptions/*/resourceGroups/*/providers/Microsoft.Network/virtualNetworks/* &&
   "$AKS_ID" == /subscriptions/*/resourceGroups/*/providers/Microsoft.ContainerService/managedClusters/* &&
   "$SUBNET_ID" == /subscriptions/*/resourceGroups/*/providers/Microsoft.Network/virtualNetworks/*/subnets/* &&
   "$DNS_ZONE_ID" == /subscriptions/*/resourceGroups/*/providers/Microsoft.Network/privateDnsZones/* ]] ||
  fail 'Configure full Azure resource IDs for the source, Preview VNet, AKS cluster, subnet and DNS zone'
[[ "${SUBNET_ID%/subnets/*}" == "$PREVIEW_VNET_ID" && -n "$INGRESS_CLASS" ]] ||
  fail 'Use an approved internal ingress class and a database subnet in the Preview VNet'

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
JS

values_dir=$(mktemp -d)
trap 'rm -f -- "$values_dir/api.json" "$values_dir/ui.json" "$values_dir/vnet.json" "$values_dir/policies.json"; rmdir -- "$values_dir"' EXIT
az network vnet show --ids "$PREVIEW_VNET_ID" -o json > "$values_dir/vnet.json"
az aks show --ids "$AKS_ID" -o json |
  jq -e --arg vnet "$PREVIEW_VNET_ID" '
    (.networkProfile.networkPolicy == "azure" or .networkProfile.networkPolicy == "calico" or
      .networkProfile.networkDataplane == "cilium") and
    (.agentPoolProfiles | length > 0 and
      all(.[]; (.vnetSubnetId // "" | ascii_downcase) | startswith(($vnet | ascii_downcase) + "/subnets/")))' >/dev/null ||
  fail 'The approved AKS cluster must enforce NetworkPolicy and use the Preview VNet'
approved_api=$(az aks show --ids "$AKS_ID" --query privateFqdn -o tsv)
actual_api=$(kubectl --context "$KUBE_CONTEXT" config view --minify -o 'jsonpath={.clusters[0].cluster.server}')
[[ -n "$approved_api" && "$actual_api" == "https://$approved_api" ]] ||
  fail 'Kubernetes context does not target the approved private AKS API'
kubectl "${kube[@]}" get networkpolicy -o json > "$values_dir/policies.json"
node preview-network.mjs "$values_dir/vnet.json" "$values_dir/policies.json"
api_host=$(node -p 'new URL(process.env.API_URL).hostname')
ui_host=$(node -p 'new URL(process.env.COCKPIT_URL).hostname')
node preview-network.mjs "$values_dir/vnet.json" --dns "$api_host" "$ui_host"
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
node preview-network.mjs "$values_dir/vnet.json" --dns "$PGHOST"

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

for role in api ui; do
  ROLE="$role" APP_DB_USER="$db_user" node --input-type=module > "$values_dir/$role.json" <<'JS'
const e = process.env;
const ui = e.ROLE === 'ui';
const key = (name) => ({ secretRef: 'camunda-rehearsal-runtime', key: name });
console.log(JSON.stringify({
  global: { environment: 'rehearsal' },
  java: {
    image: e.CAMUNDA_IMAGE,
    replicas: 1,
    autoscaling: { enabled: false },
    ingressHost: new URL(ui ? e.COCKPIT_URL : e.API_URL).hostname,
    ingressClass: e.INGRESS_CLASS,
    disableKeyVaults: true,
    secrets: {
      CAMUNDA_DB_PASSWORD: key('database-password'),
      CAMUNDA_REHEARSAL_PASSWORD: key(ui ? 'reviewer-password' : 'operator-password'),
    },
    environment: {
      CAMUNDA_DB_HOST: e.PGHOST,
      CAMUNDA_DB_NAME: 'camunda',
      CAMUNDA_DB_USER_NAME: e.APP_DB_USER,
      CAMUNDA_DB_CONN_OPTIONS: '?sslmode=verify-full&sslfactory=org.postgresql.ssl.DefaultJavaSSLFactory&gssEncMode=disable',
      CAMUNDA_BPM_DATABASE_SCHEMA_UPDATE: 'false',
      CAMUNDA_BPM_JOB_EXECUTION_ENABLED: 'false',
      SPRING_FLYWAY_ENABLED: 'false',
      SPRING_PROFILES_ACTIVE: 'default',
      SPRING_APPLICATION_JSON: JSON.stringify({
        'camunda.rehearsal.role': e.ROLE,
        'camunda.bpm.generic-properties.properties.tenantCheckEnabled': !ui,
      }),
      CAMUNDA_API_AUTH_ENABLED: 'false',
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
