# Memcached Helm chart (vprofile)

Memcached is the **cache** for the vprofile app. The app stores data it reads from MySQL
in memcached, so the next read is faster. It runs in RAM only: if the pod restarts the
cache is empty, and the app simply refills it from MySQL. That's why there is **no
volume, no Secret and no ConfigMap** in this chart.

```
vproapp (Tomcat) ──► vprocache01 (alias) ──► mc01 (Service :11211) ──► vpromc (Deployment) ──► memcached pod
```

The app's WAR looks for memcached at `vprocache01:11211`. The `vproapp` chart creates
that alias, pointing at `mc01`. So the Service name **must stay `mc01`**.

---

## 1. What the chart creates

| Kind | Name | Template | Notes |
|---|---|---|---|
| Deployment | `vpromc` | `templates/deployment.yaml` | 1 pod running `memcached:1.6-alpine -m 64` |
| Service | `mc01` | `templates/service.yaml` | `ClusterIP`, port 11211, reachable inside the cluster only |
| Pod (test hook) | `memcached-test-connection` | `templates/tests/test-connection.yaml` | runs only with `helm test` (see [known issues](#6-known-issues--todo)) |

```
helm/memcached/
├── Chart.yaml               chart name, version, appVersion
├── values.yaml              default values
├── .helmignore              files left out when packaging
└── templates/
    ├── _helpers.tpl         label helpers (memcached.labels, memcached.selectorLabels, ...)
    ├── deployment.yaml
    ├── service.yaml
    ├── NOTES.txt            printed after install
    └── tests/test-connection.yaml
```

Environment values: [`envs/dev/memcached-values.yaml`](../../envs/dev/memcached-values.yaml).

---

## 2. Run it

All commands are run from the **project root**.

```bash
# 1. Check the rendered YAML against the cluster (catches errors helm lint misses)
helm lint helm/memcached -f envs/dev/memcached-values.yaml
helm template memcached helm/memcached -f envs/dev/memcached-values.yaml | kubectl apply --dry-run=server -f -

# 2. Install (or upgrade, if it already exists)
helm upgrade --install memcached helm/memcached -f envs/dev/memcached-values.yaml --wait

# 3. Check it
helm list
kubectl get pod,svc -l app.kubernetes.io/instance=memcached
kubectl get endpoints mc01          # must show <pod-ip>:11211, not <none>

# 4. Test that memcached answers
kubectl run mc-test --rm -it --image=busybox:1.36 --restart=Never -- \
  sh -c 'echo stats | nc -w 2 mc01 11211 | head -5'
```

In `helm upgrade --install memcached helm/memcached -f ... --wait`:

| Part | Meaning |
|---|---|
| `memcached` | the **release** name (what `helm list` shows) |
| `helm/memcached` | the **chart** folder |
| `-f envs/dev/memcached-values.yaml` | the environment values, they override `values.yaml` |
| `--wait` | don't return until the pod is Ready (readiness probe passed) |

Expected test output:

```
STAT pid 1
STAT uptime 675
STAT time 1796995902
STAT version 1.6.46
STAT libevent 2.1.13-stable
```

The warning `couldn't attach to pod/mc-test ... CONTAINER_EXITED` is harmless: the command
finished before kubectl could attach, so it showed the logs instead.

Remove it:

```bash
helm uninstall memcached
```

---

## 3. Values

| Key | Default | Used for |
|---|---|---|
| `name` | `vpromc` | Deployment name |
| `containerName` | `memcached` | container name inside the pod |
| `replicaCount` | `1` | number of pods |
| `image.repository` / `image.tag` | `memcached` / `1.6-alpine` | pinned image, never `:latest` |
| `image.pullPolicy` | `IfNotPresent` | pull only if the node doesn't have it |
| `cacheSizeMB` | `64` | passed as `memcached -m 64`. **Keep it below the memory limit** |
| `service.name` | `mc01` | Service name = DNS hostname. Must stay `mc01` |
| `service.type` | `ClusterIP` | internal only, the app is the only client |
| `service.port` | `11211` | Service port **and** containerPort |
| `service.portName` | `memcached` | port name, used by `targetPort` and the probes |
| `resources` | 100m / 100Mi (request = limit) | small and predictable |
| `readinessProbe` | TCP on `memcached`, every 10s | the Service sends traffic only once the port is open |
| `livenessProbe` | TCP on `memcached`, after 15s, every 20s | restart the container if memcached hangs |
| `podAnnotations` | not set | optional pod annotations |
| `podSecurityContext` | `{}` | pod-level security settings |
| `imagePullSecrets`, `volumes`, `volumeMounts`, `nodeSelector`, `tolerations`, `affinity` | empty | optional, rendered only when set |

Defined in `values.yaml` but **not used by any template yet**: `strategy`,
`securityContext`, `restartPolicy`. Changing them has no effect until a template
reads them.

### Changing a value

Change the env file (preferred, it stays in git) and upgrade:

```bash
# envs/dev/memcached-values.yaml → cacheSizeMB: 80
helm upgrade --install memcached helm/memcached -f envs/dev/memcached-values.yaml --wait
```

Or override once on the command line:

```bash
helm upgrade --install memcached helm/memcached -f envs/dev/memcached-values.yaml --set replicaCount=2
```

Priority, lowest to highest: `values.yaml` → `-f` file → `--set`.

---

## 4. How the templates work (things worth knowing)

- **`.` changes meaning inside `with`.** Outside, `.` is the whole chart context
  (`.Values`, `.Release`, `.Capabilities`...). Inside `{{- with .Values.resources }}`,
  `.` is just `resources`. That's why `toYaml .` must always be inside a `with`:

  ```yaml
  {{- with .Values.podAnnotations }}
  annotations:
    {{- toYaml . | nindent 8 }}
  {{- end }}
  ```

  Outside a `with`, `toYaml .` dumps the whole context and Kubernetes rejects the
  Deployment (`cannot unmarshal object into ... annotations of type string`).
- **`{{-` trims whitespace** on the left; `nindent 8` adds a newline and 8 spaces. Wrong
  indentation = invalid YAML.
- **Selector labels** come from `memcached.selectorLabels` in `_helpers.tpl`
  (`app.kubernetes.io/name` + `app.kubernetes.io/instance`). The Deployment selector, the
  pod labels and the Service selector all use it, so they always match.
  A Deployment's selector **can't be changed after creation**. If you change these
  labels, uninstall first.
- **`helm lint` is not enough.** It checks the chart's structure, not what Kubernetes
  accepts. Always also run `helm template ... | kubectl apply --dry-run=server -f -`.

---

## 5. Troubleshooting

| Symptom | Check | Likely cause |
|---|---|---|
| Install fails, `helm list` shows nothing | `helm list --failed` / `helm history memcached` | a failed release is hidden from `helm list`. `helm uninstall memcached`, fix, install again |
| `kubectl get endpoints mc01` → `<none>` | `kubectl get pod --show-labels` | Service selector doesn't match pod labels, or pod not Ready |
| Pod restarts, `OOMKilled` | `kubectl describe pod -l app.kubernetes.io/instance=memcached` | `cacheSizeMB` too close to the memory limit |
| Pod `Pending` | `kubectl describe pod ...` → `Insufficient cpu` | the node (minikube: 2 CPUs) is full |
| App works but is slow / no cache | `kubectl exec deploy/vproapp -- getent hosts vprocache01` | the `vprocache01` alias (vproapp chart) is missing or points elsewhere |

Useful:

```bash
helm get values memcached          # values used by the running release
helm get manifest memcached        # YAML actually applied
kubectl logs deploy/vpromc
kubectl exec deploy/vpromc -- sh -c 'echo stats | nc -w 2 127.0.0.1 11211 | head -5'
```

---

## 6. Known issues / TODO

1. **`helm test memcached` fails.** `tests/test-connection.yaml` runs `wget` against
   `memcached:11211`, but the Service is named `mc01`, and memcached doesn't speak HTTP.
   Fix: use `nc` against `{{ .Values.service.name }}`:

   ```yaml
   containers:
     - name: nc
       image: busybox:1.36
       command: ['sh', '-c', 'echo stats | nc -w 2 {{ .Values.service.name }} {{ .Values.service.port }} | grep -q "STAT pid"']
   ```
2. **`appVersion: "1.16.0"`** in `Chart.yaml` is left over from `helm create`. Set it to
   `"1.6"` to match the image.
3. `strategy`, `securityContext`, `restartPolicy` are in `values.yaml` but unused (see
   [Values](#3-values)). Either add them to `deployment.yaml` or remove them.
4. Hardening to add later (like the other charts): `securityContext` with
   `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`.
