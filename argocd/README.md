# ArgoCD for vprofile (GitOps)

With Helm alone **you** run `helm upgrade` from your laptop. With ArgoCD, **git is the
source of truth**: ArgoCD watches the repo and makes the cluster match it. To deploy, you
`git push`; to roll back, you `git revert`.

```
you ──git push──► GitHub (helm-branch)
                      │  ArgoCD polls every ~3 min (or "Refresh" in the UI)
                      ▼
             ArgoCD (namespace argocd)
                      │  helm template helm/<chart> -f envs/dev/<chart>-values.yaml
                      ▼
             namespace dev: mysql, memcached, rabbitmq, vproapp
```

```
argocd/
├── install/
│   ├── argocd-namespace.yaml   namespace "argocd"
│   ├── values.yaml             values for the official argo-cd Helm chart
│   └── argocd-ingress.yaml     OPTIONAL: UI at http://argocd.local (nginx, minikube)
├── projects/
│   └── vprofile-project.yaml   AppProject "vprofile": allowed repo + namespaces + kinds
└── apps/
    ├── root-dev.yaml           app of apps: deploys everything in apps/dev/
    └── dev/
        ├── mysql-app.yaml      wave 0
        ├── memcached-app.yaml  wave 0
        ├── rabbitmq-app.yaml   wave 0
        └── vpro-app.yaml       wave 1 (after the backends are Healthy)
```

---

## 1. Before you start

ArgoCD deploys **what is on GitHub**, not what is on your disk. So:

1. The charts must render. Remove the leftover scaffold files, which break `mysql` and
   `vproapp`:

   ```bash
   rm helm/vproapp/templates/httproute.yaml helm/mysql/templates/deployment.yaml
   for c in mysql memcached rabbitmq vproapp; do
     helm template $c helm/$c -n dev -f envs/dev/$c-values.yaml > /dev/null && echo "$c OK"
   done
   ```

2. Commit and **push** `helm/`, `envs/` and `argocd/` to `helm-branch`:

   ```bash
   git add helm envs argocd && git commit -m "fix argocd apps and charts" && git push origin helm-branch
   ```

3. Free up the cluster. ArgoCD deploys to namespace **`dev`**. The manual Helm releases in
   `default` would be a second full copy of the stack, and minikube has only 2 CPUs:

   ```bash
   helm uninstall vproapp rabbitmq memcached mysql -n default
   # (the old PVC mysql-data-vprodb-0 in "default" stays; delete it if you don't need it)
   ```

---

## 2. Install ArgoCD

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

kubectl apply -f argocd/install/argocd-namespace.yaml
helm upgrade --install argocd argo/argo-cd -n argocd \
  --version 7.7.0 -f argocd/install/values.yaml --wait

kubectl get pods -n argocd          # all Running: server, repo-server, application-controller, redis, ...
```

`--version 7.7.0` pins the chart (ArgoCD v2.13). What `install/values.yaml` changes:

| Setting | Why |
|---|---|
| `configs.params.server.insecure: true` | the UI serves plain HTTP inside the cluster; simpler port-forward and lets the nginx Ingress work |
| `configs.cm.resource.customizations.health.argoproj.io_Application` | gives Applications a health status, so **sync waves** between child apps really wait |
| `dex.enabled: false` | no SSO on minikube; log in as `admin` |

### Open the UI

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:80     # keep it open
# http://localhost:8080
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

User **`admin`**, password from the command above. Change it after the first login (User
Info → Update Password), then delete the `argocd-initial-admin-secret`.

Optional, a real hostname instead of port-forward:

```bash
minikube addons enable ingress
echo "$(minikube ip) argocd.local" | sudo tee -a /etc/hosts
kubectl apply -f argocd/install/argocd-ingress.yaml      # http://argocd.local
```

---

## 3. Deploy vprofile (bootstrap, once)

```bash
kubectl apply -f argocd/projects/vprofile-project.yaml   # 1. the project first (apps reference it)
kubectl apply -f argocd/apps/root-dev.yaml               # 2. the root app; it creates the other 4
```

That's the last `kubectl apply` you need. From now on, git drives everything.

What happens:

1. `vprofile-dev-root` syncs `argocd/apps/dev/` and creates 4 Applications.
2. **Wave 0**: `mysql-dev`, `memcached-dev`, `rabbitmq-dev` sync and start their pods.
3. The root app waits until all three are **Healthy** (MySQL can take a few minutes on
   first boot: it imports the seed SQL).
4. **Wave 1**: `vproapp-dev` syncs. Tomcat finds its backends already running.

Watch it:

```bash
kubectl get applications -n argocd -w
# NAME                SYNC STATUS   HEALTH STATUS
# vprofile-dev-root   Synced        Healthy
# mysql-dev           Synced        Healthy
# ...
kubectl get pods -n dev
```

Open the app:

```bash
echo "http://$(minikube ip):$(kubectl -n dev get svc vproapp-service -o jsonpath='{.spec.ports[0].nodePort}')"
```

---

## 4. Daily workflow

### Change something (image tag, replicas, resources, ...)

```bash
vim envs/dev/vproapp-values.yaml          # e.g. replicaCount: 3
git commit -am "vproapp: 3 replicas" && git push
```

ArgoCD notices within ~3 minutes (or click **Refresh** in the UI) and syncs. No `helm`,
no `kubectl`.

### Roll back

```bash
git revert <commit> && git push
```

The UI's **History and Rollback** also works, but **auto-sync re-applies git** right after,
so with `automated` sync the real rollback is a git revert.

### Someone changes the cluster by hand

```bash
kubectl -n dev scale deploy vproapp --replicas=5
```

`selfHeal: true` puts it back to the value in git within seconds. **Git wins.**

### Delete a resource

Remove it from the chart and push. `prune: true` deletes it from the cluster. Without
`prune`, ArgoCD only marks it **OutOfSync**.

### Add another environment (qa)

1. Copy `envs/dev/` to `envs/qa/` and change what differs.
2. Copy `apps/dev/` to `apps/qa/`: change `-dev` to `-qa` in names, `namespace: qa`, and
   `envs/qa/` in `valueFiles`.
3. Copy `root-dev.yaml` to `root-qa.yaml` with `path: argocd/apps/qa`, then
   `kubectl apply -f argocd/apps/root-qa.yaml`. (`qa` is already allowed in the project.)

---

## 5. Helm under ArgoCD: what's different

| | Helm by hand | ArgoCD |
|---|---|---|
| Who runs it | you: `helm upgrade` | ArgoCD: `helm template`, then applies the YAML |
| `helm list` | shows the releases | **shows nothing**: ArgoCD keeps no Helm release |
| `helm test` | works | **doesn't work**, and ArgoCD skips `helm.sh/hook: test` pods |
| `helm rollback` | works | use `git revert` |
| `.Release.Name` | what you typed | `spec.source.helm.releaseName` (set to the chart name here) |
| `.Release.Namespace` | `-n` | `spec.destination.namespace` (`dev`) |
| Values | `-f file` | `spec.source.helm.valueFiles`, **relative to `path`** and inside the repo |

To run a chart's connection test by hand, render just the test pod and apply it:

```bash
helm template vproapp helm/vproapp -n dev -f envs/dev/vproapp-values.yaml \
  -s templates/tests/test-connection.yaml | kubectl apply -n dev -f -
kubectl -n dev logs vproapp-test-connection -f; kubectl -n dev delete pod vproapp-test-connection
```

---

## 6. The Application file, field by field

```yaml
spec:
  project: vprofile                     # AppProject that must allow repo + destination
  source:
    repoURL: https://github.com/Ahmed363-Essam/vprofile-multi-vms.git   # exact match with sourceRepos
    targetRevision: helm-branch         # branch, tag or commit. HEAD = the default branch (main)
    path: helm/mysql                    # folder with Chart.yaml
    helm:
      releaseName: mysql
      valueFiles:
        - ../../envs/dev/mysql-values.yaml    # relative to path
  destination:
    server: https://kubernetes.default.svc   # this cluster
    namespace: dev
  syncPolicy:
    automated: {prune: true, selfHeal: true} # sync on every git change, delete + repair
    syncOptions: [CreateNamespace=true]      # create "dev" if missing
```

| Annotation / field | Meaning |
|---|---|
| `argocd.argoproj.io/sync-wave: "0"` | order inside a sync: lower waves first, each must be Healthy before the next |
| `finalizers: resources-finalizer.argocd.argoproj.io` | deleting the Application also deletes its resources. Without it, they're left running |
| `retry` | retry a failed sync up to 5 times (5s, 10s, 20s... max 3m) |

---

## 7. Troubleshooting

| Symptom (Application status / message) | Cause | Fix |
|---|---|---|
| `repository not permitted in project` | `repoURL` ≠ `sourceRepos` (typo, trailing `"`, `.git` missing) | make them identical |
| `app path does not exist` | wrong `path`, or the branch in `targetRevision` doesn't have it | check `git ls-tree origin/<branch> <path>` |
| `... values.yaml: no such file or directory` | wrong `valueFiles` name or relative path | path is relative to `path` |
| `nil pointer evaluating interface {}.enabled` | the chart on GitHub doesn't render | `helm template` it locally, fix, push |
| `namespace dev is not permitted in project` | destination not in the project | add it to `destinations` |
| `resource :Namespace is not permitted` | `CreateNamespace=true` but Namespace not in `clusterResourceWhitelist` | add `group: "", kind: Namespace` |
| App stuck `Progressing` | a pod never becomes Ready | `kubectl -n dev describe pod ...` |
| vproapp syncs before MySQL is ready | no Application health check | the `resource.customizations` in `install/values.yaml` |
| Change pushed but nothing happens | polling interval | UI **Refresh**, or `kubectl -n argocd annotate app <name> argocd.argoproj.io/refresh=hard --overwrite` |
| Manual `kubectl` change disappears | `selfHeal: true` | change git instead |

Useful:

```bash
kubectl get applications -n argocd
kubectl describe application mysql-dev -n argocd       # Conditions + sync result at the bottom
kubectl -n argocd logs deploy/argocd-repo-server       # Helm render errors
kubectl -n argocd logs statefulset/argocd-application-controller
```

---

## 8. Uninstall

```bash
kubectl delete -f argocd/apps/root-dev.yaml     # finalizers delete the child apps and everything in dev
kubectl delete pvc -n dev mysql-data-vprodb-0   # the MySQL data (not tracked by ArgoCD)
helm uninstall argocd -n argocd
kubectl delete crd applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io   # helm keeps CRDs
```

---

## 9. Known issues / TODO

1. **Passwords in git.** `envs/dev/*-values.yaml` hold the MySQL and RabbitMQ passwords, and
   ArgoCD reads them from GitHub. Fine for dev, since the WAR has them baked in anyway. For
   real environments use **Sealed Secrets** or **External Secrets** with the charts'
   `existingSecret` option.
2. **Branch-based.** `targetRevision: helm-branch`. Once merged, point the apps at `main`,
   or pin a tag per environment (`qa` → `v1.2.0`).
3. **Image tag `latest`.** ArgoCD only syncs when **git** changes. A new image pushed under
   the same `latest` tag is never deployed. Use version tags and bump `image.tag` in git
   (later: Argo CD Image Updater).
4. **Root app uses the `vprofile` project.** It can create Applications in `argocd`, so a
   change in `apps/dev/` could define an app in another project. For a shared cluster, give
   the root app its own tightly scoped project.
