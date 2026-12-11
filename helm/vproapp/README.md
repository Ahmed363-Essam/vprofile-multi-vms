# vproapp Helm chart (vprofile)

The vprofile **web application**: a Java WAR running in Tomcat. It's the only part users
open in the browser. It reads and writes users in MySQL, caches with memcached and sends
messages to RabbitMQ.

```
Browser
   │  http://<minikube-ip>:<NodePort>   (or Ingress / minikube tunnel)
   ▼
vproapp-service  (LoadBalancer :80 → 8080, sticky sessions)
   │
   ▼
vproapp Deployment  (2 × Tomcat pods :8080)
   │  the WAR connects to vprodb / vprocache01 / vpromq01
   ├── vprodb       (ExternalName) ──► db01   ──► MySQL      (mysql chart)
   ├── vprocache01  (ExternalName) ──► mc01   ──► memcached  (memcached chart)
   └── vpromq01     (ExternalName) ──► rmq01  ──► RabbitMQ   (rabbitmq chart)
```

**Install this chart last.** It needs the other three charts running in the same namespace.

---

## 1. What the chart creates

| Kind | Name | Template | Notes |
|---|---|---|---|
| Deployment | `vproapp` | `templates/deployment.yaml` | 2 Tomcat pods, `3booda24/vprofileapp:latest` |
| Service | `vproapp-service` | `templates/service.yaml` | `LoadBalancer`, port 80 → container 8080, sticky sessions |
| Service × 3 | `vprodb`, `vprocache01`, `vpromq01` | `templates/backend-aliases.yaml` | `ExternalName` DNS aliases to the backend Services |
| ServiceAccount | `vproapp` | `templates/serviceaccount.yaml` | no API token mounted (`automount: false`) |
| Ingress | `vproapp` | `templates/ingress.yaml` | **only if** `ingress.enabled: true` |
| HorizontalPodAutoscaler | `vproapp` | `templates/hpa.yaml` | **only if** `autoscaling.enabled: true` |
| Pod (test hook) | `vproapp-test-connection` | `templates/tests/test-connection.yaml` | runs only with `helm test` |

```
helm/vproapp/
├── Chart.yaml
├── values.yaml
├── .helmignore
└── templates/
    ├── _helpers.tpl            labels, fullname, serviceAccountName
    ├── deployment.yaml
    ├── service.yaml
    ├── backend-aliases.yaml    one ExternalName Service per backendAliases entry
    ├── serviceaccount.yaml
    ├── ingress.yaml            optional
    ├── hpa.yaml                optional
    ├── NOTES.txt               printed after install
    └── tests/test-connection.yaml
```

Environment values: [`envs/dev/vproapp-values.yaml`](../../envs/dev/vproapp-values.yaml).

### Why there are no env vars, Secrets or ConfigMaps

The app does **not** read its connection settings from Kubernetes. Hosts, ports and
passwords are in `application.properties`, **compiled into the WAR** when the image was
built:

| Backend | In the WAR | Real Service |
|---|---|---|
| MySQL | `vprodb:3306`, password `vprodbpass` | `db01` |
| memcached | `vprocache01:11211` | `mc01` |
| RabbitMQ | `vpromq01:15672`, `guest/guest` | `rmq01` |

To check what the image really contains:

```bash
kubectl exec deploy/vproapp -- cat /usr/local/tomcat/webapps/ROOT/WEB-INF/classes/application.properties
```

Because of this, the backend passwords in `envs/dev/*-values.yaml` **must match the WAR**.

### Why ExternalName aliases

The WAR's hostnames (`vprodb`...) differ from the Service names (`db01`...). Instead of
renaming the backends, `backend-aliases.yaml` creates one `ExternalName` Service per alias.
It's a **DNS CNAME** only: no selector, no ports, no IP.

```yaml
{{- range .Values.backendAliases }}     # loop over the list in values
---                                     # one YAML document per alias
kind: Service
metadata:
  name: {{ .name }}                     # . = the current list item
  labels:
    {{- include "vproapp.labels" $ | nindent 4 }}    # $ = root context (. is the item here)
spec:
  type: ExternalName
  externalName: {{ printf "%s.%s.svc.cluster.local" .target $.Release.Namespace }}
{{- end }}
```

`$.Release.Namespace` makes the alias follow the namespace you install into, so the chart
works outside `default` too.

---

## 2. Run it

All commands are run from the **project root**. Install the backends first:

```bash
helm upgrade --install mysql     helm/mysql     -f envs/dev/mysql-values.yaml     --wait --timeout 10m
helm upgrade --install memcached helm/memcached -f envs/dev/memcached-values.yaml --wait
helm upgrade --install rabbitmq  helm/rabbitmq  -f envs/dev/rabbitmq-values.yaml  --wait --timeout 5m
```

Then the app:

```bash
# 1. Check the chart, then check the rendered YAML against the cluster
helm lint helm/vproapp -f envs/dev/vproapp-values.yaml
helm template vproapp helm/vproapp -f envs/dev/vproapp-values.yaml | kubectl apply --dry-run=server -f -

# 2. Install (or upgrade). Tomcat needs 1-2 minutes to deploy the WAR.
helm upgrade --install vproapp helm/vproapp -f envs/dev/vproapp-values.yaml --wait --timeout 10m

# 3. Check it
helm list
kubectl get pod,svc -l app.kubernetes.io/instance=vproapp
```

Expected:

```
pod/vproapp-xxxxxxxxxx-xxxxx   1/1   Running   0   ...
pod/vproapp-xxxxxxxxxx-xxxxx   1/1   Running   0   ...
service/vproapp-service   LoadBalancer   10.x.x.x   <pending>   80:3xxxx/TCP
service/vprocache01       ExternalName   <none>     mc01.default.svc.cluster.local
service/vprodb            ExternalName   <none>     db01.default.svc.cluster.local
service/vpromq01          ExternalName   <none>     rmq01.default.svc.cluster.local
```

`EXTERNAL-IP <pending>` is **normal on minikube**.

### Open it in the browser

| Way | Command | URL |
|---|---|---|
| NodePort (simplest) | `echo "http://$(minikube ip):$(kubectl get svc vproapp-service -o jsonpath='{.spec.ports[0].nodePort}')"` | the printed URL |
| minikube service | `minikube service vproapp-service --url` | the printed URL |
| port-forward | `kubectl port-forward svc/vproapp-service 8080:80` | http://localhost:8080 |
| minikube tunnel | `minikube tunnel` in its own terminal | `http://<EXTERNAL-IP>` |
| Ingress | see [section 5](#5-optional-ingress-and-autoscaling) | http://vprofile.local |

Log in with **`admin_vp` / `admin_vp`**.

Remove it:

```bash
helm uninstall vproapp
```

---

## 3. How to test it

Run the tests in this order. Each one checks one more layer.

### Test 1: Helm's built-in test (aliases + login page)

```bash
helm test vproapp --logs
```

Expected:

```
Phase:          Succeeded
alias vprodb:3306 -> db01 OK
alias vprocache01:11211 -> mc01 OK
alias vpromq01:15672 -> rmq01 OK
GET http://vproapp-service:80/login OK
```

For each `backendAliases` entry it runs `nc -z <alias> <port>`, which checks the DNS alias
**and** that the backend answers. Then it loads `/login` through the Service. `set -e`
makes the first failure fail the whole test.

### Test 2: the pods are ready

```bash
kubectl get pod -l app.kubernetes.io/instance=vproapp      # 1/1 Running, 0 restarts
kubectl get endpoints vproapp-service                      # two <pod-ip>:8080 entries
kubectl logs deploy/vproapp | grep -i "Server startup"     # Tomcat started
```

### Test 3: the aliases resolve from inside the app pod

```bash
kubectl exec deploy/vproapp -- sh -c 'for h in vprodb vprocache01 vpromq01; do getent hosts $h; done'
```

Expected: each alias shows the real Service name, for example
`10.244.0.34  db01.default.svc.cluster.local vprodb.default.svc.cluster.local`.

### Test 4: the login page loads

```bash
URL="http://$(minikube ip):$(kubectl get svc vproapp-service -o jsonpath='{.spec.ports[0].nodePort}')"
curl -s -o /dev/null -w "%{http_code}\n" $URL/login            # 200
```

### Test 5: a real login (app → MySQL)

In the browser: open the URL, log in as `admin_vp` / `admin_vp`, then open **Users**. The
users come from `accounts.user` in MySQL.

Or with curl. The login form has a CSRF token, so read it first:

```bash
J=$(mktemp)
T=$(curl -s -c $J -b $J $URL/login | grep -oP 'name="_csrf"\s+value="\K[^"]+')
curl -s -c $J -b $J -o /dev/null -w "%{http_code} %{redirect_url}\n" \
  --data-urlencode "_csrf=$T" -d 'username=admin_vp&password=admin_vp' $URL/login
# 302 .../welcome   (a redirect back to /login?error means wrong user/password)
curl -s -b $J $URL/users | grep -oE 'Kiran Kumar|Jackie' | sort -u
rm -f $J
```

Without the token, the POST returns **403**: that's Spring Security's CSRF protection, not a
broken app.

### Test 6: sticky sessions

```bash
kubectl get svc vproapp-service -o jsonpath='{.spec.sessionAffinity}{"\n"}'   # ClientIP
```

In the browser, log in and click around for a while: you should stay logged in. Without
`ClientIP` affinity, a request can land on the other pod, which doesn't know your session,
and you're logged out.

### Test 7: a pod can die without downtime

```bash
P=$(kubectl get pod -l app.kubernetes.io/instance=vproapp -o name | head -1)   # pick one pod
kubectl delete $P --wait=false
for i in 1 2 3 4 5; do curl -s -o /dev/null -w "/login -> %{http_code}\n" $URL/login; done   # still 200
kubectl get pod -l app.kubernetes.io/instance=vproapp -w     # a new pod replaces it; Ctrl+C to stop
```

The other pod keeps serving while the new one starts (Tomcat takes 1-2 minutes; the new
pod gets no traffic until its `readinessProbe` on `/login` passes). You may have to log in
again if your session was on the deleted pod.

---

## 4. Values

| Key | Default | Used for |
|---|---|---|
| `name` | `vproapp` | Deployment name (also the HPA and Ingress name) |
| `containerName` | `vproapp` | container name inside the pod |
| `replicaCount` | `2` | Tomcat pods. Ignored when `autoscaling.enabled` |
| `image.repository` / `image.tag` | `3booda24/vprofileapp` / `latest` | ⚠️ pin a real tag (see [known issues](#8-known-issues--todo)) |
| `image.pullPolicy` | `IfNotPresent` | pull only if the node doesn't have it |
| `containerPort` | `8080` | the port **Tomcat** listens on. Named `http` |
| `service.name` | `vproapp-service` | the Service the browser reaches |
| `service.type` | `LoadBalancer` | on minikube also opens a NodePort |
| `service.port` | `80` | Service port → `targetPort: http` (8080) |
| `service.sessionAffinity` | `ClientIP` | sticky sessions |
| `service.sessionAffinityTimeoutSeconds` | `10800` | 3 hours |
| `backendAliases` | `vprodb→db01:3306`, `vprocache01→mc01:11211`, `vpromq01→rmq01:15672` | one ExternalName Service each. `port` is used only by `helm test` |
| `serviceAccount.automount` | `false` | the app never calls the Kubernetes API |
| `podSecurityContext` | seccomp `RuntimeDefault` | **no** `runAsUser`: this image needs root (see known issues) |
| `securityContext` | no privilege escalation, `drop: [ALL]` | container hardening |
| `resources` | req 100m / 512Mi, limit 1 CPU / 768Mi | JVM + Tomcat need far more than 100Mi; small CPU request for a 2-CPU node |
| `startupProbe` | TCP `http`, 30 × 10s | up to 5 min to deploy the WAR before liveness can kill it |
| `livenessProbe` | TCP `http`, every 10s | restart if Tomcat stops listening |
| `readinessProbe` | `GET /login`, every 10s | "ready" means the app really serves pages |
| `ingress.*` | disabled | optional Ingress, see section 5 |
| `autoscaling.*` | disabled, 2-4 pods at 80% CPU | optional HPA, see section 5 |
| `podAnnotations`, `podLabels`, `imagePullSecrets`, `volumes`, `volumeMounts`, `nodeSelector`, `tolerations`, `affinity` | empty | optional, rendered only when set |

Priority, lowest to highest: `values.yaml` → `-f envs/dev/vproapp-values.yaml` → `--set`.

### The ports, once more

| Where | Port | Set by |
|---|---|---|
| Browser → Service | `80` | `service.port` |
| Service → pod | `http` = `8080` | `targetPort: http` in `service.yaml` |
| Tomcat in the container | `8080` | `containerPort` |
| minikube node → Service | `3xxxx` | NodePort, picked by Kubernetes |

Using the port **name** (`http`) in `targetPort` and in the probes keeps the number in one
place. Getting this wrong (container port 80) means the probes never pass and the pods
restart forever.

### startup vs liveness vs readiness

| Probe | Question | On failure |
|---|---|---|
| startupProbe | "Has Tomcat finished starting?" | keeps the other two off until it passes; kills the container after 30 × 10s |
| livenessProbe | "Is it still alive?" | **restarts** the container |
| readinessProbe | "Can it take traffic now?" | removes the pod from the Service (no restart) |

---

## 5. Optional: Ingress and autoscaling

### Ingress (a hostname instead of a NodePort)

```bash
minikube addons enable ingress
echo "$(minikube ip) vprofile.local" | sudo tee -a /etc/hosts
helm upgrade vproapp helm/vproapp -f envs/dev/vproapp-values.yaml --set ingress.enabled=true
kubectl get ingress vproapp                         # ADDRESS = minikube ip
```

Open http://vprofile.local. To keep it on, set `ingress.enabled: true` in
`envs/dev/vproapp-values.yaml` instead of using `--set`. With an Ingress you can switch
`service.type` to `ClusterIP`.

### Autoscaling (HPA)

```bash
minikube addons enable metrics-server               # the HPA needs CPU metrics
helm upgrade vproapp helm/vproapp -f envs/dev/vproapp-values.yaml --set autoscaling.enabled=true
kubectl get hpa vproapp                             # TARGETS: <cpu>%/80%, 2-4 replicas
```

When it's on, the Deployment has no `replicas:` field (the HPA owns it). **Careful:**
sessions live in each pod's memory, so when the HPA scales **down**, users on the removed
pod are logged out. A real fix needs shared sessions (for example, sessions in memcached).

---

## 6. How the templates work (things worth knowing)

- **`range` changes `.`**: inside `{{- range .Values.backendAliases }}`, `.` is one list
  item (`.name`, `.target`), so the root values are reached through **`$`** (`$.Release`,
  `include "vproapp.labels" $`).
- **`with` changes `.` too**: `{{- with .Values.startupProbe }} {{ toYaml . }}` prints just
  the probe. A value that the template never reads (the startupProbe before the fix) does
  nothing, and `helm lint` doesn't warn about it. Compare `values.yaml` with
  `helm template` output.
- **Every value a template reads must exist.** `{{ if .Values.autoscaling.enabled }}` with no
  `autoscaling:` in values fails with `nil pointer evaluating interface {}.enabled`.
- **`if` in `deployment.yaml`**: `replicas` is rendered only when autoscaling is off, so
  `helm upgrade` doesn't fight the HPA.

---

## 7. Troubleshooting

| Symptom | Check | Likely cause |
|---|---|---|
| `nil pointer evaluating ... .enabled` | the template named in the error | template reads a value that isn't in `values.yaml` (`httproute.yaml`, `autoscaling`) |
| Pods `0/1`, restarting | `kubectl describe pod -l app.kubernetes.io/instance=vproapp` | probes on the wrong port, or the startupProbe missing |
| Pod `Pending` | `kubectl describe pod ...` → `Insufficient cpu/memory` | minikube is full; lower requests or `replicaCount` |
| `OOMKilled` | `kubectl describe pod ...` | memory limit below what the JVM needs |
| `/login` works, login fails | `kubectl logs deploy/vproapp` → `Communications link failure` / `Access denied` | MySQL not running, `vprodb` alias missing, or the DB password ≠ the WAR's |
| `UnknownHostException: vprodb` | test 3 | `backend-aliases.yaml` not rendered, or the backend Service doesn't exist |
| `/user/rabbit` hangs | `kubectl logs deploy/vproapp` → `AmqpConnectException` | WAR uses port 15672 (see rabbitmq README) |
| Logged out randomly | test 6 | `sessionAffinity` not `ClientIP`, or a pod was replaced |
| `EXTERNAL-IP <pending>` | | normal on minikube; use the NodePort or `minikube tunnel` |
| POST `/login` → 403 with curl | | missing CSRF token (test 5) |
| Install failed, `helm list` is empty | `helm list --failed`, `helm history vproapp` | failed releases are hidden; `helm uninstall vproapp`, fix, install again |

Useful:

```bash
helm get values vproapp          # values used by the running release
helm get manifest vproapp        # YAML actually applied
helm history vproapp             # revisions; helm rollback vproapp <rev>
kubectl logs deploy/vproapp      # logs of one pod
kubectl logs -l app.kubernetes.io/instance=vproapp --prefix   # logs of all pods
kubectl rollout restart deploy/vproapp                        # restart pods (re-pull :latest)
```

---

## 8. Known issues / TODO

1. **Delete `templates/httproute.yaml`.** It's the `helm create` HTTPRoute (Gateway API).
   It reads `httpRoute.enabled`, which isn't in `values.yaml`, so the chart doesn't render
   while it's there.
   ```bash
   rm helm/vproapp/templates/httproute.yaml
   ```
2. **Image tag `latest`.** With `pullPolicy: IfNotPresent`, a node that already has
   `latest` never pulls a newer one, and you can't tell which version runs. Build with a
   version tag (`3booda24/vprofileapp:1.0.0`) and set `image.tag`.
3. **Config baked into the WAR.** Hostnames, ports and passwords can only change by
   rebuilding the image. Better: read them from env vars, or mount `application.properties`
   from a ConfigMap + Secret. Then the backend passwords could finally leave git.
4. **RabbitMQ port 15672.** The WAR talks to the management UI port instead of AMQP 5672,
   so messaging doesn't really work. Rebuild with `rabbitmq.port=5672`, then set the
   `vpromq01` alias `port: 5672`.
5. **Runs as root.** This image's Tomcat dirs are root-owned. Rebuild from
   `docker/app/Dockerfile` (`USER tomcat`, uid 1001), then add `runAsNonRoot: true`,
   `runAsUser: 1001`, `runAsGroup: 1001` to `podSecurityContext`.
6. **Sessions in pod memory.** Needs sticky sessions, and scaling down or restarting a pod
   logs its users out. Shared sessions (memcached / Redis / Spring Session) would remove both.
7. **No wait for backends.** If the app starts before MySQL is ready, the first logins fail
   until it is. An `initContainer` waiting for `vprodb:3306` would fix the order.
