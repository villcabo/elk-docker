#!/usr/bin/env bash
# =============================================================================
# ELK Swarm — Initialisation script
# Run this ONCE on the Swarm manager node before deploying the stack.
#
# What it does:
#   1. Verifies prerequisites (Docker Swarm active, .env file present)
#   2. Labels Swarm nodes for Elasticsearch placement
#   3. Generates a shared PKCS12 transport TLS certificate (SAN: es01,es02,es03)
#   4. Creates all required Docker secrets
#   5. Creates Docker configs from the config files
#   6. Deploys the stack
#
# Usage:
#   cp .env.example .env   # Fill in your values
#   chmod +x scripts/init.sh
#   ./scripts/init.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWARM_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
STACK_NAME="${STACK_NAME:-elk}"
ENV_FILE="${SWARM_DIR}/.env"
CERTS_DIR="${SWARM_DIR}/.certs"

# ── Colours ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

# ── Load .env ─────────────────────────────────────────────────────────────────
[[ -f "$ENV_FILE" ]] || error ".env not found. Copy .env.example → .env and fill in the values."
# shellcheck source=/dev/null
set -o allexport; source "$ENV_FILE"; set +o allexport

# ── Prerequisites ─────────────────────────────────────────────────────────────
info "Checking prerequisites…"
command -v docker >/dev/null 2>&1 || error "Docker is not installed."
docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -q active \
  || error "This node is not part of an active Docker Swarm. Run: docker swarm init"

# vm.max_map_count — required by Elasticsearch on every node
check_sysctl() {
  local node="$1"
  local val
  val=$(docker node inspect "$node" --format '{{.Status.State}}' 2>/dev/null || echo "unknown")
  if [[ "$val" != "ready" ]]; then
    warn "Node $node is not ready. Skipping sysctl check."
    return
  fi
}
CURRENT_MAP_COUNT=$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)
if (( CURRENT_MAP_COUNT < 262144 )); then
  warn "vm.max_map_count is ${CURRENT_MAP_COUNT} (< 262144). Setting it now…"
  sudo sysctl -w vm.max_map_count=262144
  echo "vm.max_map_count=262144" | sudo tee -a /etc/sysctl.conf >/dev/null
  info "vm.max_map_count set. You must apply this on EVERY Swarm node."
fi

# ── Label Swarm nodes ─────────────────────────────────────────────────────────
label_nodes() {
  info "Labelling Swarm nodes for Elasticsearch placement…"
  mapfile -t NODES < <(docker node ls --format '{{.ID}}' --filter role=worker 2>/dev/null)
  MANAGER_ID=$(docker node ls --format '{{.ID}}' --filter role=manager | head -1)

  # If only manager (single-node swarm / dev), label it for all 3 ES nodes
  if [[ ${#NODES[@]} -eq 0 ]]; then
    warn "No worker nodes found. Labelling the manager node for all ES instances (dev mode)."
    for n in 1 2 3; do
      docker node update --label-add elk.node="${n}" "$MANAGER_ID" >/dev/null
    done
    return
  fi

  # Distribute ES nodes across up to 3 worker nodes
  for i in "${!NODES[@]}"; do
    local label=$(( i + 1 ))
    if (( label <= 3 )); then
      docker node update --label-add elk.node="${label}" "${NODES[$i]}" >/dev/null
      info "  Node ${NODES[$i]} → elk.node=${label}"
    fi
  done

  # If fewer than 3 workers, re-use the manager for remaining ES slots
  local worker_count=${#NODES[@]}
  for (( n = worker_count + 1; n <= 3; n++ )); do
    docker node update --label-add elk.node="${n}" "$MANAGER_ID" >/dev/null
    warn "  Manager ${MANAGER_ID} → elk.node=${n} (not ideal for production)"
  done
}
label_nodes

# ── Generate transport TLS certificates ───────────────────────────────────────
generate_certs() {
  info "Generating Elasticsearch transport TLS certificates…"
  mkdir -p "$CERTS_DIR"

  if [[ -f "${CERTS_DIR}/elastic-certificates.p12" ]]; then
    warn "Certificates already exist at ${CERTS_DIR}/elastic-certificates.p12 — skipping generation."
    return
  fi

  docker run --rm \
    -v "${CERTS_DIR}:/certs" \
    "docker.elastic.co/elasticsearch/elasticsearch:${ELASTIC_VERSION:-8.15.0}" \
    bash -c "
      set -e
      elasticsearch-certutil ca --silent --pem --out /certs/ca.zip
      unzip -q /certs/ca.zip -d /certs/ca_unpacked

      # Single cert with SANs for all 3 node service names + localhost
      elasticsearch-certutil cert \
        --silent \
        --pem \
        --ca-cert /certs/ca_unpacked/ca/ca.crt \
        --ca-key  /certs/ca_unpacked/ca/ca.key \
        --dns es01 --dns es02 --dns es03 --dns localhost \
        --ip  127.0.0.1 \
        --out /certs/certs.zip

      unzip -q /certs/certs.zip -d /certs/certs_unpacked

      # Convert PEM → PKCS12 with empty password (password added to ES keystore)
      openssl pkcs12 -export \
        -in  /certs/certs_unpacked/instance/instance.crt \
        -inkey /certs/certs_unpacked/instance/instance.key \
        -certfile /certs/ca_unpacked/ca/ca.crt \
        -out /certs/elastic-certificates.p12 \
        -passout pass:

      chmod 644 /certs/elastic-certificates.p12
    "
  info "Certificates generated: ${CERTS_DIR}/elastic-certificates.p12"
}
generate_certs

# ── Helper: create secret only if it doesn't exist ───────────────────────────
create_secret() {
  local name="$1"
  local value="$2"
  if docker secret inspect "$name" >/dev/null 2>&1; then
    warn "Secret '${name}' already exists — skipping."
  else
    echo -n "$value" | docker secret create "$name" -
    info "  Secret created: ${name}"
  fi
}

create_secret_from_file() {
  local name="$1"
  local file="$2"
  if docker secret inspect "$name" >/dev/null 2>&1; then
    warn "Secret '${name}' already exists — skipping."
  else
    docker secret create "$name" "$file"
    info "  Secret created: ${name} (from file)"
  fi
}

# ── Generate or load passwords ────────────────────────────────────────────────
info "Creating Docker secrets…"

gen_pass() { openssl rand -base64 32 | tr -d '/+=\n'; }
gen_key()  { openssl rand -hex 32; }

ELASTIC_PASSWORD="${ELASTIC_PASSWORD:-$(gen_pass)}"
KIBANA_SYSTEM_PASSWORD="${KIBANA_SYSTEM_PASSWORD:-$(gen_pass)}"
LOGSTASH_INTERNAL_PASSWORD="${LOGSTASH_INTERNAL_PASSWORD:-$(gen_pass)}"
KIBANA_OIDC_CLIENT_SECRET="${KIBANA_OIDC_CLIENT_SECRET:?Set KIBANA_OIDC_CLIENT_SECRET in .env (copy from Keycloak client credentials)}"
KIBANA_ENCRYPTION_KEY="${KIBANA_ENCRYPTION_KEY:-$(gen_key)}"
KIBANA_REPORTING_KEY="${KIBANA_REPORTING_KEY:-$(gen_key)}"
KIBANA_SECURITY_KEY="${KIBANA_SECURITY_KEY:-$(gen_key)}"

create_secret "elastic_password"          "$ELASTIC_PASSWORD"
create_secret "kibana_system_password"    "$KIBANA_SYSTEM_PASSWORD"
create_secret "logstash_internal_password" "$LOGSTASH_INTERNAL_PASSWORD"
create_secret "kibana_oidc_client_secret" "$KIBANA_OIDC_CLIENT_SECRET"
create_secret "kibana_encryption_key"     "$KIBANA_ENCRYPTION_KEY"
create_secret "kibana_reporting_key"      "$KIBANA_REPORTING_KEY"
create_secret "kibana_security_key"       "$KIBANA_SECURITY_KEY"
create_secret_from_file "es_transport_certs" "${CERTS_DIR}/elastic-certificates.p12"

# ── Create Docker configs ─────────────────────────────────────────────────────
info "Creating Docker configs…"
create_config() {
  local name="$1"
  local file="$2"
  if docker config inspect "$name" >/dev/null 2>&1; then
    warn "Config '${name}' already exists — skipping."
  else
    docker config create "$name" "$file"
    info "  Config created: ${name}"
  fi
}
create_config "setup_sh" "${SCRIPT_DIR}/setup.sh"

# ── Save generated values to a local .secrets file (keep it safe!) ───────────
SECRETS_FILE="${SWARM_DIR}/.secrets"
cat > "$SECRETS_FILE" <<EOF
# Generated by init.sh — $(date -u)
# Keep this file secure and do NOT commit it to git.
ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
KIBANA_SYSTEM_PASSWORD=${KIBANA_SYSTEM_PASSWORD}
LOGSTASH_INTERNAL_PASSWORD=${LOGSTASH_INTERNAL_PASSWORD}
KIBANA_ENCRYPTION_KEY=${KIBANA_ENCRYPTION_KEY}
KIBANA_REPORTING_KEY=${KIBANA_REPORTING_KEY}
KIBANA_SECURITY_KEY=${KIBANA_SECURITY_KEY}
EOF
chmod 600 "$SECRETS_FILE"
info "Generated secrets saved to ${SECRETS_FILE} (chmod 600)"

# ── Deploy the stack ──────────────────────────────────────────────────────────
info "Deploying stack '${STACK_NAME}'…"
cd "$SWARM_DIR"
docker stack deploy \
  --compose-file stack.yml \
  --with-registry-auth \
  --resolve-image always \
  "$STACK_NAME"

info "Stack '${STACK_NAME}' deployed!"
echo ""
echo "Monitor with:  docker stack ps ${STACK_NAME}"
echo "Logs:          docker service logs -f ${STACK_NAME}_es01"
echo "Kibana URL:    ${KIBANA_PUBLIC_URL:-http://localhost:5601}"
echo ""
warn "Run scripts/setup.sh AFTER all ES nodes are healthy to configure users & role mappings."
