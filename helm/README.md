# vprofile Helm charts

Helm version of the manifests in [`../k8s/`](../k8s/). One chart per component, and the
values for each environment live in [`../envs/<env>/`](../envs/).

```
helm/
├── mysql/        StatefulSet vprodb + headless Service db01 + Secret + seed ConfigMap (files/db_backup.sql)
├── memcached/    Deployment vpromc + Service mc01
├── rabbitmq/     Deployment rmq01 + Service rmq01 (5672 amqp, 15672 management) + Secret
└── vproapp/      Deployment vproapp + Service vproapp-service + ExternalName aliases (+ optional Ingress)
envs/
└── dev/          <chart>-values.yaml for each chart + deploy.sh
```

Object names are the same as in `k8s/`, because the app finds its backends by hostname.

## Deploy

```bash
./envs/dev/deploy.sh              # namespace "default"
./envs/dev/deploy.sh vprofile     # or another namespace (aliases follow the release namespace)
```

Or chart by chart (backends first, app last):

```bash
helm upgrade --install mysql     helm/mysql     -f envs/dev/mysql-values.yaml     --wait --timeout 10m
helm upgrade --install memcached helm/memcached -f envs/dev/memcached-values.yaml --wait
helm upgrade --install rabbitmq  helm/rabbitmq  -f envs/dev/rabbitmq-values.yaml  --wait
helm upgrade --install vproapp   helm/vproapp   -f envs/dev/vproapp-values.yaml   --wait --timeout 10m
```

Open the app: `minikube service vproapp-service --url`, or
`kubectl port-forward svc/vproapp-service 8080:80` → http://localhost:8080 (login `admin_vp` / `admin_vp`).

## Adding an environment

Copy `envs/dev/` to `envs/<env>/` and change only what differs. Values files override
the chart's `values.yaml` key by key, so keep them small.

Don't commit real passwords. Pass them at install time:

```bash
helm upgrade --install mysql helm/mysql -f envs/prod/mysql-values.yaml --set auth.rootPassword="$DB_PASS"
```

or create the Secret yourself and set `auth.existingSecret: <name>` (key `MYSQL_ROOT_PASSWORD`
for mysql, `RABBITMQ_DEFAULT_PASS` for rabbitmq). Both charts refuse to render with no password.

## Useful commands

```bash
helm lint helm/mysql -f envs/dev/mysql-values.yaml                    # check a chart
helm template mysql helm/mysql -f envs/dev/mysql-values.yaml          # see the rendered YAML
helm diff upgrade ...                                                 # (helm-diff plugin) preview changes
helm list                                                             # releases
helm history vproapp && helm rollback vproapp 1                       # roll back
helm uninstall vproapp rabbitmq memcached mysql                       # remove all
kubectl delete pvc mysql-data-vprodb-0                                # PVC is kept by uninstall; delete it to re-seed
```

## Differences from `k8s/`

| Change | Why |
|---|---|
| Image tags, replicas, resources, probes, passwords all come from values | one chart, many environments |
| Seed SQL read from `mysql/files/db_backup.sql` with `.Files.Get` | no more 130 lines of SQL pasted into YAML |
| Unused `MY_SQL_ROOT_USERNAME` dropped from the MySQL Secret | the image never reads it |
| `checksum/secret` pod annotations | pods restart by themselves when a password changes |
| RabbitMQ exposes **5672 (amqp)** and **15672 (management)**, probes check 5672 | the app still uses 15672 today (baked into the WAR); 5672 is ready once the image is fixed |
| ExternalName aliases use `.Release.Namespace` | no hard-coded `default`; works in any namespace |
| Optional Ingress in `vproapp` (`ingress.enabled`) | replaces the Nginx container from docker-compose |
