#!/usr/bin/env bash
# =============================================================================
# ELK Swarm — Post-deploy Elasticsearch setup
# Runs as a one-shot Docker Swarm service (restart_policy: none).
# Executed INSIDE an Elasticsearch container that has access to the
# elk_net overlay network and the required Docker secrets.
#
# What it does:
#   1. Waits for the cluster to become healthy
#   2. Sets kibana_system user password
#   3. Creates the logstash_internal user + logstash_writer role
#   4. Creates Keycloak OIDC role mappings
#   5. Creates an ILM policy for Logstash indices
# =============================================================================

set -euo pipefail

ES_URL="http://es01:9200"
ELASTIC_PASS="$(cat /run/secrets/elastic_password)"
KIBANA_SYSTEM_PASS="$(cat /run/secrets/kibana_system_password)"
LOGSTASH_INTERNAL_PASS="$(cat /run/secrets/logstash_internal_password)"

AUTH="-u elastic:${ELASTIC_PASS}"
CT='-H "Content-Type: application/json"'

# ── Colours ───────────────────────────────────────────────────────────────────
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info() { echo -e "${GREEN}[SETUP]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }

# ── Wait for cluster health ───────────────────────────────────────────────────
info "Waiting for Elasticsearch cluster to be healthy…"
MAX_RETRIES=60
RETRY=0
until curl -sf $AUTH "${ES_URL}/_cluster/health?wait_for_status=yellow&timeout=5s" >/dev/null 2>&1; do
  RETRY=$(( RETRY + 1 ))
  if (( RETRY >= MAX_RETRIES )); then
    echo "[ERROR] Elasticsearch did not become healthy after ${MAX_RETRIES} retries." >&2
    exit 1
  fi
  echo "  Retry ${RETRY}/${MAX_RETRIES} — waiting 10s…"
  sleep 10
done
info "Cluster is healthy!"

curl_es() {
  local method="$1"; local path="$2"; local body="${3:-}"
  if [[ -n "$body" ]]; then
    curl -sf -X "$method" $AUTH \
      -H "Content-Type: application/json" \
      "${ES_URL}${path}" \
      -d "$body"
  else
    curl -sf -X "$method" $AUTH "${ES_URL}${path}"
  fi
}

# ── 1. Set kibana_system password ─────────────────────────────────────────────
info "Setting kibana_system password…"
curl_es POST "/_security/user/kibana_system/_password" \
  "{\"password\": \"${KIBANA_SYSTEM_PASS}\"}"
info "  kibana_system ✓"

# ── 2. Create logstash_writer role ────────────────────────────────────────────
info "Creating logstash_writer role…"
curl_es PUT "/_security/role/logstash_writer" '{
  "cluster": [
    "monitor",
    "manage_index_templates",
    "manage_ilm",
    "manage_pipeline"
  ],
  "indices": [
    {
      "names": ["logstash-*", "logs-*", "metrics-*", "traces-*", ".logs-endpoint*"],
      "privileges": ["write", "create", "create_index", "manage", "manage_ilm", "auto_configure"]
    }
  ]
}'
info "  logstash_writer role ✓"

# ── 3. Create logstash_internal user ─────────────────────────────────────────
info "Creating logstash_internal user…"
curl_es PUT "/_security/user/logstash_internal" \
  "{
    \"password\": \"${LOGSTASH_INTERNAL_PASS}\",
    \"roles\": [\"logstash_writer\", \"monitoring_user\"],
    \"full_name\": \"Logstash Internal Service User\",
    \"email\": \"\",
    \"enabled\": true
  }"
info "  logstash_internal user ✓"

# ── 4. OIDC role mappings — Keycloak groups → Elasticsearch roles ─────────────
# Adjust group names to match your Keycloak realm setup.
info "Creating OIDC role mappings…"

# Keycloak group 'elk-admins' → superuser
curl_es PUT "/_security/role_mapping/keycloak_elk_admins" '{
  "roles":   ["superuser"],
  "enabled": true,
  "rules": {
    "all": [
      { "field": { "realm.name": "oidc1" } },
      { "field": { "groups": "elk-admins" } }
    ]
  },
  "metadata": { "source": "keycloak-oidc" }
}'
info "  role_mapping: keycloak_elk_admins (elk-admins → superuser) ✓"

# Keycloak group 'elk-editors' → kibana_admin + editor
curl_es PUT "/_security/role_mapping/keycloak_elk_editors" '{
  "roles":   ["kibana_admin", "editor"],
  "enabled": true,
  "rules": {
    "all": [
      { "field": { "realm.name": "oidc1" } },
      { "field": { "groups": "elk-editors" } }
    ]
  },
  "metadata": { "source": "keycloak-oidc" }
}'
info "  role_mapping: keycloak_elk_editors (elk-editors → kibana_admin,editor) ✓"

# Keycloak group 'elk-viewers' → viewer
curl_es PUT "/_security/role_mapping/keycloak_elk_viewers" '{
  "roles":   ["viewer"],
  "enabled": true,
  "rules": {
    "all": [
      { "field": { "realm.name": "oidc1" } },
      { "field": { "groups": "elk-viewers" } }
    ]
  },
  "metadata": { "source": "keycloak-oidc" }
}'
info "  role_mapping: keycloak_elk_viewers (elk-viewers → viewer) ✓"

# ── 5. ILM policy for Logstash indices ───────────────────────────────────────
info "Creating ILM policy 'logstash-policy'…"
curl_es PUT "/_ilm/policy/logstash-policy" '{
  "policy": {
    "phases": {
      "hot": {
        "min_age": "0ms",
        "actions": {
          "rollover": {
            "max_primary_shard_size": "10gb",
            "max_age": "1d"
          },
          "set_priority": { "priority": 100 }
        }
      },
      "warm": {
        "min_age": "7d",
        "actions": {
          "forcemerge": { "max_num_segments": 1 },
          "shrink":     { "number_of_shards": 1 },
          "set_priority": { "priority": 50 }
        }
      },
      "cold": {
        "min_age": "30d",
        "actions": {
          "set_priority": { "priority": 0 },
          "freeze": {}
        }
      },
      "delete": {
        "min_age": "90d",
        "actions": { "delete": {} }
      }
    }
  }
}'
info "  ILM policy 'logstash-policy' ✓"

# ── 6. Index template for Logstash ───────────────────────────────────────────
info "Creating index template 'logstash'…"
curl_es PUT "/_index_template/logstash" '{
  "index_patterns": ["logstash-*"],
  "template": {
    "settings": {
      "number_of_shards":   3,
      "number_of_replicas": 1,
      "index.lifecycle.name":          "logstash-policy",
      "index.lifecycle.rollover_alias": "logstash"
    }
  },
  "priority": 200
}'
info "  Index template 'logstash' ✓"

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
info "Setup complete!"
echo "  Cluster health: $(curl -sf $AUTH "${ES_URL}/_cluster/health" | python3 -c 'import sys,json; h=json.load(sys.stdin); print(h["status"]+" ("+str(h["number_of_nodes"])+" nodes)")'  2>/dev/null || echo 'check manually')"
echo ""
echo "  Kibana → Keycloak OIDC role mappings:"
echo "    elk-admins  → superuser"
echo "    elk-editors → kibana_admin, editor"
echo "    elk-viewers → viewer"
