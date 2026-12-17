# vprofile on Kubernetes: secured (branch `kubernetes-security`)

vprofile is a Java web app (Tomcat) with MySQL, Memcached and RabbitMQ. This branch runs
it on a local **minikube** cluster and covers the full path:

**Code → Jenkins (CI) → Docker Hub → Git (image tag) → ArgoCD (CD) → Kubernetes, guarded by Kyverno**

Every part has its own detailed README. This file is the entry point: what's where, how to
build the whole setup from zero, and how to keep minikube healthy.

---

## 1. Architecture

```
 developer ──push──► GitHub ──► Jenkins (Docker on the laptop)
                                  build + test (Maven) ─► SonarQube (optional)
                                  docker build ─► docker push ahmedessam404/vprofileapp:<build>
                                  git commit image.tag ─► branch helm-branch
                                                             │
 minikube  ◄──── ArgoCD watches helm-branch, syncs ◄─────────┘
   ├─ namespace dev:  vproapp (Tomcat, 2 replicas) → vprodb (MySQL) / vpromc (Memcached) / rmq01 (RabbitMQ)
   ├─ kyverno:          checks, fixes and generates resources for every new pod and namespace
   └─ policy-reporter:  dashboard, metrics and alerts for policy results
```

| Component | Where it runs | Detailed docs |
|---|---|---|
| App source + Dockerfile | `src/`, `pom.xml`, `docker/app/` | below |
| Plain Kubernetes manifests (learning step) | `k8s/` | [k8s/README.md](k8s/README.md) |
| Helm charts | `helm/{mysql,memcached,rabbitmq,vproapp}/` | `helm/*/README.md` |
| Environment values | `envs/dev/` (the deployed copy lives on `helm-branch`) | — |
| ArgoCD (GitOps, app-of-apps) | namespace `argocd` | [argocd/README.md](argocd/README.md) |
| Jenkins pipeline | Docker container `jenkins`; `Jenkinsfile` | `jenkins/README.md` on branch `jenkins` |
| Kyverno + Policy Reporter | namespaces `kyverno`, `policy-reporter` | [kyverno/README.md](kyverno/README.md) |
| Cluster housekeeping | `scripts/k8s-cleanup.sh` | [section 6](#6-keeping-minikube-healthy) |

## 2. Branches

| Branch | Content |
|---|---|
| `main` | original project |
| `manual-vprofile-with-vagrant`, `zabbix` | VMs with Vagrant (+ Zabbix monitoring) |
| `ansible-aws`, `terraform-app-with-multiple-ec2s` | AWS with Ansible / Terraform |
| `docker`, `docker-secure` | Docker images / docker-compose |
| `k8s-branch` | plain Kubernetes manifests |
| `helm`, **`helm-branch`** | Helm charts. **ArgoCD deploys from `helm-branch`**, and Jenkins commits image tags to it |
| `argo-cd` | ArgoCD setup |
| `jenkins` | Jenkins pipeline (+ `jenkins/README.md`) |
| **`kubernetes-security`** | **this branch**: everything above + Kyverno policies, Policy Reporter, policy-as-code |

## 3. Prerequisites

| Tool | Version used | Check |
|---|---|---|
| Ubuntu 22.04 (VMware VM) | 16 GB RAM, 2 vCPU, 90 GB disk | `free -h`, `nproc`, `lsblk` |
| Docker | 27.x | `docker version` |
| minikube | Kubernetes v1.37 | `minikube version` |
| kubectl | 1.33+ | `kubectl version --client` |
| Helm | v4.3 | `helm version` |
| Kyverno CLI | **v1.20.0** (must match the cluster) | `kyverno version` |

## 4. Build everything from zero

> The network here is slow (~125 KB/s). Before installing Helm charts, pre-pull their
> images with `minikube image pull <image>`. Otherwise Helm hooks and `--wait` time out.

### 4.1 minikube

```bash
minikube start --driver=docker --memory=10240 --cpus=2
minikube config set memory 10240        # remembered for every later "minikube start"
```

10 GiB for minikube leaves about 5 GiB for Ubuntu, Jenkins and SonarQube. See
[section 6](#6-keeping-minikube-healthy) to change the size of an existing cluster.

### 4.2 ArgoCD + the app (GitOps)

```bash
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update
kubectl apply -f argocd/install/argocd-namespace.yaml
helm upgrade --install argocd argo/argo-cd -n argocd --version 7.7.0 \
  -f argocd/install/values.yaml --wait
kubectl apply -f argocd/projects/vprofile-project.yaml
kubectl apply -f argocd/apps/root-dev.yaml          # app-of-apps -> mysql, memcached, rabbitmq, vproapp

kubectl get applications -n argocd                  # all Synced / Healthy
kubectl get pods -n dev
curl -I http://$(minikube ip):$(kubectl get svc vproapp-service -n dev -o jsonpath='{.spec.ports[0].nodePort}')/
```

Details, the GUI and troubleshooting are in [argocd/README.md](argocd/README.md).
To deploy without ArgoCD instead: `envs/dev/deploy.sh dev`.

### 4.3 Jenkins (CI)

Jenkins runs as a Docker container next to minikube. Its pipeline is `Jenkinsfile`:
checkout → Maven build/test → Checkstyle → (SonarQube) → docker build → image test →
push to Docker Hub → commit `image.tag` to `helm-branch` (ArgoCD then deploys it).
Installation, credentials (`docker-jenkins`, `github-creds`) and every error met along the
way are in `jenkins/README.md` on branch `jenkins`.

### 4.4 Kyverno + Policy Reporter (security)

```bash
# Kyverno engine
helm repo add kyverno https://kyverno.github.io/kyverno/ && helm repo update
helm upgrade --install kyverno kyverno/kyverno -n kyverno --create-namespace \
  --version 3.10.0 -f kyverno/install/kyverno-values.yaml --wait --timeout 15m
kubectl apply -f kyverno/install/kyverno-generate-rbac.yaml

# Policies (always run the gate first)
kyverno/validate-policies.sh
kubectl apply -f kyverno/policies/validate/ -f kyverno/policies/audit/ \
              -f kyverno/policies/mutate/   -f kyverno/policies/generate/ \
              -f kyverno/exceptions/

# Policy Reporter
kubectl create ns policy-reporter
kubectl apply -f kyverno/policy-reporter/alert-receiver.yaml
kubectl create secret generic policy-reporter-slack -n policy-reporter \
  --from-literal=webhook='<your Slack webhook URL>' --from-literal=channel='#k8s-security'
helm repo add policy-reporter https://kyverno.github.io/policy-reporter
helm upgrade --install policy-reporter policy-reporter/policy-reporter -n policy-reporter \
  --version 3.11.2 -f kyverno/policy-reporter/values.yaml --wait --timeout 15m
kubectl port-forward -n policy-reporter svc/policy-reporter-ui 8082:8080   # http://localhost:8082

# Prove it works
kubectl create ns vprofileapp
kyverno/acceptance/run-acceptance.sh
```

What each policy does, and why, is in [kyverno/README.md](kyverno/README.md). In short:

| Layer | Effect |
|---|---|
| Validate (Enforce) | denies privileged, root, host-access, no-limits and untrusted/`:latest` images |
| Mutate | adds `runAsNonRoot`, `allowPrivilegeEscalation: false`, read-only root filesystem, default resources, `team`/`environment` labels |
| Generate | every new namespace gets default-deny NetworkPolicy + DNS, ResourceQuota, LimitRange and the pull Secret |
| Exceptions | vproapp (Tomcat needs a writable filesystem); `dev` (no generated default-deny) |
| Audit | `require-probes` reports and alerts, never blocks |

## 5. Daily commands

```bash
minikube start                                   # after a reboot
scripts/k8s-cleanup.sh heal                      # if pods are stuck after an unclean stop
kubectl get applications -n argocd               # GitOps status
kubectl get pods -A | grep -v Running            # anything broken?
kubectl get policyreport -A                      # policy results
scripts/k8s-cleanup.sh status                    # CPU / RAM / disk
docker start jenkins sonarqube                   # CI tools (they are separate containers)
```

## 6. Keeping minikube healthy

### Resource limits (2 vCPU, 16 GB RAM VM)

| Resource | Setting | Why |
|---|---|---|
| RAM | minikube **10 GiB** | 6 GiB was too small: minikube was killed (exit 137) and `kubectl` hit TLS timeouts |
| CPU | 2 vCPU, shared | **This is the real limit.** Pods reserve ~1.8 of 2 CPUs (kube-system 850m, dev 650m, kyverno 300m). Once the reservations reach 100%, new pods stay `Pending: Insufficient cpu` even though the CPU is mostly idle |
| Disk | 14 GB free on `/` | Docker volumes and images; see below |

Change the memory of an existing cluster without recreating it:

```bash
minikube stop
docker update --memory 10g --memory-swap 10g minikube
minikube config set memory 10240
minikube start
docker inspect minikube --format '{{.HostConfig.Memory}}'      # 10737418240
```

**Best improvement: give the VM more vCPUs.** In VMware, shut the VM down, open Settings →
Processors and set 4, then boot. minikube uses all host CPUs automatically.

**Use the full 90 GB disk.** The disk is 90 GB, but the root partition is still 59.5 GB:

```bash
sudo growpart /dev/sda 3        # sudo apt install cloud-guest-utils  (if growpart is missing)
sudo resize2fs /dev/sda3
df -h /                         # ~88G
```

### After every task: delete its namespace

```bash
scripts/k8s-cleanup.sh ns <task-namespace> [...]   # deletes it + finished pods, prints usage
```

- Deleting a namespace frees the CPU/RAM its pods reserved, and Kyverno's generated objects go with it.
- The script never deletes `kube-system`, `kyverno`, `argocd`, `policy-reporter` or `default`.
- It skips namespaces that **ArgoCD deploys into** (`dev`), because ArgoCD would recreate them. Delete the Application first: `kubectl delete application <name> -n argocd`.

Other housekeeping:

| Command | Frees |
|---|---|
| `docker builder prune -af` | Docker build cache (4.6 GB here); only makes the next build slower |
| `scripts/k8s-cleanup.sh images` | images inside minikube that no pod uses (asks first; they must be downloaded again) |
| `docker volume ls` / `docker volume rm <name>` | old volumes. **Never** remove `minikube` or `jenkins_home` |

### After an unclean stop (VM suspended, OOM kill)

Pods can stay `Completed`/`Error` instead of restarting. When that happens to the
**Kyverno admission controller**, its webhooks reject every new pod in `dev`. Fix:

```bash
scripts/k8s-cleanup.sh heal       # restarts stuck controller-owned pods + storage-provisioner
```

## 7. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Pod `Pending`, event `Insufficient cpu` | CPU reservations at 100% (2 vCPU) | delete finished namespaces; add vCPUs; lower requests |
| `kubectl`: TLS handshake timeout / `no route to host` | minikube out of RAM or stopped | `minikube status`; give it 10 GiB (section 6) |
| ArgoCD app `Progressing` forever | Service type LoadBalancer on minikube | use NodePort (done in `envs/dev`) |
| vproapp readiness fails, `GET /login` 405 | this app version answers 405 on `/login` | probe path `/` (done) |
| App: DB `Access denied` | wrong credentials in `application.properties` | root/`vprodbpass`, rabbitmq guest/guest (done) |
| Every new pod is denied after a restart | Kyverno admission pods stuck | `scripts/k8s-cleanup.sh heal` |
| `kubectl apply` ClusterPolicy is rejected | Kyverno v1.20 dropped legacy policies | use `policies.kyverno.io/v1` (see kyverno/README.md) |
| Helm `pre-upgrade hooks failed … DeadlineExceeded` | hook image download too slow, or no CPU for the hook | `minikube image pull` first; free CPU |
| Generated NetworkPolicy/Quota disappeared | a GeneratingPolicy matched CREATE only | match `[CREATE, UPDATE]` (done) |
| Policy Reporter shows no results for `dev` | chart default `uncontrolledOnly: true` | set to `false` (done in values) |

## 8. Security notes

- **Secrets are never committed.** The Docker Hub token, GitHub token and SonarQube token live in Jenkins credentials. The Slack webhook lives in a Kubernetes Secret. The ArgoCD admin password is in `argocd-initial-admin-secret`.
- **`.vagrant/` is ignored.** It held Vagrant's generated SSH private keys and was removed from this branch. The keys are still in older commits and on other branches, so treat them as leaked: `vagrant destroy` + `vagrant up` creates new ones.
- **Images:** only `docker.io/ahmedessam404/*` and the official `mysql`, `rabbitmq`, `memcached` and `busybox` images may run, always with a fixed tag (Kyverno `restrict-image-registries`).
- **Pods** run as non-root, without privilege escalation, with resource limits and with probes (checked by Kyverno).

## 9. Known issues / TODO

- The SonarQube stages in `Jenkinsfile` are commented out.
- The unit-test stage runs 0 tests.
- The docker-compose app build context is broken.
- The Helm charts on `helm-branch` don't yet set `runAsNonRoot`/`runAsUser` themselves; Kyverno's mutation adds them.
- Apply `kyverno/argocd/kyverno-policies-app.yaml` once `kyverno/` is merged to `main`, and protect `main` with the `kyverno-policies / validate` check.
- `kyverno/regcred` is a placeholder pull Secret; replace it with a real read-only Docker Hub token.
- PagerDuty alerts would go through Alertmanager; there is no native Policy Reporter target.
