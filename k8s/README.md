# vprofile on Kubernetes (minikube)

This folder runs the vprofile Java web app on Kubernetes. It replaces the five VMs
(`vagrant/`, `ansible/`) and the five Docker Compose containers (`docker-compose.yaml`).

This README covers:

1. [Architecture](#1-architecture)
2. [Cluster setup](#2-cluster-setup-minikube)
3. [Apply order](#3-apply-order)
4. How each component is built, file by file and field by field:
   [MySQL](#4-mysql-k8svprofile-mysql) ·
   [Memcached](#5-memcached-k8svprofile-mamchaced) ·
   [RabbitMQ](#6-rabbitmq-k8svprofile-rabbit-mq) ·
   [App (Tomcat)](#7-app-tomcat-k8svprofile-app)
5. [Opening the app in a browser](#8-opening-the-app-in-a-browser)
6. [Mistakes I hit and how I fixed them](#9-mistakes-i-hit-and-how-i-fixed-them)
7. [Open issues / TODO](#10-open-issues--todo)
8. [Command cheat sheet](#11-command-cheat-sheet)

---

## 1. Architecture

```
Browser
   │  http://192.168.49.2:<NodePort>   or   http://<EXTERNAL-IP> (minikube tunnel)
   ▼
vproapp-service  (LoadBalancer :80, sticky sessions)
   │
   ▼
vproapp Deployment  (2 × Tomcat pods, :8080)
   │  the WAR connects to vprodb / vprocache01 / vpromq01
   │
   ├── vprodb       (ExternalName) ──► db01   (headless Service) ──► vprodb-0  StatefulSet  MySQL :3306  + PVC 2Gi
   ├── vprocache01  (ExternalName) ──► mc01   (ClusterIP)        ──► vpromc    Deployment   Memcached :11211
   └── vpromq01     (ExternalName) ──► rmq01  (ClusterIP)        ──► rmq01     Deployment   RabbitMQ
```

| Component | Folder | Workload | Service name | Port |
|---|---|---|---|---|
| MySQL 8.0.33 | `vprofile-mysql/` | StatefulSet `vprodb` | `db01` (headless) | 3306 |
| Memcached 1.6 | `vprofile-mamchaced/` | Deployment `vpromc` | `mc01` | 11211 |
| RabbitMQ 4.4 | `vprofile-rabbit-mq/` | Deployment `rmq01` | `rmq01` | see [open issues](#10-open-issues--todo) |
| Tomcat + WAR | `vprofile-app/` | Deployment `vproapp` | `vproapp-service` | 80 → 8080 |

**The most important rule in this project:** in Kubernetes, a **Service name is a DNS
hostname**. The app finds its backends by hostname, so every Service name must match a
hostname the app has in its `application.properties`.

---

## 2. Cluster setup (minikube)

minikube was installed to `~/.local/bin` (no sudo), and the download was checked against
its official checksum.

```bash
minikube start --cpus=2 --memory=3500     # this machine: 2 CPUs, 7 GB RAM
kubectl config current-context            # must print: minikube
kubectl get nodes                         # minikube   Ready
kubectl get storageclass                  # standard (default), needed for the MySQL PVC
```

Notes:

- kubectl used to point at an old, dead context (`pharma-dev-cluster`). Check the context
  before applying anything. Switch with `kubectl config use-context <name>`.
- If `minikube start` fails halfway (for example on a DNS timeout), it leaves a broken
  profile. Fix: `minikube delete` and then `minikube start` again.
- The node has only **2 CPUs**. Keep CPU **requests** small, or pods stay `Pending`
  (see [mistake 17](#app-tomcat)).

---

## 3. Apply order

Secrets and ConfigMaps are **passive**: they only hold data. A pod reads them **when it
starts**, so they must exist **before** the workload that uses them.

```bash
# 1. MySQL
kubectl apply -f vprofile-mysql/mysql-secret.yaml       # ─┐ data only, any order
kubectl apply -f vprofile-mysql/mysql-configmap.yaml    # ─┘
kubectl apply -f vprofile-mysql/mysql-service.yaml      # DNS name db01
kubectl apply -f vprofile-mysql/mysql-statefulset.yaml  # starts the pod, reads Secret + ConfigMap

# 2. Memcached
kubectl apply -f vprofile-mamchaced/

# 3. RabbitMQ
kubectl apply -f vprofile-rabbit-mq/

# 4. App (last: it needs all three backends)
kubectl apply -f vprofile-app/
```

What happens if the order is wrong:

| Missing when the pod starts | What you see |
|---|---|
| Secret | Pod stuck in `CreateContainerConfigError`: `secret "mysql-secret" not found` |
| ConfigMap | Pod stuck in `ContainerCreating`: `configmap "mysql-initdb" not found` |
| Backend Services | App starts, but its logs show connection errors (`Connection refused`, `UnknownHost`) |

Kubernetes retries, so the pod recovers once the missing object is created. Still, keep
the order.

---

## 4. MySQL (`k8s/vprofile-mysql/`)

### Why a StatefulSet and not a Deployment

| | Deployment | StatefulSet |
|---|---|---|
| Pod name | random (`vprodb-7f9c...`) | stable (`vprodb-0`) |
| Storage | shared, or none | **one PVC per pod**, kept across restarts |
| DNS | via Service only | stable per-pod DNS through a headless Service |
| Use for | stateless apps | **databases** |

A database needs a stable identity and its own disk, so MySQL uses a StatefulSet.

### 4.1 `mysql-secret.yaml`: the root password

```yaml
kind: Secret
type: Opaque
stringData:
  MYSQL_ROOT_PASSWORD: ...
```

- **`stringData`** lets you write plain text; Kubernetes base64-encodes it for you.
  With **`data`** you encode it yourself: `echo -n 'value' | base64` (the `-n` matters:
  without it the newline gets encoded too).
- base64 is **encoding, not encryption**. Anyone who can read the YAML or run
  `kubectl get secret -o yaml` can decode it.
- The password must match `jdbc.password` in the app's `application.properties`.
- Every key in a Secret should have a consumer. `MY_SQL_ROOT_USERNAME` is unused (see
  [mistake 2](#mysql)).

### 4.2 `mysql-configmap.yaml`: the seed SQL

```yaml
kind: ConfigMap
metadata:
  name: mysql-initdb
data:
  db_backup.sql: |
    -- the whole db_backup.sql, indented 4 spaces
```

- **Each key under `data` becomes a file** when the ConfigMap is mounted as a volume.
  So key `db_backup.sql` becomes `/docker-entrypoint-initdb.d/db_backup.sql` in the pod.
- `|` is a YAML block scalar: it keeps the newlines of the SQL.
- The ConfigMap **only stores** the SQL. It does not run it. The MySQL image runs every
  `.sql` file in `/docker-entrypoint-initdb.d/`, **only on first start, when
  `/var/lib/mysql` is empty**.
- Generate it from the file instead of copy-pasting:

  ```bash
  kubectl create configmap mysql-initdb --from-file=db_backup.sql \
    --dry-run=client -o yaml > mysql-configmap.yaml
  ```

**Best ways to run a SQL script in a MySQL pod:**

| # | Method | Verdict |
|---|---|---|
| 1 | ConfigMap mounted at `/docker-entrypoint-initdb.d/` | ✅ Used here. Declarative, runs once on an empty disk |
| 2 | SQL baked into a custom image (`docker/db/Dockerfile`) | OK, but you rebuild the image whenever the SQL changes |
| 3 | A Kubernetes `Job` running `mysql < file.sql` | For migrations on an existing DB only |
| 4 | Manual `kubectl exec ... mysql < file.sql` | ❌ Not repeatable, not in git |

### 4.3 `mysql-service.yaml`: headless Service `db01`

```yaml
kind: Service
metadata:
  name: db01            # DNS name
spec:
  clusterIP: None       # headless
  selector:
    app: vprodb         # must equal the pod template labels
  ports:
    - name: mysql
      port: 3306
      targetPort: mysql # named containerPort in the StatefulSet
```

- `clusterIP: None` makes it **headless**: DNS returns the pod IP directly, with no
  virtual IP in front. A StatefulSet needs this (its `serviceName` points here).
- The **selector** is how a Service finds pods. If it doesn't match the pod labels,
  `kubectl get endpoints db01` shows `<none>` and nothing can connect.
- `targetPort: mysql` uses the port **name**, so the number lives in one place only.

### 4.4 `mysql-statefulset.yaml`: the database itself

Field by field:

| Field | Value | Why |
|---|---|---|
| `serviceName` | `db01` | must equal the headless Service name |
| `replicas` | `1` | a single MySQL. Replication needs a lot more setup |
| `selector.matchLabels` / template `labels` | `app: vprodb` | must be identical, and must match the Service selector |
| `securityContext.runAsUser/runAsGroup` | `999` | the `mysql` user built into the image |
| `securityContext.fsGroup` | `999` | makes the mounted PVC writable by mysql |
| `runAsNonRoot` | `true` | refuses to start if the image would run as root |
| `image` | `mysql:8.0.33` | pinned. Same version as `docker/db/Dockerfile` |
| `env MYSQL_ROOT_PASSWORD` | `secretKeyRef` → `mysql-secret` | password comes from the Secret, not the YAML |
| `env MYSQL_DATABASE` | `accounts` | `db_backup.sql` has no `CREATE DATABASE` / `USE`, so the image must create the DB |
| volume `mysql-data` | `/var/lib/mysql` | the DB files, on the PVC |
| volume `initdb` | `/docker-entrypoint-initdb.d`, `readOnly` | the ConfigMap holding the seed SQL |
| `allowPrivilegeEscalation: false` | | = `no-new-privileges` in docker-compose |
| `capabilities.drop: [ALL]` | | = `cap_drop: ALL` in docker-compose |
| `resources` | req 250m / 512Mi, limit 1 CPU / 1Gi | MySQL 8 needs ~400Mi just to start |
| `startupProbe` | `mysqladmin ping`, 30 × 10s | up to 5 minutes for the first boot + SQL import before other probes run |
| `readinessProbe` | `mysql -e 'SELECT 1'` | traffic only when MySQL answers real queries |
| `livenessProbe` | `mysqladmin ping` every 20s | restart the container if MySQL hangs |
| `volumeClaimTemplates` | `mysql-data`, RWO, 2Gi | creates PVC `mysql-data-vprodb-0` automatically. No separate PVC file needed |

The probes use `sh -c` so `$MYSQL_ROOT_PASSWORD` is expanded inside the container.

**Important:** the PVC **survives** `kubectl delete statefulset`. If the data folder is
not empty, MySQL **skips** `db_backup.sql`. To re-seed from scratch, delete the PVC too:
`kubectl delete pvc mysql-data-vprodb-0`.

### 4.5 Testing MySQL

```bash
kubectl get pod,pvc,svc -l app=vprodb
kubectl logs vprodb-0 | grep db_backup          # expect: running /docker-entrypoint-initdb.d/db_backup.sql
kubectl exec -it vprodb-0 -- bash               # shell inside the pod
  mysql -uroot -p"$MYSQL_ROOT_PASSWORD"
  SHOW DATABASES; USE accounts; SHOW TABLES;     # role, user, user_role
  SELECT username FROM user;
kubectl get endpoints db01                      # must show <pod-ip>:3306, not <none>
```

---

## 5. Memcached (`k8s/vprofile-mamchaced/`)

### MySQL vs Memcached

| | MySQL | Memcached |
|---|---|---|
| Stores | data permanently | a **temporary** cache in RAM |
| If the pod dies | data must survive | cache is lost, which is fine: the app rebuilds it from MySQL |
| Workload | StatefulSet | **Deployment** |
| Storage | PVC | **none** |
| Secret / ConfigMap | yes | **none needed** |

### 5.1 `mamcahed-deplyment.yaml`

| Field | Value | Why |
|---|---|---|
| `image` | `memcached:1.6-alpine` | pinned. Never rely on `:latest` |
| `args` | `["-m", "64"]` | 64 MB cache, fits inside the 100Mi memory limit |
| `containerPort` | `11211`, named `vpromc-port` | the name is used by the Service and probes |
| `resources` | 100m / 100Mi (request = limit) | small and predictable |
| `readinessProbe` | `tcpSocket` on `vpromc-port` | the Service sends traffic only once the port is open |
| `livenessProbe` | `tcpSocket`, after 15s, every 20s | restart if memcached hangs |
| `strategy` | RollingUpdate 25% / 25% | default rolling update |

There is no `env:` block: memcached needs no config from Kubernetes.

### 5.2 `mamcahed-services.yaml`

- Name **`mc01`**, type `ClusterIP` (reachable inside the cluster only).
- `selector: app: vpromc` → the Deployment's pods.
- `port: 11211` → `targetPort: vpromc-port`.

### 5.3 Testing

```bash
kubectl get endpoints mc01                 # 10.244.x.x:11211 means selector + readiness are OK
kubectl get endpointslices -l kubernetes.io/service-name=mc01    # newer API (Endpoints is deprecated in v1.33+)
kubectl run mc-test --rm -it --image=busybox:1.36 --restart=Never -- \
  sh -c 'echo stats | nc -w 2 mc01 11211 | head -5'               # expect STAT pid / STAT uptime
```

The `Warning: v1 Endpoints is deprecated` message is not an error.

---

## 6. RabbitMQ (`k8s/vprofile-rabbit-mq/`)

### 6.1 `rmq-secret.yaml`

```yaml
stringData:
  RABBITMQ_DEFAULT_PASS: ...
```

- The key name must be the variable the RabbitMQ image reads: `RABBITMQ_DEFAULT_PASS`.
- `{{ .Values.password | b64enc }}` is **Helm** syntax. Plain `kubectl apply` can't use it
  (see [mistake 13](#rabbitmq)).

### 6.2 `rmq-deployment.yaml`

| Field | Value | Why |
|---|---|---|
| `image` | `rabbitmq:4.4-management` | pinned, same as docker-compose. `-management` adds the web UI on 15672 |
| `env RABBITMQ_DEFAULT_USER` | `guest` | the app logs in as guest |
| `env RABBITMQ_DEFAULT_PASS` | from `rmq-secret` | |
| `resources` | req 100m / 256Mi, limit 500m / 512Mi | |
| `readinessProbe` / `livenessProbe` | `tcpSocket` on the named port | **not** `rabbitmq-diagnostics` (see [mistake 14](#rabbitmq)) |
| `livenessProbe.initialDelaySeconds` | `60` | RabbitMQ needs ~20s to boot. Don't kill it while starting |
| `securityContext` | uid/gid 999, `runAsNonRoot`, no privilege escalation, `seccompProfile: RuntimeDefault` | the `rabbitmq` user in the image |

About `guest`: plain RabbitMQ allows `guest` from localhost only. The **official Docker
image** ships a config that allows remote `guest` logins, which is why it works here
without an extra ConfigMap.

### 6.3 `rmq-service.yaml`

- Name **`rmq01`**, type `ClusterIP`, `selector: app: rmq01`.

### 6.4 RabbitMQ ports

| Port | Protocol | Used by |
|---|---|---|
| **5672** | AMQP | **applications** sending and receiving messages |
| 15672 | HTTP | the management **web UI** (needs the `-management` image) |

The app's messaging client speaks AMQP, so it must reach **5672**.

### 6.5 Testing

```bash
kubectl get pod -l app=rmq01                    # 1/1 Running, 0 restarts
kubectl logs deploy/rmq01 | grep "Server startup complete"
kubectl get endpoints rmq01
kubectl port-forward deploy/rmq01 15672:15672   # web UI at http://localhost:15672
```

---

## 7. App (Tomcat) (`k8s/vprofile-app/`)

### 7.1 Do I need `env:`? No.

This app does **not** read environment variables for its connections. The DB, memcached
and RabbitMQ hosts and passwords come from `application.properties`, which is **compiled
into the WAR** when the image is built. Kubernetes only has to provide Services whose
names match the hostnames in that file.

**Check what the image really contains.** The image `3booda24/vprofileapp` was not built
from this repo's `src/`. `docker/app/Dockerfile` runs `git clone` of
`hkhcoder/vprofile-project` (branch `docker`), which has different hostnames:

| | `src/main/resources/application.properties` (this repo) | WAR inside the image |
|---|---|---|
| DB | `db01:3306` | `vprodb:3306` |
| Cache | `mc01:11211` | `vprocache01:11211` |
| Queue | `rmq01:5672` | `vpromq01` (port `15672`, see open issues) |

To read the file inside a running pod:

```bash
kubectl exec deploy/vproapp -- cat /usr/local/tomcat/webapps/ROOT/WEB-INF/classes/application.properties
```

### 7.2 `vprofile-app-backend-aliases.yaml`: ExternalName Services

```yaml
kind: Service
metadata:
  name: vprodb
spec:
  type: ExternalName
  externalName: db01.default.svc.cluster.local
```

- An `ExternalName` Service is a **DNS CNAME**: `vprodb` → `db01.default.svc.cluster.local`.
- Three of them (`vprodb`, `vprocache01`, `vpromq01`) let the WAR's hostnames reach the
  real Services, without renaming `db01`, `mc01` and `rmq01`.
- No selector and no ports: it only works at the DNS level.
- Full DNS name format: `<service>.<namespace>.svc.cluster.local`.

### 7.3 `vprofile-app-deployment.yaml`

| Field | Value | Why |
|---|---|---|
| `replicas` | `2` | two Tomcat pods |
| `image` | `3booda24/vprofileapp` | ⚠️ no tag, so `:latest`. Pin a tag when you rebuild |
| `containerPort` | `8080`, named `vproapp-port` | Tomcat's port (not 80) |
| pod `seccompProfile` | `RuntimeDefault` | blocks dangerous/rare syscalls |
| `runAsUser` | **not set** | this image runs as root and its Tomcat dirs are root-owned (see [mistake 16](#app-tomcat)) |
| `allowPrivilegeEscalation: false`, `drop: [ALL]` | | same hardening as docker-compose |
| `resources` | req 100m / 512Mi, limit 1 CPU / 768Mi | JVM + Tomcat need far more than 100Mi. Small CPU request for a 2-CPU node |
| `startupProbe` | `tcpSocket`, 30 × 10s | up to 5 min for Tomcat to deploy the WAR before liveness can kill it |
| `livenessProbe` | `tcpSocket` every 10s | restart if Tomcat stops listening |
| `readinessProbe` | `httpGet /login` | `/login` is a real vprofile page, so "ready" means the app really works |

**startup vs liveness vs readiness:**

| Probe | Question | On failure |
|---|---|---|
| startupProbe | "Has it finished starting?" | keeps the other two probes off until it passes. Kills the container after `failureThreshold × periodSeconds` |
| livenessProbe | "Is it still alive?" | **restarts** the container |
| readinessProbe | "Can it take traffic now?" | removes the pod from the Service endpoints (no restart) |

### 7.4 `vprofile-app-service.yaml`

| Field | Value | Why |
|---|---|---|
| `type` | `LoadBalancer` | external access. Also opens a NodePort automatically |
| `port` → `targetPort` | `80` → `vproapp-port` (8080) | browse on port 80 |
| `sessionAffinity: ClientIP` (3h) | sticky sessions | Tomcat keeps the login session in **each pod's memory**. Without stickiness, request 2 can hit the other pod and you get logged out |

---

## 8. Opening the app in a browser

| Way | Command | URL |
|---|---|---|
| NodePort (simplest on Linux) | `kubectl get svc vproapp-service` → read the `80:3xxxx` port | `http://192.168.49.2:<NodePort>` |
| minikube service | `minikube service vproapp-service --url` (keep the terminal open) | the printed URL |
| port-forward | `kubectl port-forward svc/vproapp-service 8080:80` | `http://localhost:8080` |
| minikube tunnel | `minikube tunnel` in its own terminal | `http://<EXTERNAL-IP>` |

- `EXTERNAL-IP <pending>` is **normal on minikube**. Nothing hands out load balancer IPs
  until `minikube tunnel` is running.
- `192.168.49.2` is the **node IP** (`minikube ip`). The NodePort is opened on every node.
- The ClusterIP (for example `10.111.218.24`) normally works **only inside the cluster**.
  It worked in the browser only because `minikube tunnel` adds a route for the Service
  range `10.96.0.0/12`. Stop the tunnel and that URL stops working.

---

## 9. Mistakes I hit and how I fixed them

### Cluster

| # | Mistake / symptom | Cause | Fix / lesson |
|---|---|---|---|
| 1 | `minikube: command not found` | k8s was never installed | Install minikube, `minikube start`. **Check the cluster exists before applying.** I thought the Secret was created while no cluster was running. Always verify with `kubectl get ...` |

### MySQL

| # | Mistake / symptom | Cause | Fix / lesson |
|---|---|---|---|
| 2 | Secret had 2 keys: `MY_SQL_ROOT_USERNAME` + `MYSQL_ROOT_PASSWORD` | The image doesn't read `MY_SQL_ROOT_USERNAME`; root is always `root` | Remove unused keys. Every key needs a consumer. For an app user, the image supports `MYSQL_USER` / `MYSQL_PASSWORD` |
| 3 | Secret label `app: vprofile` | Copied the project name | Use the component label (`app: vprodb`). On **pods** labels really matter: Services select by them |
| 4 | Secret YAML committed to git | Not in `.gitignore` | Base64 is not encryption. Use `.gitignore`, sealed-secrets, or create from the CLI: `kubectl create secret generic ... --from-literal` |
| 5 | Planned a `Deployment` + separate PVC file for MySQL | | Databases use a **StatefulSet** + `volumeClaimTemplates` |
| 6 | Thought the ConfigMap would *run* the SQL | A ConfigMap only stores data | MySQL runs `/docker-entrypoint-initdb.d/*.sql`, **only on an empty data dir**. Mount the ConfigMap there |
| 7 | Seed SQL not re-run after redeploy | The PVC kept the old data | Delete the PVC (`mysql-data-vprodb-0`) to re-seed |
| 8 | App needed `MYSQL_DATABASE` | `db_backup.sql` has no `CREATE DATABASE` / `USE` | Set `MYSQL_DATABASE=accounts` |

### Memcached

| # | Mistake / symptom | Cause | Fix / lesson |
|---|---|---|---|
| 9 | Deployment rejected: env entry with empty `name:` + `configMapKeyRef` to `vpromc` / `DB_HOST` | Block copied from MySQL work; that ConfigMap doesn't exist | Memcached needs no env. Removed the whole `env:` block |
| 10 | `image: memcached` (no tag) | `:latest` can change at any time | Pin: `memcached:1.6-alpine` |
| 11 | No probes | | Without readiness the Service sends traffic too early; without liveness a hung process is never restarted. Added `tcpSocket` probes |
| 12 | Folder/file names `mamchaced`, `mamcahed-deplyment` | Typos | Optional: rename to `vprofile-memcached/`, `memcached-deployment.yaml` |

### RabbitMQ

| # | Mistake / symptom | Cause | Fix / lesson |
|---|---|---|---|
| 13 | Secret used `{{ .Values.password \| b64enc }}` | That's **Helm** template syntax | Plain `kubectl` needs real values. Use `stringData` with plain text |
| 14 | Pod `0/1 Ready`, restarted every few minutes | Exec probes ran `rabbitmq-diagnostics`, which boots a second Erlang VM. Under a 500m CPU limit it took ~25s, but the timeout was 10–15s | Switched to `tcpSocket` probes. **Lesson:** a probe must be cheap. Measure how long it takes (`time kubectl exec ...`) before setting `timeoutSeconds` |
| 15 | `/user/rabbit` page hangs, app logs `SocketTimeoutException` / `AmqpConnectException` | The WAR in the image has `rabbitmq.port=15672` (management UI), but apps must use AMQP **5672** | Still open, see [open issues](#10-open-issues--todo) |

### App (Tomcat)

| # | Mistake / symptom | Cause | Fix / lesson |
|---|---|---|---|
| 16 | `Unable to create the directory [/usr/local/tomcat/webapps/ROOT]` and `.../conf/Catalina/localhost` | `runAsUser: 1001` forced a user that doesn't own Tomcat's dirs. The `3booda24/vprofileapp` image is an older root build | Removed `runAsUser/runAsGroup/runAsNonRoot`. Add them back after rebuilding from `docker/app/Dockerfile` (which has `USER tomcat`, uid 1001). **Lesson:** `runAsUser` must match the owner of the files in the image |
| 17 | New pod stuck `Pending` | CPU request 250m × replicas + other pods > 2 CPUs on the node | Lowered the request to 100m. `kubectl describe pod` → `Insufficient cpu` |
| 18 | Memory limit was 100Mi | Template default | JVM + Tomcat would be OOMKilled. Raised to 512Mi / 768Mi |
| 19 | Probes on port 80 and a fake path | Template default | Tomcat listens on **8080**. Probe `/login`, a real page |
| 20 | Liveness killed Tomcat during startup | Tomcat is slow on a small node | Added a `startupProbe` (up to 5 min) |
| 21 | App couldn't find `db01`/`mc01`/`rmq01` | The WAR uses `vprodb`/`vprocache01`/`vpromq01`, not the repo's `src/` hostnames | Added the 3 `ExternalName` aliases. **Lesson:** check the config *inside the image*, not the one in your repo |
| 22 | `EXTERNAL-IP <pending>` | Normal on minikube | Use the NodePort, `minikube service`, or `minikube tunnel` |

### Working with a trainer

- Go **one step at a time** (Secret → ConfigMap → Service → StatefulSet) and verify each
  step in the cluster before the next one.
- Deleting from the cluster (`kubectl delete`) **doesn't touch** the YAML files on disk.

---

## 10. Open issues / TODO

1. **RabbitMQ port (blocking `/user/rabbit`).**
   The WAR has `rabbitmq.port=15672`. Right now `rmq-deployment.yaml` and
   `rmq-service.yaml` (uncommitted changes) were switched to 15672 to match. That
   connects the app to the **management web UI**, not to AMQP, so messaging still can't
   work, and the readiness/liveness probes now check the UI port instead of AMQP.
   Proper fixes:
   - **Recommended:** rebuild and push the app image with `rabbitmq.port=5672`, then put
     the Deployment and Service back on 5672 (`name: amqp`). Optionally expose 15672
     as a second, separate port named `management`.
   - Or override `application.properties` with a ConfigMap mounted via `subPath` over
     the WAR's copy (two copies of the settings to keep in sync).
2. **Secrets in git.** `mysql-secret.yaml` and `rmq-secret.yaml` are committed. Add them
   to `.gitignore` (or commit only a `*.example.yaml`) and change the passwords.
3. **App connects as MySQL `root`.** Create an app user (`MYSQL_USER`/`MYSQL_PASSWORD`)
   with access to `accounts` only.
4. **App image has no tag and runs as root.** Rebuild from `docker/app/Dockerfile`, push
   with a version tag, then add back `runAsNonRoot: true`, `runAsUser: 1001`,
   `runAsGroup: 1001`.
5. **No Nginx (`vproweb`) yet.** Docker Compose has it. In k8s an **Ingress** usually
   takes this role (`minikube addons enable ingress`).
6. **Stale comment** in `mysql-service.yaml`: it says the app uses `db01`. The image
   actually uses `vprodb` → `db01` via the alias.
7. **Typo** in a comment in `mysql-statefulset.yaml`: `cdb_bakup.sql` → `db_backup.sql`.
8. Consider a dedicated namespace (`vprofile`) instead of `default`. Update the
   `externalName` values if you do.

---

## 11. Command cheat sheet

```bash
# What's running
kubectl get all
kubectl get pod -o wide
kubectl get pod,svc,pvc,cm,secret --show-labels

# Debug a pod
kubectl describe pod <pod>              # Events at the bottom: Pending, probe failures, OOMKilled
kubectl logs <pod>                      # current logs
kubectl logs <pod> --previous           # logs of the crashed container before restart
kubectl exec -it <pod> -- bash          # shell inside

# Does the Service find its pods?
kubectl get endpoints <svc>             # <none> = selector mismatch or pod not Ready

# DNS test from a throwaway pod
kubectl run dns-test --rm -it --image=busybox:1.36 --restart=Never -- nslookup db01

# Validate YAML before applying
kubectl apply --dry-run=server -f <file-or-dir>

# Rollouts
kubectl rollout status deploy/vproapp
kubectl rollout restart deploy/vproapp

# Read a Secret value
kubectl get secret mysql-secret -o jsonpath='{.data.MYSQL_ROOT_PASSWORD}' | base64 -d

# Clean up (PVC = database data!)
kubectl delete -f vprofile-app/ -f vprofile-rabbit-mq/ -f vprofile-mamchaced/ -f vprofile-mysql/
kubectl delete pvc mysql-data-vprodb-0
```
