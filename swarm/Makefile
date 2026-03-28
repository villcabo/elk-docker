# =============================================================================
# ELK Swarm — Makefile
# Common operations for managing the production ELK Docker Swarm stack.
# =============================================================================

STACK     ?= elk
ENV_FILE  ?= .env

-include $(ENV_FILE)
export

.PHONY: help init deploy rm ps logs-es01 logs-es02 logs-es03 logs-kibana \
        logs-logstash scale-kibana scale-logstash update rollback \
        health cluster-health update-configs secret-ls clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
	  awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}'

# ── Lifecycle ─────────────────────────────────────────────────────────────────
init: ## First-time setup: generate certs, create secrets, deploy stack
	@chmod +x scripts/init.sh scripts/setup.sh
	@./scripts/init.sh

deploy: ## Deploy (or redeploy) the stack
	@docker stack deploy \
	  --compose-file stack.yml \
	  --with-registry-auth \
	  --resolve-image always \
	  $(STACK)

rm: ## Remove the entire stack (data volumes are preserved)
	@echo "Removing stack $(STACK)…"
	@docker stack rm $(STACK)

# ── Status ────────────────────────────────────────────────────────────────────
ps: ## Show all services in the stack
	@docker stack ps $(STACK) --no-trunc

health: ## Show service replica status
	@docker stack services $(STACK)

cluster-health: ## Query Elasticsearch cluster health
	@PASS=$$(docker secret inspect elastic_password --pretty 2>/dev/null | grep -oP '(?<=Value: ).*' || echo ""); \
	 if [ -z "$$PASS" ]; then \
	   echo "Run: docker exec <es-container-id> curl -u elastic:<pass> http://localhost:9200/_cluster/health?pretty"; \
	 else \
	   docker run --rm --network $(STACK)_elk_net \
	     curlimages/curl:latest \
	     -sf -u "elastic:$$PASS" "http://es01:9200/_cluster/health?pretty"; \
	 fi

# ── Logs ──────────────────────────────────────────────────────────────────────
logs-es01: ## Tail logs for es01
	@docker service logs -f --tail 100 $(STACK)_es01

logs-es02: ## Tail logs for es02
	@docker service logs -f --tail 100 $(STACK)_es02

logs-es03: ## Tail logs for es03
	@docker service logs -f --tail 100 $(STACK)_es03

logs-kibana: ## Tail logs for Kibana
	@docker service logs -f --tail 100 $(STACK)_kibana

logs-logstash: ## Tail logs for Logstash
	@docker service logs -f --tail 100 $(STACK)_logstash

logs-setup: ## Show setup service logs
	@docker service logs $(STACK)_setup

# ── Scaling ───────────────────────────────────────────────────────────────────
scale-kibana: ## Scale Kibana replicas: make scale-kibana N=3
	@docker service scale $(STACK)_kibana=$(N)

scale-logstash: ## Scale Logstash replicas: make scale-logstash N=3
	@docker service scale $(STACK)_logstash=$(N)

# ── Updates ───────────────────────────────────────────────────────────────────
update: ## Rolling update — pull latest images and redeploy configs
	@docker stack deploy \
	  --compose-file stack.yml \
	  --with-registry-auth \
	  --resolve-image always \
	  $(STACK)

update-configs: ## Recreate Docker configs from updated config files
	@echo "Removing old configs…"
	-@docker config rm \
	    elasticsearch_yml kibana_yml \
	    logstash_yml logstash_pipelines_yml logstash_main_conf \
	    setup_sh 2>/dev/null || true
	@echo "Redeploying stack to recreate configs…"
	@$(MAKE) deploy

rollback: ## Roll back all services to the previous version
	@for svc in es01 es02 es03 kibana logstash; do \
	  echo "Rolling back $(STACK)_$$svc…"; \
	  docker service rollback $(STACK)_$$svc; \
	done

# ── Secrets ───────────────────────────────────────────────────────────────────
secret-ls: ## List all Docker secrets used by this stack
	@docker secret ls | grep -E 'elastic|kibana|logstash|es_transport'

# ── Cleanup ───────────────────────────────────────────────────────────────────
clean: ## Remove stack, secrets, and configs (WARNING: destructive)
	@echo "⚠  This will remove the stack, all secrets, and all configs."
	@read -p "Type 'yes' to continue: " c && [ "$$c" = "yes" ] || exit 1
	-docker stack rm $(STACK)
	@sleep 10
	-docker secret rm \
	  elastic_password kibana_system_password logstash_internal_password \
	  kibana_oidc_client_secret kibana_encryption_key kibana_reporting_key \
	  kibana_security_key es_transport_certs
	-docker config rm \
	  elasticsearch_yml kibana_yml logstash_yml \
	  logstash_pipelines_yml logstash_main_conf setup_sh
	@echo "Done. Data volumes (esdata01/02/03) were NOT removed."
