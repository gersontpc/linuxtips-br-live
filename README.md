# Demo: Bottlerocket + Karpenter + Brupop

O **Karpenter** cria nodes **Bottlerocket v1.69.0**. Antes de instalar o **Brupop**, os nodes
são travados nessa versão com `version-lock`. Na live, você libera a versão mais nova com o
`apiclient` e o Brupop atualiza os nodes sozinho, no lugar e um por vez: cordon, drain, update,
reboot, verificação e uncordon.

```
EKS
├── Fargate profile "karpenter"  -> Karpenter + kube-system (CoreDNS)
└── NodePool "bottlerocket"      -> 3 nodes EC2 Bottlerocket v1.69.0 (version-lock v1.69.0)
        ├── app linuxtips-web (3 réplicas, 1 por node, PDB minAvailable 2)
        ├── cert-manager
        └── Brupop (controller, apiserver e um agent por node)
```

| Arquivo | O que faz |
| --- | --- |
| `Makefile` | Todos os passos: `make help` lista os alvos. |
| `cluster.yaml` | Cluster EKS 1.34, OIDC, Karpenter 1.15.3 (instalado pelo eksctl via Helm) e Fargate profile. Sem node group. |
| `karpenter.yaml` | `EC2NodeClass` com `alias: bottlerocket@v1.69.0` (e `version-lock` no user data, como segurança) e `NodePool` com a label do Brupop e `budgets: nodes: "0"`. |
| `app.yaml` | Deployment com 3 réplicas (anti-affinity por node) e PodDisruptionBudget. |

Rode tudo de dentro da pasta `demo/` (ou use `make -C demo <alvo>` a partir da raiz).

## A ideia: o lock vem antes do Brupop

1. `make lock`: o `apiclient set updates.version-lock=v1.69.0` faz o `apiclient update check` do
   node só enxergar a v1.69.0.
2. `make brupop`: o Brupop sobe, consulta os nodes, não acha update e deixa todos em `Idle`.
3. `make unlock` (na live): o lock vira `v1.70.0`, essa versão aparece no `update check` e o
   Brupop assume a partir daí, sem nenhum outro comando.

`ignore-waves = true` faz o node aceitar a versão nova na hora, sem esperar o lançamento
gradual em ondas que o Bottlerocket usa por padrão.

O mesmo lock também está no user data do `EC2NodeClass`. Assim, um node novo que o Karpenter
criar depois que o Brupop já estiver instalado também nasce travado.

## Pré-requisitos

- Credenciais AWS válidas (`aws sts get-caller-identity` precisa funcionar) com permissão
  para criar EKS, IAM, VPC, EC2 e CloudFormation.
- `make`, `eksctl` (0.232+), `kubectl`, `helm` e o Session Manager plugin da AWS CLI
  (para o `make shell`).
- Região `us-east-1`. Para mudar, troque em `cluster.yaml` e use `make <alvo> REGION=...`.

## 1. Antes da live (uns 40 minutos)

```bash
cd demo
make check      # v1.69.0 existe, qual é a mais nova, e o cluster.yaml é válido
make cluster    # 15 a 20 minutos; mostra os pods do Karpenter no Fargate
make prepare    # nodes -> cert-manager -> lock -> Brupop -> status
```

O `prepare` roda os alvos nessa ordem, e o lock acontece antes do Brupop. Se preferir fazer
um por vez: `make nodes`, `make cert-manager`, `make lock`, `make brupop`.

Confira o ponto de partida antes de entrar ao vivo:

```bash
make status     # 3 nodes "Bottlerocket OS 1.69.0" e todos os brs em Idle
make show-lock  # version-lock = "v1.69.0" em todos
```

## 2. Durante a live

Deixe dois terminais acompanhando, lado a lado:

```bash
make watch-brs     # terminal 1: estados no Brupop
make watch-nodes   # terminal 2: versão, SchedulingDisabled, NotReady
```

No terminal principal:

| Passo | Comando | O que mostrar |
| --- | --- | --- |
| Ponto de partida | `make status` | 3 nodes em 1.69.0; Brupop instalado e todos `Idle`. |
| O lock | `make show-lock` | `version-lock = "v1.69.0"` em cada node, lido com o `apiclient`. |
| Destravar | `make unlock` | Lock para `v1.70.0` em todos os nodes; o `update check` passa a mostrar a v1.70.0. |
| O Brupop trabalhando | terminais 1 e 2 | Um node por vez: `StagedAndPerformedUpdate` → `RebootedIntoUpdate` → `MonitoringUpdate` → `Idle`, e o node volta em 1.70.0. |
| App de pé | `make watch-app` | Os pods saem do node em drain e o PDB mantém pelo menos 2 rodando. |

### Comandos para digitar ao vivo

Para mostrar o que está por trás, sem o `make`. Os nomes dos recursos são os de
`karpenter.yaml`.

**Karpenter**

```bash
# CRDs que o Karpenter instala
kubectl get crd | grep karpenter

# o Karpenter rodando no Fargate (NODE = fargate-ip-...)
kubectl get pods -n karpenter -o wide

# NodePool: requisitos, limites, budget e label do Brupop
kubectl get nodepools
kubectl get nodepool bottlerocket -o yaml

# EC2NodeClass: o alias bottlerocket@v1.69.0 e a AMI que ele resolveu
kubectl get ec2nodeclasses
kubectl describe ec2nodeclass bottlerocket
kubectl get ec2nodeclass bottlerocket -o jsonpath='{range .status.amis[*]}{.id}{"  "}{.name}{"\n"}{end}'

# NodeClaims: cada instância que o Karpenter criou (tipo, zona, node)
kubectl get nodeclaims -o wide
```

**Nodes**

```bash
# OS-IMAGE mostra a versão do Bottlerocket (1.69.0 antes, 1.70.0 depois)
kubectl get nodes -o wide

# quem criou o node, tipo de instância e a label que libera o Brupop
kubectl get nodes -L karpenter.sh/nodepool,node.kubernetes.io/instance-type,bottlerocket.aws/updater-interface-version

# só a versão do sistema de cada node
kubectl get nodes -o custom-columns=NODE:.metadata.name,OS:.status.nodeInfo.osImage,KERNEL:.status.nodeInfo.kernelVersion
```

**Brupop**

```bash
# CRD do Brupop: BottlerocketShadow (nome curto: brs)
kubectl get crd bottlerocketshadows.brupop.bottlerocket.aws

# controller, apiserver e um agent por node Bottlerocket
kubectl get pods -n brupop-bottlerocket-aws -o wide

# um brs por node: estado atual, versão e estado-alvo
kubectl get brs -n brupop-bottlerocket-aws
kubectl get brs -n brupop-bottlerocket-aws -w

# detalhe de um node (spec = o que o controller quer, status = o que o agent reporta)
kubectl get brs -n brupop-bottlerocket-aws -o yaml | less
```

**apiclient no node (via SSM)**

```bash
NODE=$(kubectl get nodes -l karpenter.sh/nodepool=bottlerocket -o jsonpath='{.items[0].metadata.name}')
IID=$(kubectl get node "$NODE" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')
aws ssm start-session --region us-east-1 --target "$IID"
```

Dentro da sessão, no control container:

```bash
apiclient get settings.updates                       # version-lock = "v1.69.0"
apiclient update check                               # nenhuma versão nova
apiclient set updates.version-lock=v1.70.0           # libera a 1.70.0
apiclient update check                               # agora aparece a 1.70.0
exit
```

Variações:

- Só um node: `make unlock NODE=<nome-do-node>`.
- Outra versão de destino: `make unlock TO=v1.70.1` (o lock sempre fica numa versão fixa, nunca em `latest`).
- Digitar o `apiclient` ao vivo: `make shell` abre uma sessão SSM no control container do
  primeiro node (ou `make shell NODE=<nome>`) e mostra os comandos para digitar.

Cada node leva alguns minutos. Com 3 nodes e 1 por vez, o ciclo completo leva de 10 a 15
minutos. Se o tempo estiver curto, mostre o primeiro node voltando em 1.70.0 e volte para os
slides.

## 3. Problemas comuns

| Sintoma | O que verificar |
| --- | --- |
| Pods do Karpenter em `Pending` | O Fargate profile seleciona o namespace `karpenter`? `kubectl describe pod -n karpenter`. |
| Nenhum node sobe no `make nodes` | `kubectl logs -n karpenter deploy/karpenter`. Normalmente é a role (`eksctl-KarpenterNodeRole-linuxtips-bottlerocket`) ou a tag `karpenter.sh/discovery` nas subnets e no security group. |
| Node sobe na versão mais nova | Confira `alias: bottlerocket@v1.69.0` em `karpenter.yaml`. |
| Brupop atualizou antes da hora | O lock não foi aplicado antes do `make brupop`: `make show-lock` deve mostrar `v1.69.0`. |
| `make unlock` e nada acontece | O `update check` mostrou a v1.70.0? O Brupop pode levar 1 a 2 minutos para perceber. Veja `make config`. |
| `lock`, `unlock` ou `shell` falham no SSM | O node aparece em `aws ssm describe-instance-information`? A role dos nodes precisa de `AmazonSSMManagedInstanceCore` (o eksctl já coloca). |
| Agent do Brupop não aparece num node | O node tem a label `bottlerocket.aws/updater-interface-version=2.0.0`? |
| Node parado em `SchedulingDisabled` | O drain está esperando o PodDisruptionBudget: veja se os outros pods do app estão `Running`. |

## 4. Limpeza (depois da live)

```bash
make clean
```

Ele apaga o app e o NodePool primeiro, espera o Karpenter terminar as instâncias e só depois
roda `eksctl delete cluster`. Na ordem inversa, as instâncias EC2 ficariam órfãs e continuariam
cobrando. No fim, confira no console do EC2 se não sobrou nenhuma instância com a tag
`karpenter.sh/nodepool=bottlerocket`.
