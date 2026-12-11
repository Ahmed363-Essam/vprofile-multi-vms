# RabbitMQ Helm chart (vprofile)

RabbitMQ is the **message broker** for the vprofile app. Applications send messages to a
queue and other applications read them later, so the two sides don't have to be online at
the same time.

```
vproapp (Tomcat) ──► vpromq01 (alias) ──► rmq01 (Service :5672 / :15672) ──► rmq01 (Deployment) ──► rabbitmq pod
```

The app's WAR looks for RabbitMQ at `vpromq01`. The `vproapp` chart creates that alias,
pointing at `rmq01`. So the Service name **must stay `rmq01`**.

| Port | Name | Protocol | Used by |
|---|---|---|---|
| **5672** | `amqp` | AMQP | applications sending and receiving messages |
| 15672 | `management` | HTTP | the web UI and HTTP API (`-management` image) |

> ⚠️ The current app WAR has `rabbitmq.port=15672` (the web UI), not 5672. Both ports are
> exposed so the app connects today, but real messaging needs the WAR rebuilt with 5672.
> See [known issues](#7-known-issues--todo).

---

## 1. What the chart creates

| Kind | Name | Template | Notes |
|---|---|---|---|
| Deployment | `rmq01` | `templates/deployment.yaml` | 1 pod running `rabbitmq:4.4-management` |
| Service | `rmq01` | `templates/service.yaml` | `ClusterIP`, ports 5672 + 15672, inside the cluster only |
| Secret | `rmq-secret` | `templates/secret.yaml` | username + password. **Skipped** when `auth.existingSecret` is set |
| ServiceAccount | `rabbitmq` | `templates/serviceaccount.yaml` | no API token mounted (`automount: false`) |
| Pod (test hook) | `rabbitmq-test-connection` | `templates/tests/test-connection.yaml` | runs only with `helm test` |

```
helm/rabbitmq/
├── Chart.yaml
├── values.yaml
├── .helmignore
└── templates/
    ├── _helpers.tpl          labels, fullname, serviceAccountName, secretName
    ├── deployment.yaml
    ├── service.yaml
    ├── secret.yaml
    ├── serviceaccount.yaml
    ├── NOTES.txt             printed after install
    └── tests/test-connection.yaml
```

Environment values: [`envs/dev/rabbitmq-values.yaml`](../../envs/dev/rabbitmq-values.yaml).

---

## 2. Run it

All commands are run from the **project root**.

```bash
# 1. Check the chart, then check the rendered YAML against the cluster
helm lint helm/rabbitmq -f envs/dev/rabbitmq-values.yaml
helm template rabbitmq helm/rabbitmq -f envs/dev/rabbitmq-values.yaml | kubectl apply --dry-run=server -f -

# 2. Install (or upgrade, if it already exists)
helm upgrade --install rabbitmq helm/rabbitmq -f envs/dev/rabbitmq-values.yaml --wait --timeout 5m

# 3. Check it
helm list
kubectl get pod,svc,secret -l app.kubernetes.io/instance=rabbitmq
```

Expected:

```
pod/rmq01-xxxxxxxxxx-xxxxx   1/1   Running   0   ...
service/rmq01   ClusterIP   10.x.x.x   <none>   5672/TCP,15672/TCP
secret/rmq-secret   Opaque   2
```

Remove it:

```bash
helm uninstall rabbitmq
```

---

## 3. How to test it

Run the tests in this order. Each one checks one more layer.

### Test 1: Helm's built-in test (both ports)

```bash
helm test rabbitmq --logs
```

Expected:

```
Phase:          Succeeded
AMQP 5672 OK
management 15672 OK
```

It starts a busybox pod that runs `nc -z rmq01 5672` (AMQP) and `wget http://rmq01:15672/`
(management). The pod is deleted when it succeeds.

### Test 2: the broker is healthy

```bash
kubectl logs deploy/rmq01 | grep "Server startup complete"
kubectl exec deploy/rmq01 -- rabbitmq-diagnostics -q ping                # Ping succeeded
kubectl exec deploy/rmq01 -- rabbitmq-diagnostics -q status | head -20
kubectl get endpoints rmq01                                              # <pod-ip>:5672,<pod-ip>:15672, not <none>
```

### Test 3: the Secret reaches the container

```bash
# what the Secret holds
kubectl get secret rmq-secret -o jsonpath='{.data.RABBITMQ_DEFAULT_USER}' | base64 -d; echo
kubectl get secret rmq-secret -o jsonpath='{.data.RABBITMQ_DEFAULT_PASS}' | base64 -d; echo

# what the container got
kubectl exec deploy/rmq01 -- sh -c 'echo $RABBITMQ_DEFAULT_USER'
```

### Test 4: log in with the password (web UI / HTTP API)

```bash
kubectl port-forward svc/rmq01 15672:15672        # keep this terminal open
```

In a second terminal:

```bash
curl -s -o /dev/null -w "%{http_code}\n" -u guest:guest      http://localhost:15672/api/whoami   # 200 = correct password
curl -s -o /dev/null -w "%{http_code}\n" -u guest:wrongpass  http://localhost:15672/api/whoami   # 401 = rejected
```

Or open **http://localhost:15672** in the browser and log in with `guest` / `guest`.

### Test 5: send and receive a real message

This proves AMQP works end to end, through the HTTP API: create a queue, publish, read it back.

```bash
# with the port-forward from test 4 still running
U=guest:guest; API=http://localhost:15672/api

curl -s -u $U -X PUT  $API/queues/%2F/test-q -H 'content-type: application/json' -d '{"durable":true}'
curl -s -u $U -X POST $API/exchanges/%2F/amq.default/publish -H 'content-type: application/json' \
  -d '{"properties":{},"routing_key":"test-q","payload":"hello vprofile","payload_encoding":"string"}'
# expect: {"routed":true}

curl -s -u $U -X POST $API/queues/%2F/test-q/get -H 'content-type: application/json' \
  -d '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}'
# expect: ... "payload":"hello vprofile" ...

curl -s -u $U -X DELETE $API/queues/%2F/test-q       # clean up
```

`%2F` is `/` URL-encoded: the default virtual host. The queue must be `"durable":true`:
RabbitMQ 4.x rejects non-durable shared queues (`transient_nonexcl_queues is deprecated`).

### Test 6: a password change really takes effect

```bash
helm upgrade rabbitmq helm/rabbitmq -f envs/dev/rabbitmq-values.yaml --set auth.password=Tmp-Pass-123 --wait
kubectl get pod -l app.kubernetes.io/instance=rabbitmq       # new pod (AGE reset): the checksum restarted it
# repeat test 4: guest:guest → 401, guest:Tmp-Pass-123 → 200

helm upgrade rabbitmq helm/rabbitmq -f envs/dev/rabbitmq-values.yaml --wait     # back to dev values
```

Restart the port-forward after each upgrade: it is tied to the old pod.

### Test 7: the app can reach it (after the vproapp chart is installed)

```bash
kubectl exec deploy/vproapp -- getent hosts vpromq01     # → rmq01.default.svc.cluster.local
```

Then open the app's `/user/rabbit` page (see [known issues](#7-known-issues--todo) about the port).

---

## 4. Values

| Key | Default | Used for |
|---|---|---|
| `name` | `rmq01` | Deployment **and** Service name. Service name = DNS hostname, keep `rmq01` |
| `containerName` | `rabbitmq` | container name inside the pod |
| `replicaCount` | `1` | keep 1: extra pods would be separate brokers, not a cluster |
| `strategy.type` | `Recreate` | stop the old broker before starting the new one |
| `image.repository` / `image.tag` | `rabbitmq` / `4.4-management` | pinned; `-management` adds the web UI |
| `auth.username` | `guest` | → Secret key `RABBITMQ_DEFAULT_USER` |
| `auth.password` | `""` (**required**) | → Secret key `RABBITMQ_DEFAULT_PASS` |
| `auth.existingSecret` | `""` | use your own Secret instead; the chart then creates none |
| `auth.secretName` | `rmq-secret` | name of the Secret the chart creates |
| `serviceAccount.automount` | `false` | RabbitMQ never calls the Kubernetes API, so no token |
| `podSecurityContext` | uid/gid/fsGroup `999`, `runAsNonRoot`, seccomp `RuntimeDefault` | the image's `rabbitmq` user |
| `securityContext` | no privilege escalation, `drop: [ALL]` | container hardening |
| `service.type` | `ClusterIP` | internal only |
| `service.amqpPort` / `service.managementPort` | `5672` / `15672` | Service ports |
| `resources` | req 100m / 256Mi, limit 500m / 512Mi | |
| `startupProbe` | TCP `amqp`, 30 × 10s | up to 5 min to boot before the other probes start |
| `livenessProbe` | TCP `amqp`, every 20s | restart if RabbitMQ hangs |
| `readinessProbe` | TCP `amqp`, every 10s | the Service sends traffic only when AMQP is open |
| `podAnnotations`, `podLabels`, `imagePullSecrets`, `volumes`, `volumeMounts`, `nodeSelector`, `tolerations`, `affinity` | empty | optional, rendered only when set |

Priority, lowest to highest: `values.yaml` → `-f envs/dev/rabbitmq-values.yaml` → `--set`.

---

## 5. Secrets: how the password flows

```
values (auth.password)  ──►  Secret rmq-secret  ──►  env RABBITMQ_DEFAULT_PASS  ──►  RabbitMQ (first boot)
```

- **The password is required.** With no `auth.password` and no `auth.existingSecret`, the
  install stops with `auth.password is required`. Nothing is installed with a blank password.
- **`stringData`** in `secret.yaml` takes plain text; Kubernetes base64-encodes it.
  base64 is **encoding, not encryption**. Anyone who can read Secrets can read it.
- **Don't commit real passwords.** `guest/guest` in `envs/dev` exists only because the app
  WAR has it baked in. For other environments:

  ```bash
  # a) pass it at install time
  helm upgrade --install rabbitmq helm/rabbitmq -f envs/prod/rabbitmq-values.yaml --set auth.password="$RMQ_PASS"

  # b) or create the Secret yourself and point the chart at it
  kubectl create secret generic rmq-auth \
    --from-literal=RABBITMQ_DEFAULT_USER=vprofile --from-literal=RABBITMQ_DEFAULT_PASS="$RMQ_PASS"
  helm upgrade --install rabbitmq helm/rabbitmq --set auth.existingSecret=rmq-auth
  ```

- **Which Secret is used** is decided once, in `_helpers.tpl`:

  ```yaml
  {{- define "rabbitmq.secretName" -}}
  {{- default .Values.auth.secretName .Values.auth.existingSecret -}}
  {{- end }}
  ```

  `default A B` = B if it's set, otherwise A. The Deployment calls
  `{{ include "rabbitmq.secretName" . }}` for both env vars, so they always point at the
  same Secret.
- **`checksum/secret` annotation** on the pod: a hash of `secret.yaml`. When the password
  changes, the hash changes, so the pod template changes and Kubernetes restarts the pod.
  Without it, the old pod would keep the old password.
- `RABBITMQ_DEFAULT_USER/PASS` are applied **on first boot only**. That works here because
  there's no persistent volume, so every new pod is a first boot. If you add a volume for
  `/var/lib/rabbitmq`, change passwords with `rabbitmqctl change_password` instead.

---

## 6. Troubleshooting

| Symptom | Check | Likely cause |
|---|---|---|
| `nil pointer evaluating ... httpRoute.enabled` | `NOTES.txt` | template uses a value that isn't in `values.yaml` |
| `auth.password is required` | your `-f` file | no password and no `existingSecret` |
| Pod `CreateContainerConfigError` | `kubectl describe pod -l app.kubernetes.io/instance=rabbitmq` | the Secret in `existingSecret` doesn't exist or lacks a key |
| Pod `0/1`, restarts during boot | `kubectl describe pod ...` → probe failures | boot slower than probes; raise `startupProbe.failureThreshold` |
| `OOMKilled` | `kubectl describe pod ...` | memory limit too low; RabbitMQ needs ≥ 256Mi |
| `401` on login | test 3 | wrong password, or the pod wasn't restarted after a change |
| Install failed, `helm list` is empty | `helm list --failed`, `helm history rabbitmq` | failed releases are hidden; `helm uninstall rabbitmq`, fix, install again |
| `helm test` fails | `kubectl logs rabbitmq-test-connection` | Service name or ports don't match |
| App `/user/rabbit` hangs | app logs: `AmqpConnectException` | WAR uses port 15672, see below |

Useful:

```bash
helm get values rabbitmq        # values used by the running release
helm get manifest rabbitmq      # YAML actually applied
helm history rabbitmq           # revisions; helm rollback rabbitmq <rev>
kubectl logs deploy/rmq01
```

---

## 7. Known issues / TODO

1. **App uses the wrong port.** The WAR in `3booda24/vprofileapp` has
   `rabbitmq.port=15672` (HTTP management), but AMQP clients must use **5672**. Rebuild the
   image with `rabbitmq.port=5672`. The chart already exposes 5672, so no chart change is
   needed.
2. **No persistence.** Queued messages are lost when the pod restarts. Fine for dev. For
   real use, move to a StatefulSet with a PVC for `/var/lib/rabbitmq`: RabbitMQ stores data
   under its node name (from the hostname), which changes with every Deployment pod.
3. **Single node.** No clustering or high availability. For production, consider the
   RabbitMQ Cluster Operator.
4. **`guest` user.** Plain RabbitMQ allows `guest` from localhost only; the official Docker
   image lifts that limit. In production, use a dedicated user and remove `guest`.
