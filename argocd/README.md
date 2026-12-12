# ArgoCD for vprofile: GitOps workflow

With Helm alone, **you** run `helm upgrade` from your laptop. With ArgoCD, **git is the
source of truth**: ArgoCD watches the repo and makes the cluster match it.

- To deploy, you `git push`.
- To roll back, you `git revert` and push.
- If someone changes the cluster by hand, ArgoCD puts it back to what git says.

```
you ──git push──► GitHub (helm-branch)
                      │  ArgoCD checks every ~3 min (or click "Refresh")
                      ▼
             ArgoCD (namespace argocd)
                      │  helm template helm/<chart> -f envs/dev/<chart>-values.yaml
                      │  then kubectl apply the result
                      ▼
             namespace dev: mysql, memcached, rabbitmq, vproapp
```

---

## 1. The pieces

```
argocd/
├── install/
│   ├── argocd-namespace.yaml   namespace "argocd"
│   ├── values.yaml             values for the official argo-cd Helm chart
│   └── argocd-ingress.yaml     OPTIONAL: UI at http://argocd.local (nginx, minikube)
├── projects/
│   └── vprofile-project.yaml   AppProject "vprofile": allowed repo, namespaces, kinds
└── apps/
    ├── root-dev.yaml           the ROOT app ("app of apps"): deploys everything in apps/dev/
    └── dev/
        ├── mysql-app.yaml      wave 0
        ├── memcached-app.yaml  wave 0
        ├── rabbitmq-app.yaml   wave 0
        └── vpro-app.yaml       wave 1 (after the backends are Healthy)
```

| Object | What it is | Who creates it |
|---|---|---|
| **AppProject** `vprofile` | guard rails: which repo, which namespaces, which kinds are allowed | you, once (`kubectl apply`) |
| **Application** `vprofile-dev-root` | watches `argocd/apps/dev/` and creates the 4 apps below | you, once (`kubectl apply`) |
| **Application** `mysql-dev`, `memcached-dev`, `rabbitmq-dev`, `vproapp-dev` | each one: "render `helm/<chart>` with `envs/dev/<chart>-values.yaml` into namespace `dev`" | the root app, from git |

```
vprofile-dev-root   ← applied by hand ONCE ("bootstrap")
   ├── mysql-dev      → helm/mysql     + envs/dev/mysql-values.yaml     → dev
   ├── memcached-dev  → helm/memcached + envs/dev/memcached-values.yaml → dev
   ├── rabbitmq-dev   → helm/rabbitmq  + envs/dev/rabbitmq-values.yaml  → dev
   └── vproapp-dev    → helm/vproapp   + envs/dev/vproapp-values.yaml   → dev
```

**The key idea:** ArgoCD doesn't watch GitHub by itself. It only watches what an
**Application** points to. No Applications = nothing is watched, and pushes do nothing.

---

## 2. Install ArgoCD (once per cluster)

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

kubectl apply -f argocd/install/argocd-namespace.yaml
helm upgrade --install argocd argo/argo-cd -n argocd \
  --version 7.7.0 -f argocd/install/values.yaml --wait

kubectl get pods -n argocd      # server, repo-server, application-controller, redis, ... all Running
```

What [`install/values.yaml`](install/values.yaml) changes:

| Setting | Why |
|---|---|
| `configs.params.server.insecure: true` | the UI serves plain HTTP inside the cluster: simple port-forward, and the nginx Ingress works |
| `configs.cm.resource.customizations.health.argoproj.io_Application` | gives an Application a health status, so **sync waves** between child apps really wait |
| `dex.enabled: false` | no SSO on minikube; log in as `admin` |

### Open the GUI

The GUI is part of `argocd-server`, so there's nothing extra to install.

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:80        # keep this terminal open
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

Open **http://localhost:8080** and log in with user **`admin`** and the password above.
After the first login, change it (User Info → Update Password), then
`kubectl -n argocd delete secret argocd-initial-admin-secret`.

Optional, a hostname instead of port-forward:

```bash
minikube addons enable ingress
echo "$(minikube ip) argocd.local" | sudo tee -a /etc/hosts
kubectl apply -f argocd/install/argocd-ingress.yaml             # http://argocd.local
```

---

## 3. Bootstrap vprofile (once, and again after deleting all apps)

ArgoCD reads **GitHub**, not your disk. Before bootstrapping, make sure what's pushed
renders:

```bash
for c in mysql memcached rabbitmq vproapp; do
  helm template $c helm/$c -n dev -f envs/dev/$c-values.yaml > /dev/null && echo "$c OK"
done
git status                     # nothing left to commit?
git push origin helm-branch
```

Then:

```bash
kubectl apply -f argocd/projects/vprofile-project.yaml   # 1. project first (apps reference it)
kubectl apply -f argocd/apps/root-dev.yaml               # 2. root app; it creates the other 4
kubectl get applications -n argocd -w                    # watch them appear
```

What happens:

1. `vprofile-dev-root` reads `argocd/apps/dev/` from GitHub and creates 4 Applications.
2. **Wave 0**: `mysql-dev`, `memcached-dev` and `rabbitmq-dev` sync and start their pods.
3. The root app waits until all three are **Healthy**. MySQL's first boot takes a few
   minutes: it imports the seed SQL.
4. **Wave 1**: `vproapp-dev` syncs. Tomcat finds its backends already running.

Expected at the end:

```
NAME                SYNC STATUS   HEALTH STATUS
memcached-dev       Synced        Healthy
mysql-dev           Synced        Healthy
rabbitmq-dev        Synced        Healthy
vproapp-dev         Synced        Healthy
vprofile-dev-root   Synced        Healthy
```

Open the app:

```bash
echo "http://$(minikube ip):$(kubectl -n dev get svc vproapp-service -o jsonpath='{.spec.ports[0].nodePort}')"
```

Log in with `admin_vp` / `admin_vp`.

**That `kubectl apply` of the root app is the only manual step.** From then on, git drives
everything.

---

## 4. The daily workflow: change → push → ArgoCD applies

```bash
vim envs/dev/vproapp-values.yaml        # e.g. replicaCount: 4
git commit -am "vproapp: 4 replicas"
git push origin helm-branch
```

Then wait up to **~3 minutes**, or skip the wait (see [section 5](#5-why-nothing-happened-after-my-push-polling)).

What you'll see:

```
vproapp-dev   OutOfSync    Healthy        ← ArgoCD saw the new commit
vproapp-dev   Synced       Progressing    ← applied; the new pod is starting (0/1)
vproapp-dev   Synced       Healthy        ← all replicas Ready (4/4)
```

| You change | Where | ArgoCD does |
|---|---|---|
| replicas, resources, image tag, Service type | `envs/dev/<chart>-values.yaml` | re-renders the chart and applies the diff |
| a template (new resource, new probe...) | `helm/<chart>/templates/` | same |
| add an app | new file in `argocd/apps/dev/` | the root app creates the new Application |
| remove an app | delete its file in `argocd/apps/dev/` | the root app deletes it and everything it deployed (`prune`) |

### Roll back

```bash
git log --oneline -5
git revert <commit> && git push origin helm-branch
```

The UI's **History and Rollback** also works, but **auto-sync re-applies git** right after,
so with automated sync the real rollback is a `git revert`.

### Manual changes don't stick

```bash
kubectl -n dev scale deploy vproapp --replicas=10
kubectl -n dev get deploy vproapp -w       # back to the value in git within seconds
```

`selfHeal: true` undoes any change that isn't in git. **Git wins.** Don't fix things with
`kubectl edit`, `kubectl patch` or `helm upgrade`: change git instead.

---

## 5. Why nothing happened after my push (polling)

ArgoCD doesn't get a message when you push. It **polls** GitHub about every **3 minutes**.
Right after a push, `kubectl get pods` still shows the old state. That's normal.

To check now instead of waiting:

- **UI:** open the app → **Refresh**.
- **Terminal:**
  ```bash
  kubectl -n argocd annotate application vproapp-dev argocd.argoproj.io/refresh=normal --overwrite
  ```

Check which commit ArgoCD is on:

```bash
git log --oneline -1 origin/helm-branch                                              # what you pushed
kubectl get application vproapp-dev -n argocd -o jsonpath='{.status.sync.revision}{"\n"}'   # what ArgoCD synced
```

If they differ, ArgoCD hasn't polled yet: refresh.

To make it instant, add a GitHub **webhook** to `https://<argocd-host>/api/webhook`. That
needs ArgoCD reachable from the internet, so on a local minikube use Refresh instead.

---

## 6. Sync and health: what the statuses mean

| SYNC STATUS | Meaning |
|---|---|
| **Synced** | the cluster matches git |
| **OutOfSync** | git and the cluster differ: a new commit, or a manual change. Auto-sync fixes it |
| **Unknown** | ArgoCD can't render the source (bad path, bad values file, chart error) |

| HEALTH STATUS | Meaning |
|---|---|
| **Healthy** | every resource is healthy |
| **Progressing** | something is still starting (a pod not Ready yet, a rollout in progress) |
| **Degraded** | something failed (CrashLoopBackOff, failed rollout) |
| **Missing** | a resource from git doesn't exist in the cluster |

An app's health is the **worst** health of its resources, and the root app's health is the
worst of its child apps. Per resource:

| Kind | Healthy when |
|---|---|
| Deployment | **all** replicas updated and available (e.g. 4/4) |
| StatefulSet | all replicas Ready (`vprodb-0`) |
| Service `ClusterIP` / `NodePort` / `ExternalName` | right away |
| Service **`LoadBalancer`** | only when it gets an **external IP** |
| Application (with the health check in `install/values.yaml`) | the child app's own health |

To see which resource holds an app back:

```bash
kubectl get application vproapp-dev -n argocd \
  -o jsonpath='{range .status.resources[*]}{.kind}{"/"}{.name}{"  "}{.health.status}{"\n"}{end}'
```

> **Lesson learned:** `vproapp-service` was `type: LoadBalancer`. minikube never gives a
> LoadBalancer an IP (`EXTERNAL-IP <pending>`), so ArgoCD kept `vproapp-dev`, and with it the
> root app, **Progressing forever**, even though the app worked. Fix: `type: NodePort` in
> `envs/dev/vproapp-values.yaml`. On a cloud cluster, `LoadBalancer` gets an IP and works.

---

## 7. Deleting things: what comes back and what doesn't

| You run | What happens | Comes back by itself? |
|---|---|---|
| `kubectl delete pod/deploy ... -n dev` | ArgoCD recreates it within seconds (`selfHeal`) | ✅ yes, no push needed |
| `kubectl delete application vproapp-dev -n argocd` | the app is deleted, and the root app recreates it right away | ✅ yes, no push needed |
| `helm uninstall vproapp` | nothing: ArgoCD keeps no Helm release | — |
| delete `argocd/apps/dev/vpro-app.yaml` + push | the app and everything it deployed are deleted (`prune`) | ✅ put the file back and push |
| delete the root app (UI or `kubectl delete -f argocd/apps/root-dev.yaml`) | **everything** in `dev` is deleted, and **nothing watches git anymore** | ❌ **no**: a push does nothing. Re-run the bootstrap (section 3) |

> **Lesson learned:** after deleting all Applications in the GUI, a `git push` does
> **nothing**, because no Application tells ArgoCD to watch the repo. Run
> `kubectl apply -f argocd/apps/root-dev.yaml` once, and pushes work again.

The MySQL PVC (`mysql-data-vprodb-0`) is created by the StatefulSet, **not by ArgoCD**, so
ArgoCD doesn't track it and **doesn't delete it**, even when you delete every app. The
namespace `dev` stays too. After a re-bootstrap, MySQL reattaches the same disk: **your data
is still there**, and the seed SQL doesn't run again. To really start from an empty
database, delete it yourself: `kubectl delete pvc mysql-data-vprodb-0 -n dev`.

---

## 8. Where Jenkins fits (CI) and where ArgoCD fits (CD)

**Jenkins does CI, ArgoCD does CD.** They never talk to each other directly. **Git is the
handoff.**

```
code push ──► Jenkins (CI)
               1. mvn build, unit/integration tests, Sonar     ← Jenkinsfile today
               2. upload WAR to Nexus                          ← Jenkinsfile today
               3. docker build + push 3booda24/vprofileapp:<BUILD_ID>       ← TODO
               4. set image.tag: "<BUILD_ID>" in envs/dev/vproapp-values.yaml,
                  git commit + push                                         ← TODO
                         │
                         ▼  the commit in git IS the deploy request
              ArgoCD (CD) sees the commit → new pods in dev
```

| | Jenkins (CI) | ArgoCD (CD) |
|---|---|---|
| Job | build, test, publish the image | make the cluster match git |
| Triggered by | a code push | a change in `helm/`, `envs/`, `argocd/` |
| Touches the cluster? | **no**: no `kubectl`, no `helm upgrade` | **yes**, the only thing that does |
| Last step | a **git commit** changing `image.tag` | running pods |

If Jenkins deployed with `helm upgrade` or `kubectl`, `selfHeal` would undo it to match git.

**Use version tags, never `latest`.** ArgoCD deploys only when **git** changes. Pushing a
new `latest` image changes nothing in git, so nothing is redeployed.

---

## 9. Helm under ArgoCD: what's different

| | Helm by hand | ArgoCD |
|---|---|---|
| Who runs it | you: `helm upgrade` | ArgoCD: `helm template`, then applies the YAML |
| `helm list` | shows the releases | **shows nothing** for the apps (only `argocd` itself) |
| `helm test` | works | **doesn't work**; ArgoCD skips `helm.sh/hook: test` pods |
| `helm rollback` | works | use `git revert` |
| `.Release.Name` | what you typed | `spec.source.helm.releaseName` (the chart name here) |
| `.Release.Namespace` | `-n` | `spec.destination.namespace` (`dev`) |
| Values | `-f file` | `spec.source.helm.valueFiles`, **relative to `path`**, inside the repo |

To run a chart's connection test anyway, render just the test pod and apply it:

```bash
helm template vproapp helm/vproapp -n dev -f envs/dev/vproapp-values.yaml \
  -s templates/tests/test-connection.yaml | kubectl apply -n dev -f -
kubectl -n dev logs -f vproapp-test-connection
kubectl -n dev delete pod vproapp-test-connection
```

---

## 10. The Application file, field by field

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: vproapp-dev
  namespace: argocd                         # Applications always live in the argocd namespace
  annotations:
    argocd.argoproj.io/sync-wave: "1"       # lower waves first; each must be Healthy before the next
  finalizers:
    - resources-finalizer.argocd.argoproj.io   # deleting the app also deletes what it deployed
spec:
  project: vprofile                         # must allow this repo + destination
  source:
    repoURL: https://github.com/Ahmed363-Essam/vprofile-multi-vms.git   # EXACT match with sourceRepos
    targetRevision: helm-branch             # branch/tag/commit. HEAD = default branch (main!)
    path: helm/vproapp                      # the folder with Chart.yaml
    helm:
      releaseName: vproapp
      valueFiles:
        - ../../envs/dev/vproapp-values.yaml   # relative to path
  destination:
    server: https://kubernetes.default.svc  # this cluster
    namespace: dev
  syncPolicy:
    automated:
      prune: true                           # delete resources removed from git
      selfHeal: true                        # undo manual changes
    syncOptions:
      - CreateNamespace=true                # create "dev" if missing
    retry:
      limit: 5                              # retry a failed sync 5 times (5s, 10s, 20s... max 3m)
```

---

## 11. How to test the workflow

Run these in order. Each one proves one more part of the GitOps loop.

| # | What it proves | Do | Expected |
|---|---|---|---|
| 1 | everything is deployed | `kubectl get applications -n argocd` | 5 × `Synced` / `Healthy` |
| 2 | the app works | open `http://$(minikube ip):<nodePort>`, log in `admin_vp` | Welcome page |
| 3 | **push = deploy** | change `replicaCount` in `envs/dev/vproapp-values.yaml`, push, Refresh | `OutOfSync` → `Progressing` → `Healthy`; pod count changes |
| 4 | **git wins** | `kubectl -n dev scale deploy vproapp --replicas=10` | back to the git value within seconds |
| 5 | **self-healing** | `kubectl -n dev delete deploy vproapp` | recreated within seconds |
| 6 | **revert = rollback** | `git revert HEAD && git push`, Refresh | previous value comes back |
| 7 | **remove/restore an app via git** | `git rm argocd/apps/dev/vpro-app.yaml`, push; then `git revert HEAD`, push | `vproapp-dev` disappears, then comes back |
| 8 | **sync waves** | delete the root app, re-bootstrap (section 3), watch `kubectl get applications -n argocd -w` | `vproapp-dev` appears only after the 3 backends are Healthy |

---

## 12. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Pushed, nothing changes | ArgoCD polls every ~3 min | **Refresh** (section 5) |
| Pushed, nothing ever changes; no apps in the UI | no Applications exist | bootstrap again (section 3) |
| App `Progressing` forever, pods all Ready | Service `type: LoadBalancer` on minikube | `type: NodePort` in the env values (section 6) |
| `repository not permitted in project` | `repoURL` ≠ `sourceRepos` (typo, stray `"`, missing `.git`) | make them identical |
| `app path does not exist` | wrong `path`, or `targetRevision` branch doesn't have it | `git ls-tree origin/helm-branch helm/` |
| `... values.yaml: no such file or directory` | wrong values file name or relative path | relative to `path`; check the file name |
| `nil pointer evaluating interface {}.enabled` | the chart on GitHub doesn't render | `helm template` it locally, fix, push |
| `namespace dev is not permitted in project` | destination not in the project | add it to `destinations` |
| `resource :Namespace is not permitted` | `CreateNamespace=true` but Namespace not allowed | add `group: "", kind: Namespace` to `clusterResourceWhitelist` |
| vproapp starts before MySQL | Application health check missing | the `resource.customizations` in `install/values.yaml` |
| A manual `kubectl` change disappears | `selfHeal: true` | change git instead |
| App `Degraded` | a pod crashes | `kubectl -n dev describe pod ...`, `kubectl -n dev logs ...` |

Useful:

```bash
kubectl get applications -n argocd
kubectl describe application vproapp-dev -n argocd      # Conditions + last sync at the bottom
kubectl -n argocd logs deploy/argocd-repo-server        # Helm render errors
kubectl -n argocd logs statefulset/argocd-application-controller
```

---

## 13. Uninstall everything

```bash
kubectl delete -f argocd/apps/root-dev.yaml       # finalizers delete the child apps and their resources
kubectl delete pvc -n dev --all                   # MySQL data (if still there)
kubectl delete -f argocd/projects/vprofile-project.yaml
helm uninstall argocd -n argocd
kubectl delete crd applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io   # Helm keeps CRDs
kubectl delete namespace dev argocd
```

---

## 14. Known issues / TODO

1. **Old AWS Ingress still on the cluster.** `argocd-server-ingress` (class `alb`, host
   `argocd.pharma.internal`) from the original file does nothing on minikube:
   `kubectl -n argocd delete ingress argocd-server-ingress`.
2. **Initial admin password still in the cluster.** Change it in the UI, then delete
   `argocd-initial-admin-secret`.
3. **Passwords in git.** `envs/dev/*-values.yaml` hold the MySQL and RabbitMQ passwords, and
   ArgoCD reads them from GitHub. Fine for dev (the WAR has them baked in). For real
   environments use **Sealed Secrets** or **External Secrets** with the charts'
   `existingSecret` option.
4. **Image tag `latest`.** ArgoCD can't notice a new `latest` image. Add the Jenkins stages
   from section 8 so every build commits a version tag.
5. **Branch-based.** Apps follow `helm-branch`. After merging, point `targetRevision` at
   `main`, or pin a tag per environment (`qa` → `v1.2.0`).
6. **Root app in the `vprofile` project.** It can create Applications in `argocd`. On a
   shared cluster, give the root app its own tightly scoped project.
7. **minikube has 2 CPUs.** Each extra `vproapp` replica requests 100m CPU and 512Mi RAM.
   If a new pod stays `Pending`, `kubectl -n dev describe pod ...` shows
   `Insufficient cpu/memory`: lower `replicaCount`.
