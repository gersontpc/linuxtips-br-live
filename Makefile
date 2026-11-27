# Demo: Karpenter (Bottlerocket v1.69.0) + version-lock + Brupop
#
#   make help        lista os alvos
#   make prepare     antes da live: nodes, cert-manager, lock e Brupop (nessa ordem)
#   make unlock      na live: libera a versão mais nova e o Brupop atualiza sozinho
#
# Variáveis (ex.: make unlock TO=v1.70.0 NODE=ip-10-0-1-23.ec2.internal)
CLUSTER ?= linuxtips-bottlerocket
REGION  ?= us-east-1
K8S     ?= 1.34
FROM    ?= v1.69.0
TO      ?= v1.70.0
NODE    ?=

NS        := brupop-bottlerocket-aws
NODES_SEL := karpenter.sh/nodepool=bottlerocket

# Fixe versões em vez de "latest" quando for para valer:
#   https://github.com/cert-manager/cert-manager/releases
#   https://github.com/bottlerocket-os/bottlerocket-update-operator/releases
CERT_MANAGER_URL ?= https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
BRUPOP_URL       ?= https://github.com/bottlerocket-os/bottlerocket-update-operator/releases/latest/download/bottlerocket-update-operator.yaml

# Compatível com o make 3.81 do macOS: cada receita multi-linha usa "; \".
SHELL := /bin/bash
.DEFAULT_GOAL := help

# Funções de shell usadas pelos alvos que falam com os nodes via SSM.
define SSM_FUNCS
step() { printf '\n\033[1;36m==> %s\033[0m\n' "$$*"; }
instance_id() { kubectl get node "$$1" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $$NF}'; }
target_nodes() {
  if [ -n "$(NODE)" ]; then echo "$(NODE)";
  else kubectl get nodes -l "$(NODES_SEL)" -o jsonpath='{.items[*].metadata.name}'; fi
}
ssm_run() {
  local node="$$1" cmd="$$2" iid cid
  iid="$$(instance_id "$$node")"
  cid="$$(aws ssm send-command --region "$(REGION)" --instance-ids "$$iid" \
    --document-name AWS-RunShellScript --parameters "commands=[\"$$cmd\"]" \
    --query Command.CommandId --output text)"
  aws ssm wait command-executed --region "$(REGION)" --command-id "$$cid" --instance-id "$$iid" || true
  printf '\033[2m[%s %s]\033[0m\n' "$$node" "$$iid"
  aws ssm get-command-invocation --region "$(REGION)" --command-id "$$cid" --instance-id "$$iid" \
    --query StandardOutputContent --output text
}
endef
export SSM_FUNCS

.PHONY: help check cluster nodes cert-manager lock brupop prepare status \
        show-lock shell unlock watch-brs watch-nodes watch-app config clean

help: ## lista os alvos
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  \033[36m%-13s\033[0m %s\n", $$1, $$2}'
	@echo
	@echo "  Variáveis: FROM=$(FROM) TO=$(TO) NODE=$(if $(NODE),$(NODE),<todos>) REGION=$(REGION)"

# ---------- antes da live ----------

check: ## confere as versões do Bottlerocket e valida o cluster.yaml (dry-run)
	@for v in $(patsubst v%,%,$(FROM)) latest; do \
	  printf '%-8s ' "$$v"; \
	  aws ssm get-parameter --region $(REGION) \
	    --name /aws/service/bottlerocket/aws-k8s-$(K8S)/x86_64/$$v/image_version \
	    --query Parameter.Value --output text; \
	done
	eksctl create cluster -f cluster.yaml --dry-run >/dev/null && echo "cluster.yaml ok"

cluster: ## cria o cluster EKS + Fargate profile + Karpenter (15 a 20 min)
	eksctl create cluster -f cluster.yaml
	kubectl get pods -n karpenter -o wide

nodes: ## NodePool + EC2NodeClass (Bottlerocket v1.69.0) e app com 3 réplicas
	kubectl apply -f karpenter.yaml
	kubectl apply -f app.yaml
	kubectl rollout status deploy/linuxtips-web --timeout=600s
	kubectl get nodes -l $(NODES_SEL) -o wide

cert-manager: ## instala o cert-manager (TLS entre agent e apiserver do Brupop)
	kubectl apply -f $(CERT_MANAGER_URL)
	kubectl wait --for=condition=Available deployment --all -n cert-manager --timeout=300s

lock: ## trava os nodes em FROM via apiclient (fazer ANTES de instalar o Brupop)
	@set -eu; eval "$$SSM_FUNCS"; \
	for n in $$(target_nodes); do \
	  step "$$n: version-lock = $(FROM)"; \
	  ssm_run "$$n" "apiclient set updates.version-lock=$(FROM) updates.ignore-waves=true && apiclient get settings.updates && apiclient update check"; \
	done

brupop: ## instala o Brupop (1 node por vez); com o lock, nada é atualizado
	kubectl apply -f $(BRUPOP_URL)
	kubectl set env deploy/brupop-controller-deployment -n $(NS) MAX_CONCURRENT_UPDATE=1
	kubectl rollout status deploy/brupop-controller-deployment -n $(NS) --timeout=300s
	kubectl get pods -n $(NS) -o wide

prepare: nodes cert-manager lock brupop status ## tudo antes da live, na ordem certa

# ---------- na live ----------

status: ## versão de cada node e estado no Brupop
	kubectl get nodes -l $(NODES_SEL) -o wide
	kubectl get brs -n $(NS) 2>/dev/null || echo "(Brupop ainda não instalado)"

show-lock: ## mostra o version-lock de cada node (apiclient via SSM)
	@set -eu; eval "$$SSM_FUNCS"; \
	for n in $$(target_nodes); do ssm_run "$$n" "apiclient get settings.updates"; done

shell: ## sessão SSM no control container (NODE=<nome>, padrão: o primeiro)
	@set -eu; eval "$$SSM_FUNCS"; \
	n="$$(target_nodes | awk '{print $$1}')"; \
	step "$$n: digite ao vivo"; \
	echo "  apiclient get settings.updates"; \
	echo "  apiclient update check"; \
	echo "  apiclient set updates.version-lock=$(TO)"; \
	aws ssm start-session --region $(REGION) --target "$$(instance_id "$$n")"

unlock: ## trava na versão TO (padrão: v1.70.0); o Brupop assume daí em diante
	@set -eu; eval "$$SSM_FUNCS"; \
	for n in $$(target_nodes); do \
	  step "$$n: version-lock $(FROM) -> $(TO)"; \
	  ssm_run "$$n" "apiclient set updates.version-lock=$(TO) && apiclient update check"; \
	done; \
	echo; echo "O Brupop vai detectar o update em 1 a 2 minutos: make watch-brs / make watch-nodes"

watch-brs: ## acompanha os estados no Brupop (Ctrl+C para sair)
	kubectl get brs -n $(NS) -w

watch-nodes: ## acompanha os nodes: cordon, reboot e versão nova
	kubectl get nodes -l $(NODES_SEL) -o wide -w

watch-app: ## acompanha os pods do app durante o drain
	kubectl get pods -l app=linuxtips-web -o wide -w

config: ## variáveis do controller do Brupop (MAX_CONCURRENT_UPDATE etc.)
	kubectl get deploy brupop-controller-deployment -n $(NS) \
	  -o jsonpath='{range .spec.template.spec.containers[*].env[*]}{.name}={.value}{"\n"}{end}'

# ---------- depois da live ----------

clean: ## remove app e nodes do Karpenter e depois apaga o cluster
	-kubectl delete -f app.yaml
	-kubectl delete -f karpenter.yaml
	@echo "Esperando o Karpenter terminar as instâncias..."
	@while [ -n "$$(kubectl get nodes -l $(NODES_SEL) -o name 2>/dev/null)" ]; do sleep 10; done
	eksctl delete cluster -f cluster.yaml
