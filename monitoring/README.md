# Monitoring: Prometheus + Grafana on minikube

`kube-prometheus-stack` 96.8.1 (Prometheus Operator v0.96.0) in namespace `monitoring`, release name `kps`.
Values are in [kps-values.yaml](kps-values.yaml).

| Component | Pod | URL |
|---|---|---|
| Grafana 13.4 | `kps-grafana` | `http://<minikube ip>:30300` |
| Prometheus 3.17 | `prometheus-kps-prometheus-0` | `http://<minikube ip>:30090` (targets: `/targets`) |
| Alertmanager 0.35 | `alertmanager-kps-alertmanager-0` | `http://<minikube ip>:30093` |
| Prometheus Operator | `kps-operator` | runs the `Prometheus`, `Alertmanager` and `ServiceMonitor` resources |
| kube-state-metrics | `kps-kube-state-metrics` | object state (pods, deployments, ...) |
| node-exporter | `kps-prometheus-node-exporter` | node CPU, memory, disk, network |

Get the minikube IP with `minikube ip`.

## Install

```bash
# 1. pre-pull the images (slow network; otherwise --wait times out)
for img in quay.io/prometheus/prometheus:v3.17.0-distroless quay.io/prometheus/alertmanager:v0.35.1-distroless \
  quay.io/prometheus-operator/prometheus-operator:v0.96.0 quay.io/prometheus-operator/prometheus-config-reloader:v0.96.0 \
  quay.io/prometheus/node-exporter:v1.13.1-distroless registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0 \
  docker.io/grafana/grafana:13.4.0-distroless quay.io/kiwigrid/k8s-sidecar:2.18.0 \
  ghcr.io/jkroepke/kube-webhook-certgen:1.11.2 docker.io/library/busybox:1.38.0; do minikube image pull "$img"; done

# 2. chart repo
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm repo update

# 3. namespace + Grafana admin secret (the password is never stored in Git)
kubectl create namespace monitoring
kubectl create secret generic grafana-admin -n monitoring \
  --from-literal=admin-user=admin --from-literal=admin-password='<strong password>'

# 4. install
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  -n monitoring --version 96.8.1 -f monitoring/kps-values.yaml --wait --timeout 20m
```

## Check

```bash
kubectl get pods,pvc -n monitoring      # 6 pods Running, 2 PVCs Bound (5Gi + 1Gi)
kubectl get secret grafana-admin -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

- Prometheus → Status → Targets: every target is **UP**.
- Alerts: only **Watchdog** fires. That is on purpose: it's a heartbeat that proves alerting works.
- Grafana → Dashboards: 25 built-in dashboards. Good starting points:
  - *Kubernetes / Compute Resources / Namespace (Pods)*
  - *Node Exporter / Nodes*

## Why these settings

| Setting | Why |
|---|---|
| etcd, scheduler, controller-manager and kube-proxy scraping off | on minikube they only listen on 127.0.0.1, so they'd show permanent "TargetDown" alerts |
| `*SelectorNilUsesHelmValues: false` | Prometheus picks up **every** ServiceMonitor, PodMonitor and rule in the cluster, so other tools only need to add a ServiceMonitor |
| `retention: 3d`, `retentionSize: 4GB`, 5Gi PVC | metrics survive restarts and never fill the disk |
| Grafana persistence 1Gi | dashboards made in the UI survive restarts |
| Grafana admin from Secret `grafana-admin` | no password in Git |
| CPU requests ~145m in total | minikube has only 2 vCPU (see the root README, section 6) |
| NodePort 30300 / 30090 / 30093 | open directly, no port-forward needed |

## Change the Grafana password

```bash
kubectl create secret generic grafana-admin -n monitoring \
  --from-literal=admin-user=admin --from-literal=admin-password='<new password>' \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl rollout restart deploy/kps-grafana -n monitoring
```

Grafana keeps the password in its database (on the PVC). If the new one doesn't work, also reset it inside the pod:

```bash
kubectl exec -n monitoring deploy/kps-grafana -c grafana -- grafana cli admin reset-admin-password '<new password>'
```

## Remove

```bash
helm uninstall kps -n monitoring
kubectl delete pvc -n monitoring --all          # metrics + Grafana data
kubectl delete ns monitoring
kubectl get crd -o name | grep monitoring.coreos.com | xargs kubectl delete   # only if nothing else uses them
```

Always run `helm uninstall` first. If you only delete the namespace, the `kps-admission` webhooks and the CRDs stay behind. That's what broke the cluster after Kyverno's namespace was deleted.

## Integration 1: ArgoCD ✅

The metrics settings are in [argocd/install/values.yaml](../argocd/install/values.yaml): a metrics Service and a ServiceMonitor for the controller, server, repo-server, applicationset and notifications, plus a PrometheusRule.

```bash
helm upgrade argocd argo/argo-cd -n argocd --version 7.7.0 -f argocd/install/values.yaml --wait --timeout 10m
kubectl create configmap grafana-dashboard-argocd -n monitoring \
  --from-file=argocd.json=monitoring/dashboards/argocd.json
kubectl label configmap grafana-dashboard-argocd -n monitoring grafana_dashboard=1
```

Check it:
- Prometheus targets: 5 jobs `argocd-*-metrics` are UP.
- Query `argocd_app_info`: one series per app, with `sync_status` and `health_status`.
- Grafana → Dashboards → **ArgoCD**. This is the official dashboard for v2.13.0. It is loaded because the sidecar watches every namespace for ConfigMaps labelled `grafana_dashboard=1`.

| Alert | Fires when | Severity |
|---|---|---|
| ArgoAppOutOfSync | an app has differed from Git for more than 15 minutes | warning |
| ArgoAppUnhealthy | an app has been Degraded, Missing or Unknown for more than 10 minutes | critical |
| ArgoAppSyncFailed | a sync ended in Error or Failed | warning |

## Integration 2: RabbitMQ ✅

The `rabbitmq_prometheus` plugin is already enabled in the official `rabbitmq:4.4-management` image and serves metrics on port 15692.

[integrations/rabbitmq.yaml](integrations/rabbitmq.yaml) adds three things:
- **Service `rmq01-metrics`** in `dev`. The chart's `rmq01` Service doesn't expose 15692, and this way the chart stays unchanged. ArgoCD doesn't track this Service, so it never prunes it.
- **ServiceMonitor `rabbitmq`**.
- **PrometheusRule `rabbitmq`** with 6 alerts.

```bash
kubectl apply -f monitoring/integrations/rabbitmq.yaml
kubectl create configmap grafana-dashboard-rabbitmq -n monitoring \
  --from-file=rabbitmq-overview.json=monitoring/dashboards/rabbitmq-overview.json
kubectl label configmap grafana-dashboard-rabbitmq -n monitoring grafana_dashboard=1
```

Use `kubectl create` for dashboards bigger than 256 KB. `kubectl apply` stores the whole file in an annotation, which has a 256 KB limit.

Check the target (expected `rmq01-metrics up`):

```bash
curl -s http://$(minikube ip):30090/api/v1/targets | python3 -c '
import json,sys
for t in json.load(sys.stdin)["data"]["activeTargets"]:
    print(t["labels"]["job"], t["health"], t.get("lastError",""))' | grep rmq01
```

Grafana → **RabbitMQ-Overview** (namespace `dev`): connections, channels, queues, message rates, memory and disk headroom.

| Alert | Fires when | Severity |
|---|---|---|
| RabbitMQDown | Prometheus can't scrape it for 2 minutes | critical |
| RabbitMQMemoryAlarm / RabbitMQDiskAlarm | RabbitMQ blocks publishers | critical |
| RabbitMQTooManyReadyMessages | more than 1000 messages have waited for 10 minutes | warning |
| RabbitMQNoConsumers | queues exist but have had no consumers for 10 minutes | warning |
| RabbitMQFileDescriptorsHigh | more than 80% of file descriptors are used | warning |

If the `dev` namespace is deleted, run the `kubectl apply` again: the metrics Service lives in `dev`.

## Integration 3 + 4: MySQL and Memcached ✅

MySQL and Memcached have no Prometheus endpoint of their own. Each gets an **exporter pod in `monitoring`** that connects over the network, so the charts don't change.

| | Exporter | Connects to | Files |
|---|---|---|---|
| MySQL 8.0 | `mysqld-exporter` v0.21.0, port 9104 | `db01.dev:3306` as the read-only user `exporter` | [integrations/mysql.yaml](integrations/mysql.yaml), [dashboards/mysql.json](dashboards/mysql.json) (Grafana 14057) |
| Memcached 1.6 | `memcached-exporter` v0.18.0, port 9150 | `mc01.dev:11211` (no login) | [integrations/memcached.yaml](integrations/memcached.yaml), [dashboards/memcached.json](dashboards/memcached.json) (Grafana 11527) |

### Setup

```bash
# images (pulled into the laptop's Docker once, then copied into minikube)
minikube image load quay.io/prometheus/mysqld-exporter:v0.21.0-distroless
minikube image load quay.io/prometheus/memcached-exporter:v0.18.0-distroless

# read-only MySQL user; the root password is read inside the pod
EXPORTER_PW=$(openssl rand -hex 16)
kubectl exec -n dev vprodb-0 -- sh -c "mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -e \"
  CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '$EXPORTER_PW' WITH MAX_USER_CONNECTIONS 3;
  ALTER USER 'exporter'@'%' IDENTIFIED BY '$EXPORTER_PW';
  GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'%'; FLUSH PRIVILEGES;\""
kubectl create secret generic mysqld-exporter -n monitoring --from-literal=password="$EXPORTER_PW"
unset EXPORTER_PW

# exporters + ServiceMonitors + alert rules
kubectl apply -f monitoring/integrations/mysql.yaml -f monitoring/integrations/memcached.yaml

# dashboards
kubectl create configmap grafana-dashboard-mysql -n monitoring --from-file=mysql.json=monitoring/dashboards/mysql.json
kubectl create configmap grafana-dashboard-memcached -n monitoring --from-file=memcached.json=monitoring/dashboards/memcached.json
kubectl label configmap grafana-dashboard-mysql grafana-dashboard-memcached -n monitoring grafana_dashboard=1
```

Check it: the targets `mysqld-exporter` and `memcached-exporter` are UP, and `mysql_up` and `memcached_up` are both 1.

### Fixes to the downloaded dashboards

| Dashboard | Problem | Fix |
|---|---|---|
| MySQL | "MySQL Handlers" and "Transaction Handlers" filter on a `$host` variable that doesn't exist | changed to `job=~"$job", instance=~"$instance"` |
| MySQL | "Process States" uses the old name `mysql_info_schema_threads` | changed to `mysql_info_schema_processlist_threads` |
| Memcached | "QPS" uses `delta(...[30s])/30`; with a 30s scrape interval that window never holds 2 samples | changed to `rate(...[$__rate_interval])` |

These MySQL panels are always empty, and that is expected: "Query Cache" (MySQL 8.0 removed the query cache), plus the TokuDB and "additional mem pool" lines in "Internal Memory Overview".

### Alerts

| Alert | Fires when | Severity |
|---|---|---|
| MySQLDown | the exporter can't log in to MySQL for 2 minutes | critical |
| MySQLTooManyConnections | more than 80% of `max_connections` (151) are used for 5 minutes | warning |
| MySQLSlowQueries | more than 5 slow queries in 5 minutes | warning |
| MySQLRestarted | MySQL has been up for less than 5 minutes | info |
| MemcachedDown | Memcached is unreachable for 2 minutes | critical |
| MemcachedEvictions | the 64 MB cache is full and drops items | warning |
| MemcachedConnectionsHigh | more than 80% of max connections are used | warning |

The `exporter` user is stored in MySQL's data on its PVC. If that volume is ever recreated, run the user and Secret commands again.

## Integration 5: Jenkins ✅

Jenkins runs as a Docker container on the laptop, **outside** the cluster. A ServiceMonitor only finds Services inside the cluster, so Prometheus scrapes Jenkins with a `ScrapeConfig` (a static target) instead.

| | Value |
|---|---|
| Metrics source | the Jenkins plugin "Prometheus metrics", at `/prometheus/` |
| Target | `host.minikube.internal:8080` (resolves to 192.168.49.1, the laptop as seen from minikube) |
| Scrape | every 60s, timeout 30s, label `instance=jenkins-laptop` |
| Files | [integrations/jenkins.yaml](integrations/jenkins.yaml), [dashboards/jenkins.json](dashboards/jenkins.json) (Grafana 9964) |

### Setup

```bash
# 1. Jenkins UI: Manage Jenkins → Plugins → install "Prometheus metrics", then restart Jenkins
#    (leave "Enable authentication for prometheus end-point" unchecked)
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8080/prometheus/   # expect 200

# 2. scrape config + alert rules
kubectl apply -f monitoring/integrations/jenkins.yaml

# 3. dashboard
kubectl create configmap grafana-dashboard-jenkins -n monitoring --from-file=jenkins.json=monitoring/dashboards/jenkins.json
kubectl label configmap grafana-dashboard-jenkins -n monitoring grafana_dashboard=1
```

Check it: the target `jenkins` is UP, and `jenkins_health_check_score` is 1.

### Fixes to the downloaded dashboard

| Panel | Problem | Fix |
|---|---|---|
| Processing speed, Queued rate | `rate(...[1m])` with a 60s scrape interval: the window holds 1 sample, so the result is N/A. `rate()` is also per **second**, but the label said "jobs/min" | changed to `sum(increase(...[1h])) or vector(0)`, labelled "jobs/hour" |
| Total Jobs | used `jenkins_node_builds_count`, which counts builds on the built-in node, not jobs | changed to `jenkins_job_count_value` (same number as the Jenkins home page) |
| Sucessful / Failed / Aborted / Unstable Jobs | `jenkins_runs_*_total` count **builds** since Jenkins started, not jobs | renamed to "... builds", with a description saying they reset when the container restarts |

### Alerts

| Alert | Fires when | Severity |
|---|---|---|
| JenkinsDown | Prometheus can't scrape Jenkins for 5 minutes (container stopped) | critical |
| JenkinsBuildFailed | a build failed in the last 10 minutes | warning |
| JenkinsQueueStuck | more than 3 builds wait in the queue for 15 minutes | warning |
| JenkinsUnhealthy | the Jenkins health check score is below 1 for 10 minutes | warning |

`JenkinsDown` fires whenever the Jenkins container is stopped, which is expected when you are not using it.

## Integration 6: vproapp (JVM + Tomcat)

Tomcat has no Prometheus endpoint. The image runs the official **Prometheus JMX exporter java agent**, which reads the JVM's MBeans inside the process and serves them on port 9404. No sidecar and no remote JMX port are needed.

| | Value |
|---|---|
| Agent | `jmx_prometheus_javaagent` 1.7.0, downloaded in [docker/app/Dockerfile](../docker/app/Dockerfile) and checked against its SHA-256 |
| Started by | [docker/app/setenv.sh](../docker/app/setenv.sh): `-javaagent:...=9404:/opt/jmx-exporter/config.yaml` |
| Rules | [docker/app/jmx-exporter.yaml](../docker/app/jmx-exporter.yaml): JVM metrics, plus Tomcat requests, errors, response time, threads and sessions |
| Scrape | Service `vproapp-metrics` (dev, headless, port 9404) + ServiceMonitor, every 30s |
| Files | [integrations/vproapp.yaml](integrations/vproapp.yaml), [dashboards/vproapp-jvm.json](dashboards/vproapp-jvm.json) (own dashboard, 28 panels) |

The public JMX dashboards use the old 0.x metric names (`jvm_memory_bytes_used`), which agent 1.x no longer exports. That's why this dashboard is written for the 1.x names (`jvm_memory_used_bytes`, `jvm_gc_collection_seconds`, `tomcat_*`).

**Heap fix in the same change.** The JVM defaults to a max heap of 25% of the container limit: only 186 MB of 768 Mi. `setenv.sh` now sets `-XX:MaxRAMPercentage=60` (~460 MB). It doesn't go higher because ~230 MiB is used outside the heap (metaspace, threads, buffers), and above 768 Mi the pod is OOMKilled. The "Process memory (RSS) vs pod limit" panel shows that margin.

### Setup

```bash
# 1. new image: commit + push docker/app/{Dockerfile,setenv.sh,jmx-exporter.yaml}, .dockerignore,
#    Jenkinsfile, then run the Jenkins job. It builds + pushes the image and bumps the tag on
#    helm-branch, then ArgoCD rolls out the new pods.

# 2. after the new pods are running: metrics Service + ServiceMonitor + alert rules
kubectl apply -f monitoring/integrations/vproapp.yaml

# 3. dashboard
kubectl create configmap grafana-dashboard-vproapp -n monitoring --from-file=vproapp-jvm.json=monitoring/dashboards/vproapp-jvm.json
kubectl label configmap grafana-dashboard-vproapp -n monitoring grafana_dashboard=1
```

### Alerts

| Alert | Fires when | Severity |
|---|---|---|
| VproappDown | one pod's JVM can't be scraped for 5 minutes | critical |
| VproappNoPods | no pod is up for 5 minutes | critical |
| VproappHeapHigh | heap above 90% for 10 minutes | warning |
| VproappGCTimeHigh | more than 10% of the time spent in GC for 10 minutes | warning |
| VproappHighErrorRate | more than 10% of responses are 4xx/5xx for 10 minutes (only with real traffic) | warning |
| VproappThreadPoolBusy | more than 80% of Tomcat's 200 request threads are busy for 5 minutes | warning |
| VproappDeadlockedThreads | the JVM reports deadlocked threads | critical |

## Next steps (integrations)

Each integration only needs its metrics endpoint plus a `ServiceMonitor`/`PodMonitor`:

1. ~~**ArgoCD**~~ (done, see above).
2. ~~**RabbitMQ**~~ (done, see above).
3. ~~**MySQL, Memcached**~~ (done, see above).
4. ~~**Jenkins**~~ (done, see above).
5. **vproapp (JVM)**: files ready (see above), waiting for the new image.
6. **Alertmanager → Slack**.
