# MySQL Helm chart (vprofile)

MySQL is the **database** for the vprofile app. It stores users and roles in the
`accounts` database. Unlike memcached and RabbitMQ, its data must survive restarts, so it
runs as a **StatefulSet with a persistent volume (PVC)**.

```
vproapp (Tomcat) ──► vprodb (alias) ──► db01 (headless Service :3306) ──► vprodb-0 (StatefulSet pod) ──► PVC mysql-data-vprodb-0
```

The app's WAR looks for MySQL at `vprodb:3306`. The `vproapp` chart creates that alias,
pointing at `db01`. So the Service name **must stay `db01`**.

---

## 1. What the chart creates

| Kind | Name | Template | Notes |
|---|---|---|---|
| StatefulSet | `vprodb` | `templates/statefulset.yaml` | 1 pod, `vprodb-0`, running `mysql:8.0.33` |
| Service | `db01` | `templates/service.yaml` | **headless** (`clusterIP: None`), port 3306 |
| Secret | `mysql-secret` | `templates/secret.yaml` | root password. **Skipped** when `auth.existingSecret` is set |
| ConfigMap | `mysql-initdb` | `templates/configmap.yaml` | seed SQL from `files/db_backup.sql` |
| PVC | `mysql-data-vprodb-0` | `volumeClaimTemplates` in the StatefulSet | 2Gi, **not deleted by `helm uninstall`** |
| ServiceAccount | `mysql` | `templates/serviceaccount.yaml` | no API token mounted (`automount: false`) |
| Pod (test hook) | `mysql-test-connection` | `templates/tests/test-connection.yaml` | runs only with `helm test` |

```
helm/mysql/
├── Chart.yaml
├── values.yaml
├── .helmignore
├── files/
│   └── db_backup.sql         seed data (tables role, user, user_role)
└── templates/
    ├── _helpers.tpl          labels, fullname, serviceAccountName, secretName
    ├── statefulset.yaml
    ├── service.yaml
    ├── secret.yaml
    ├── configmap.yaml
    ├── serviceaccount.yaml
    ├── NOTES.txt             printed after install
    └── tests/test-connection.yaml
```

Environment values: [`envs/dev/mysql-values.yaml`](../../envs/dev/mysql-values.yaml).

### Why a StatefulSet and not a Deployment

| | Deployment | StatefulSet |
|---|---|---|
| Pod name | random (`vprodb-7f9c...`) | stable (`vprodb-0`) |
| Storage | shared, or none | **its own PVC**, re-attached after every restart |
| DNS | through the Service only | stable per-pod DNS through a headless Service |
| Use for | stateless apps (memcached, Tomcat) | **databases** |

### Why the Service is headless

`clusterIP: None` means DNS returns the **pod IP** directly, with no virtual IP in front.
A StatefulSet needs one: `spec.serviceName: db01` must name a headless Service.

---

## 2. Run it

All commands are run from the **project root**.

```bash
# 1. Check the chart, then check the rendered YAML against the cluster
helm lint helm/mysql -f envs/dev/mysql-values.yaml
helm template mysql helm/mysql -f envs/dev/mysql-values.yaml | kubectl apply --dry-run=server -f -

# 2. Install (or upgrade). The first boot imports the seed SQL, so give it time.
helm upgrade --install mysql helm/mysql -f envs/dev/mysql-values.yaml --wait --timeout 10m

# 3. Check it
helm list
kubectl get pod,svc,pvc,secret,cm -l app.kubernetes.io/instance=mysql
```

Expected:

```
pod/vprodb-0   1/1   Running   0   ...
service/db01   ClusterIP   None   <none>   3306/TCP
persistentvolumeclaim/mysql-data-vprodb-0   Bound   ...   2Gi   RWO   standard
```

Remove it:

```bash
helm uninstall mysql                    # removes everything EXCEPT the PVC (your data)
kubectl delete pvc mysql-data-vprodb-0  # only if you want to delete all data too
```

---

## 3. How to test it

Run the tests in this order. Each one checks one more layer.

### Test 1: Helm's built-in test (login through the Service)

```bash
helm test mysql --logs
```

Expected:

```
Phase:          Succeeded
users in accounts: 10
```

It starts a `mysql:8.0.33` pod that logs in to `db01:3306` as root, using the password from
the Secret, and counts the rows in `accounts.user`. The pod is deleted when it succeeds.

### Test 2: the seed SQL ran (first boot only)

```bash
kubectl logs vprodb-0 | grep db_backup
# expect: running /docker-entrypoint-initdb.d/db_backup.sql
```

No output is **normal** when the PVC already had data: the seed only runs on an empty disk
(see [section 6](#6-persistence-and-the-seed-sql)).

### Test 3: look inside the database

```bash
kubectl exec -it vprodb-0 -- bash
  mysql -uroot -p"$MYSQL_ROOT_PASSWORD"
  SHOW DATABASES;                 -- accounts is there
  USE accounts;
  SHOW TABLES;                    -- role, user, user_role
  SELECT id, username FROM user;
  exit
exit
```

Or as one command:

```bash
kubectl exec vprodb-0 -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -e "SHOW TABLES FROM accounts; SELECT COUNT(*) FROM accounts.user"'
```

### Test 4: the Secret reaches the container

```bash
kubectl get secret mysql-secret -o jsonpath='{.data.MYSQL_ROOT_PASSWORD}' | base64 -d; echo
kubectl exec vprodb-0 -- sh -c 'echo $MYSQL_DATABASE'          # accounts
```

### Test 5: DNS and the Service

```bash
kubectl get endpoints db01                                     # <pod-ip>:3306, not <none>
kubectl run dns-test --rm -it --image=busybox:1.36 --restart=Never -- nslookup db01
# expect the pod IP (headless), not a 10.96.x.x ClusterIP
```

### Test 6: data survives a restart

```bash
kubectl exec vprodb-0 -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot accounts -e "CREATE TABLE persist_test (id INT); INSERT INTO persist_test VALUES (42);"'
kubectl delete pod vprodb-0                                    # the StatefulSet recreates it
kubectl wait --for=condition=Ready pod/vprodb-0 --timeout=5m
kubectl exec vprodb-0 -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot accounts -e "SELECT * FROM persist_test; DROP TABLE persist_test;"'
# expect: 42  (same PVC re-attached)
```

### Test 7: the app can reach it (after the vproapp chart is installed)

```bash
kubectl exec deploy/vproapp -- getent hosts vprodb          # → db01.default.svc.cluster.local
```

Then log in to the app as `admin_vp` / `admin_vp`: the login reads `accounts.user`.

---

## 4. Values

| Key | Default | Used for |
|---|---|---|
| `name` | `vprodb` | StatefulSet name → pod `vprodb-0`, PVC `mysql-data-vprodb-0` |
| `image.repository` / `image.tag` | `mysql` / `8.0.33` | pinned, same as `docker/db/Dockerfile` |
| `service.name` | `db01` | headless Service = DNS hostname. Keep `db01` |
| `service.mysqlPort` / `service.portName` | `3306` / `mysql` | Service port and the named containerPort |
| `auth.rootPassword` | `""` (**required**) | → Secret key `MYSQL_ROOT_PASSWORD`. Must match the WAR's `jdbc.password` |
| `auth.existingSecret` | `""` | use your own Secret instead; the chart then creates none |
| `auth.secretName` | `mysql-secret` | name of the Secret the chart creates |
| `auth.database` | `accounts` | `MYSQL_DATABASE`, created on first boot (the SQL has no `CREATE DATABASE`) |
| `initdb.enabled` | `true` | mount the seed SQL at `/docker-entrypoint-initdb.d` |
| `initdb.configMapName` | `mysql-initdb` | ConfigMap holding `files/db_backup.sql` |
| `persistence.size` | `2Gi` | PVC size |
| `persistence.accessModes` | `[ReadWriteOnce]` | one node at a time |
| `persistence.storageClass` | `""` | `""` = cluster default (minikube: `standard`) |
| `serviceAccount.automount` | `false` | MySQL never calls the Kubernetes API, so no token |
| `podSecurityContext` | uid/gid/fsGroup `999`, `runAsNonRoot`, seccomp `RuntimeDefault` | the image's `mysql` user; `fsGroup` makes the PVC writable |
| `securityContext` | no privilege escalation, `drop: [ALL]` | container hardening |
| `resources` | req 250m / 512Mi, limit 1 CPU / 1Gi | MySQL 8 needs ~400Mi just to start |
| `startupProbe` | `mysqladmin ping`, 30 × 10s | up to 5 min for first boot + SQL import |
| `readinessProbe` | `mysql -e 'SELECT 1'`, every 10s | traffic only when MySQL answers real queries |
| `livenessProbe` | `mysqladmin ping`, every 20s | restart if MySQL hangs |
| `podAnnotations`, `podLabels`, `imagePullSecrets`, `nodeSelector`, `tolerations`, `affinity` | empty | optional, rendered only when set |

The probes use `sh -c` so `$MYSQL_ROOT_PASSWORD` is expanded inside the container, and
`MYSQL_PWD=...` instead of `-p...` so MySQL doesn't log *"Using a password on the command
line interface can be insecure"* on every probe.

Priority, lowest to highest: `values.yaml` → `-f envs/dev/mysql-values.yaml` → `--set`.

---

## 5. Secrets: how the password flows

```
values (auth.rootPassword) ──► Secret mysql-secret ──► env MYSQL_ROOT_PASSWORD ──► MySQL (FIRST boot only)
```

- **The password is required.** With no `auth.rootPassword` and no `auth.existingSecret`,
  the install stops with `auth.rootPassword is required`.
- **base64 is encoding, not encryption.** Anyone who can read Secrets can read it.
- **Don't commit real passwords.** `vprodbpass` in `envs/dev` exists only because the app
  WAR has it baked in. For other environments:

  ```bash
  # a) pass it at install time
  helm upgrade --install mysql helm/mysql -f envs/prod/mysql-values.yaml --set auth.rootPassword="$DB_PASS"

  # b) or create the Secret yourself and point the chart at it
  kubectl create secret generic mysql-auth --from-literal=MYSQL_ROOT_PASSWORD="$DB_PASS"
  helm upgrade --install mysql helm/mysql --set auth.existingSecret=mysql-auth
  ```

- **Which Secret is used** is decided once, in `_helpers.tpl` (`mysql.secretName`):
  `existingSecret` if set, otherwise `secretName`. Both `secret.yaml` and the StatefulSet call
  `{{ include "mysql.secretName" . }}`, so they always agree.

### Changing the root password (read this first!)

MySQL reads `MYSQL_ROOT_PASSWORD` **only on first boot**. On an existing PVC, changing the
Secret does **not** change the password inside MySQL. If the pod restarts with the new
password, the probes log in with it, get *Access denied*, and Kubernetes restarts the pod
again and again.

That's why this chart has **no** `checksum/secret` auto-restart (unlike RabbitMQ). Change
the password in this order:

```bash
# 1. change it inside MySQL, using the OLD password
kubectl exec vprodb-0 -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -e "
  ALTER USER '\''root'\''@'\''%'\'' IDENTIFIED BY '\''NEW_PASS'\'';
  ALTER USER '\''root'\''@'\''localhost'\'' IDENTIFIED BY '\''NEW_PASS'\'';"'

# 2. update the Secret (values / --set), then restart so the probes use it
helm upgrade mysql helm/mysql -f envs/dev/mysql-values.yaml --set auth.rootPassword=NEW_PASS
kubectl rollout restart statefulset vprodb
```

Remember the app WAR has the password baked in: changing it breaks the app until the
image is rebuilt.

---

## 6. Persistence and the seed SQL

- The PVC `mysql-data-vprodb-0` is created from `volumeClaimTemplates` and **outlives the
  release**: `helm uninstall` leaves it, and a new install re-attaches it with all the data.
- `files/db_backup.sql` is loaded with `.Files.Get` into the ConfigMap and mounted at
  `/docker-entrypoint-initdb.d`. The MySQL image runs every `.sql` file there **only when
  `/var/lib/mysql` is empty**.
- So, editing `db_backup.sql` and upgrading does **not** change an existing database. To
  re-seed from scratch (⚠️ **deletes all data**):

  ```bash
  helm uninstall mysql
  kubectl delete pvc mysql-data-vprodb-0
  helm upgrade --install mysql helm/mysql -f envs/dev/mysql-values.yaml --wait --timeout 10m
  ```

- For changes to an existing DB (migrations), run SQL against it instead, for example with a
  Kubernetes `Job` or `kubectl exec ... mysql < file.sql`.

---

## 7. Troubleshooting

| Symptom | Check | Likely cause |
|---|---|---|
| `nil pointer evaluating ... .create` / `.httpRoute` / `.autoscaling` | the template named in the error | template uses a value that isn't in `values.yaml` |
| `auth.rootPassword is required` | your `-f` file | no password and no `existingSecret` |
| Pod `Pending` | `kubectl describe pod vprodb-0`, `kubectl get pvc` | PVC not bound (no default StorageClass), or `Insufficient cpu` |
| Pod `CreateContainerConfigError` | `kubectl describe pod vprodb-0` | the Secret in `existingSecret` is missing or lacks `MYSQL_ROOT_PASSWORD` |
| Pod restarts, probes say `Access denied` | `kubectl describe pod vprodb-0` | Secret password ≠ password stored in the PVC. See [changing the password](#changing-the-root-password-read-this-first) |
| `OOMKilled` | `kubectl describe pod vprodb-0` | memory limit too low; MySQL 8 needs ≥ 512Mi |
| Seed didn't run / old data | `kubectl logs vprodb-0 \| grep db_backup` | the PVC already had data. Re-seed (section 6) |
| `kubectl get endpoints db01` → `<none>` | `kubectl get pod --show-labels` | selector mismatch, or the pod isn't Ready |
| Install failed, `helm list` is empty | `helm list --failed`, `helm history mysql` | failed releases are hidden; `helm uninstall mysql`, fix, install again |
| App login fails | app logs: `Communications link failure` / `Access denied` | `vprodb` alias missing, or the password ≠ WAR's `jdbc.password` |

Useful:

```bash
helm get values mysql            # values used by the running release
helm get manifest mysql          # YAML actually applied
helm history mysql               # revisions; helm rollback mysql <rev>
kubectl logs vprodb-0
kubectl logs vprodb-0 --previous # logs from before the last crash
```

---

## 8. Known issues / TODO

1. **Delete `templates/deployment.yaml`.** It's the `helm create` scaffold: a second MySQL
   Deployment with no disk and no password, and it uses a missing `autoscaling` value, so
   the chart doesn't render while it's there.
   ```bash
   rm helm/mysql/templates/deployment.yaml
   ```
2. **The app connects as `root`.** Create an app user with access to `accounts` only
   (`MYSQL_USER` / `MYSQL_PASSWORD` on first boot), then rebuild the WAR to use it.
3. **Secrets in git.** `envs/dev/mysql-values.yaml` holds a password. Fine for dev; use
   `--set` or `existingSecret` elsewhere.
4. **No backups.** The PVC is the only copy. Add a CronJob running `mysqldump` to another
   volume or object storage.
5. **Single instance.** No replication or failover. For production, consider a MySQL
   operator or a managed database.
