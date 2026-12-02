#!/usr/bin/env bash
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }

[[ "$POSTGRES_HOST" == "$APPROVED_POSTGRES_HOST" &&
   "$POSTGRES_HOST" =~ ^[a-z0-9][a-z0-9.-]+$ ]] || fail 'PostgreSQL host is not approved'
[[ "$SMOKE_NAMESPACE" =~ ^camunda-smoke(-[a-z0-9]+)*$ &&
   -n "$KUBE_CONTEXT" && "$PLATFORM_ENV" =~ ^[a-z][a-z0-9-]*$ &&
   "$PLATFORM_ENV" != prod && "$PLATFORM_ENV" != production ]] || fail 'Invalid smoke Kubernetes target'
[[ -n "$PGUSER" && -n "$PGPASSWORD" && -n "$APP_DB_USER" &&
   "$PGUSER" != "$APP_DB_USER" ]] || fail 'Separate PostgreSQL provisioner and application logins are required'

unset PGSERVICE PGHOSTADDR
export PGHOST="$POSTGRES_HOST" PGPORT=5432 PGSSLMODE=verify-full
export PGSSLROOTCERT="${PGSSLROOTCERT:-system}" PGCONNECT_TIMEOUT=10
export PGOPTIONS='-c statement_timeout=60s'
export PGDATABASE=postgres
helm_args=(--kube-context "$KUBE_CONTEXT" --namespace "$SMOKE_NAMESPACE")

case "$1" in
  provision)
    node --input-type=module <<'JS'
import assert from 'node:assert/strict';
const api = new URL(process.env.FRESH_API_URL);
const ui = new URL(process.env.FRESH_COCKPIT_URL);
for (const url of [api, ui]) {
  assert(url.protocol === 'https:' && !url.port && !url.username && !url.password && !url.search && !url.hash,
    'Fresh targets must be dedicated HTTPS ingress URLs');
}
assert(api.pathname === '/' && /^\/app\/cockpit\/[^/]+\/?$/.test(ui.pathname)
  && api.hostname !== ui.hostname, 'Specify separate API and Cockpit ingress URLs');
assert(process.env.S2S_URL, 'Set the approved non-production service-auth URL');
assert(/@sha256:[a-f0-9]{64}$/.test(process.env.CAMUNDA_IMAGE), 'Pin the Camunda image by digest');
JS
    fresh_id=$(node -p "require('node:crypto').randomBytes(8).toString('hex')")
    state=$(mktemp -d "${RUNNER_TEMP}/camunda-smoke-${fresh_id}.XXXXXX")
    printf 'state=%s\n' "$state" >> "$GITHUB_OUTPUT"
    printf '%s\n' "$fresh_id" > "$state/id"
    db="camunda_smoke_${fresh_id}"
    echo "Temporary database: $db; Helm releases: camunda-smoke-$fresh_id-{api,ui}"
    helm dependency build ../../charts/camunda-bpm
    createdb --maintenance-db=postgres --template=template0 --owner="$APP_DB_USER" "$db"
    touch "$state/database"
    psql -X -v ON_ERROR_STOP=1 -c "REVOKE CONNECT ON DATABASE \"$db\" FROM PUBLIC"
    export SMOKE_DB_NAME="$db"

    for role in api ui; do
      ROLE="$role" node --input-type=module > "$state/$role.json" <<'JS'
const e = process.env;
const ui = e.ROLE === 'ui';
const key = (name) => ({ secretRef: 'camunda-smoke-runtime', key: name });
console.log(JSON.stringify({
  global: { environment: e.PLATFORM_ENV },
  java: {
    image: e.CAMUNDA_IMAGE,
    replicas: 1,
    autoscaling: { enabled: false },
    ingressHost: new URL(ui ? e.FRESH_COCKPIT_URL : e.FRESH_API_URL).hostname,
    disableKeyVaults: true,
    secrets: {
      CAMUNDA_DB_PASSWORD: key('database-password'),
      CAMUNDA_ADMIN_PASSWORD: key('admin-password'),
      ...(ui ? { CLIENT_ID: key('openid-client-id'), CLIENT_SECRET: key('openid-client-secret') } : {}),
    },
    environment: {
      CAMUNDA_DB_HOST: e.POSTGRES_HOST,
      CAMUNDA_DB_NAME: e.SMOKE_DB_NAME,
      CAMUNDA_DB_USER_NAME: e.APP_DB_USER,
      CAMUNDA_DB_CONN_OPTIONS: '?sslmode=verify-full&sslfactory=org.postgresql.ssl.DefaultJavaSSLFactory&gssEncMode=disable',
      CAMUNDA_BPM_DATABASE_SCHEMA_UPDATE: String(!ui),
      CAMUNDA_BPM_JOB_EXECUTION_ENABLED: String(!ui),
      CAMUNDA_BPM_HISTORY_LEVEL: 'audit',
      SPRING_FLYWAY_ENABLED: 'false',
      SPRING_PROFILES_ACTIVE: ui ? 'springauth' : 'default',
      ...(ui ? { SERVER_FORWARD_HEADERS_STRATEGY: 'framework' } : {}),
      CAMUNDA_API_AUTH_ENABLED: String(!ui),
      S2S_URL: e.S2S_URL,
      WA_AUTO_CONFIGURE_TASKS_ENABLED: 'false',
      WA_INITIATE_TASKS_ON_CREATE_ENABLED: 'false',
    },
  },
}));
JS
      touch "$state/$role"
      helm install "camunda-smoke-$fresh_id-$role" ../../charts/camunda-bpm "${helm_args[@]}" \
        --values "$state/$role.json" --wait --timeout 5m
    done
    ;;
  cleanup)
    if [[ ! -s "$FRESH_STATE/id" ]]; then fail 'Fresh deployment state is missing'; fi
    read -r fresh_id < "$FRESH_STATE/id"
    [[ "$fresh_id" =~ ^[a-f0-9]{16}$ ]] || fail 'Invalid temporary release ID'
    failed=0
    for role in ui api; do
      if [[ -f "$FRESH_STATE/$role" ]]; then
        helm uninstall "camunda-smoke-$fresh_id-$role" "${helm_args[@]}" \
          --ignore-not-found --wait --timeout 2m || failed=1
      fi
    done
    [[ "$failed" == 0 ]] || fail 'Helm teardown failed; temporary database left for manual cleanup'
    if [[ -f "$FRESH_STATE/database" ]]; then
      dropdb --maintenance-db=postgres --if-exists "camunda_smoke_${fresh_id}"
    fi
    ;;
  *) fail 'Expected provision or cleanup' ;;
esac
