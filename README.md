# AWX on minikube

How to install, open and maintain AWX on a local minikube cluster using the AWX Operator.

This setup is for learning and testing. It runs on a single machine and is not suitable for production.

| Component | Value |
|---|---|
| AWX Operator | 2.19.0 |
| AWX | 24.6.0 |
| Namespace | `ansible-awx` |
| AWX instance | `awx-ubuntu-demo` |
| Manifest | [awx-ubuntu.yml](awx-ubuntu.yml) |

## Requirements

- Docker, minikube, kubectl, git and make
- 4 CPU cores, 16 GB RAM and 100 GB disk as a suggested minimum. 8 cores and 32 GB RAM are more comfortable if other applications share the machine.

It can run on 2 cores, but the first start may take 30 minutes or more.

## Install

### 1. Start the cluster

```bash
minikube start
kubectl config current-context   # must print: minikube
```

### 2. Deploy the operator

From the directory that contains this README:

```bash
export NAMESPACE=ansible-awx
make deploy VERSION=2.19.0
```

Always pass `VERSION`. Without it, the Makefile takes the version from the git tags, which can select an operator image that does not exist.

### 3. Fix the proxy image

The default `gcr.io/kubebuilder/kube-rbac-proxy:v0.15.0` image is no longer available, so replace it:

```bash
kubectl set image deployment/awx-operator-controller-manager -n ansible-awx \
  kube-rbac-proxy=quay.io/brancz/kube-rbac-proxy:v0.15.0
kubectl rollout status deployment/awx-operator-controller-manager -n ansible-awx
```

**Repeat this step every time you run `make deploy`**, which restores the old image. To fix it permanently, change the image in `config/default/manager_auth_proxy_patch.yaml`.

### 4. Create the AWX instance

```bash
kubectl apply -f awx-ubuntu.yml
kubectl get pods -n ansible-awx -w
```

AWX is ready when the web pod shows `3/3` and the task pod shows `4/4`. The task pod stays in `Init` until the database migration finishes.

## Open AWX

Get the URL:

```bash
minikube service awx-ubuntu-demo-service --url -n ansible-awx
```

Log in as `admin`. To print the password:

```bash
kubectl get secret awx-ubuntu-demo-admin-password -n ansible-awx \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

To reach AWX from another device on the network, run this and open `http://<machine-ip>:8081`:

```bash
kubectl port-forward --address 0.0.0.0 svc/awx-ubuntu-demo-service 8081:80 -n ansible-awx
```

This serves AWX over plain HTTP to the whole network, so use it only on a network you trust.

## Stop and start

```bash
minikube stop    # data is kept
minikube start
```

## Change CPU and memory

The requests in `awx-ubuntu.yml` are very low (20m CPU per container) so that the pods fit on a 2-core machine. On a larger machine, raise `web_resource_requirements` and `task_resource_requirements`, for example to 500m CPU and 1Gi memory, then run `kubectl apply -f awx-ubuntu.yml` again.

## Troubleshooting

| Problem | Cause | Fix |
|---|---|---|
| kubectl returns an HTML page with `Authentication required` | No cluster is selected, so kubectl reaches another service on `localhost:8080`, such as Jenkins | `kubectl config use-context minikube` |
| Operator pod shows `ImagePullBackOff` | The old proxy image is in use | Repeat install step 3 |
| Pods stay `Pending` with `Insufficient cpu` | The node's CPU is fully reserved | Lower the CPU requests, remove unused apps or add cores |
| Task pod stays in `Init` | The database migration is still running | Check `kubectl logs -n ansible-awx job/awx-ubuntu-demo-migration-24.6.0` |
| `port-forward` reports that the port is in use | Another service uses that port | Choose another local port, for example `8082:80` |
| minikube warns about disk space | The disk is nearly full | Check `docker system df`, then run `docker builder prune` |

Useful commands:

```bash
kubectl get awx,pods,svc -n ansible-awx
kubectl describe pod <pod-name> -n ansible-awx
kubectl logs -n ansible-awx deployment/awx-operator-controller-manager -c awx-manager
```

## Uninstall

Remove the AWX instance:

```bash
kubectl delete -f awx-ubuntu.yml
```

The database volume is kept. To delete it too, which **permanently erases all AWX data**:

```bash
kubectl delete pvc postgres-15-awx-ubuntu-demo-postgres-15-0 -n ansible-awx
```

To remove the operator as well, run the command below. It deletes the `ansible-awx` namespace and **every AWX instance and volume in it**:

```bash
NAMESPACE=ansible-awx make undeploy
```
