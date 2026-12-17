# Securing Kubernetes Workloads with Kyverno (Case Study Project 04)

This folder covers all 8 parts of the case study for the vprofile app on minikube.
It uses **Kyverno v1.20.0** (Helm chart `kyverno/kyverno` 3.10.0) and **Policy Reporter** 3.11.2.

> **Policy types:** the PDF shows `kyverno.io/v1 ClusterPolicy`, but Kyverno v1.20 no longer
> accepts new or changed legacy policies. The webhook rejects them with *"Kyverno v1.20
> removed execution of legacy kyverno.io policy types"*. Every policy here uses the new
> `policies.kyverno.io/v1` types, and their rules are written as **CEL** expressions.

| PDF (legacy)                                  | Used here (v1.20)                                    |
|-----------------------------------------------|------------------------------------------------------|
| `ClusterPolicy` + `validate`                  | `ValidatingPolicy`                                   |
| `ClusterPolicy` + `mutate`                    | `MutatingPolicy`                                     |
| `ClusterPolicy` + `generate`                  | `GeneratingPolicy`                                   |
| `validationFailureAction: Audit / Enforce`    | `validationActions: [Audit]` / `[Deny]`              |
| `kyverno.io/v2 PolicyException`               | `policies.kyverno.io/v1 PolicyException`             |

## Folder layout

```
kyverno/
├── install/
│   ├── kyverno-values.yaml          # Part 1: Helm values (HA, exclusions, exceptions on)
│   └── kyverno-generate-rbac.yaml   # Part 4: lets Kyverno clone Secrets
├── policies/
│   ├── validate/   (5, Enforce)     # Part 2: security guardrails
│   ├── audit/      (1, Audit)       # best practice that reports but never blocks
│   ├── mutate/     (4)              # Part 3: secure defaults
│   ├── generate/   (2)              # Part 4: namespace baseline + pull Secret
│   └── test/                        # Part 1 smoke test (not applied)
├── exceptions/     (2)              # Part 5: justified PolicyExceptions
├── policy-reporter/                 # Part 6: Helm values + local alert receiver
├── tests/                           # Part 7: kyverno test suites + good/bad samples
├── validate-policies.sh             # Part 7: the policy-as-code gate
├── argocd/kyverno-policies-app.yaml # Part 7: GitOps (ArgoCD syncs policies from main)
├── acceptance/run-acceptance.sh     # Part 8: checks every acceptance criterion
└── evidence/                        # command output saved for the submission
```

The PR workflow is outside this folder, in `.github/workflows/kyverno-policies.yml`.

---

## Part 1: Kyverno engine (Helm)

```bash
helm repo add kyverno https://kyverno.github.io/kyverno/ && helm repo update
helm upgrade --install kyverno kyverno/kyverno -n kyverno --create-namespace \
  --version 3.10.0 -f kyverno/install/kyverno-values.yaml --wait --timeout 15m
```

| Requirement | How |
|---|---|
| Dedicated namespace | `kyverno` |
| HA admission controller | `admissionController.replicas: 3` |
| Webhooks registered | `kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations \| grep kyverno` |
| Exclude system namespaces | Webhook `namespaceSelector NotIn [kube-system, kyverno, argocd]`. **Every policy repeats this exclusion**, because the webhook selector does not cover background scans |

minikube notes:
- The node has only 2 CPUs, so every Kyverno controller requests `50m` instead of `100m`. With `100m`, the 3rd admission pod stayed Pending (`Insufficient cpu`).
- On a slow network, pre-pull the images first (`minikube image pull reg.kyverno.io/kyverno/<name>:v1.20.0`). Otherwise the pre-upgrade hook job hits its deadline.

Evidence is in `evidence/part1-install.txt`.

## Part 2: Validation rules (`policies/validate/`)

| Policy | Blocks | Severity |
|---|---|---|
| `disallow-privileged` | `privileged: true`, `allowPrivilegeEscalation` not `false` | high |
| `require-non-root` | no `runAsNonRoot: true`, or `runAsUser: 0` | high |
| `require-requests-limits` | missing cpu/memory requests or limits | medium |
| `restrict-image-registries` | images other than `docker.io/ahmedessam404/*` and the official `mysql`, `rabbitmq`, `memcached`, `busybox`; `:latest` or no tag | high |
| `disallow-host-namespaces` | `hostNetwork`, `hostPID`, `hostIPC`, `hostPath` volumes | high |

- Every message names the failing container, image or volume and says how to fix it. For example: *"Image(s) from an untrusted registry: nginx:latest. Allowed: docker.io/ahmedessam404/* and the official mysql, rabbitmq, memcached, busybox images."*
- Init and ephemeral containers are checked too.
- **Pods only, no autogen.** Pods are validated *after* the Part 3 mutations have filled in the secure defaults. The Deployment templates in Git are not mutated. With autogen, Enforce would reject ArgoCD's syncs of the existing charts.

## Part 3: Mutation rules (`policies/mutate/`)

| Policy | Injects only when the field is missing |
|---|---|
| `add-secure-defaults` | pod `runAsNonRoot: true`, `runAsUser: 1001`; container `allowPrivilegeEscalation: false` |
| `add-readonly-rootfs` | container `readOnlyRootFilesystem: true` |
| `add-default-resources` | requests `50m / 64Mi`, limits `500m / 256Mi`. A missing limit uses the container's own request instead |
| `add-org-labels` | labels `team` and `environment`, taken from the namespace labels (fallback: `unassigned` / namespace name) |

- Every rule uses the pattern `field: existing.orValue(default)`. A value that is already set is **never overwritten**.
- `runAsUser` is injected together with `runAsNonRoot`. Images such as ours (`USER tomcat`) give the user by name, and the kubelet refuses `runAsNonRoot` for a non-numeric user.
- Only Pods are mutated, never the Deployments that ArgoCD manages, so ArgoCD stays `Synced`.
- `readOnlyRootFilesystem` is a separate policy, so it can be excepted on its own (see Part 5).

## Part 4: Generation rules (`policies/generate/`)

For every **new** application namespace (system, platform and `grade-demo` namespaces are skipped):

| Generated | Details |
|---|---|
| `NetworkPolicy/default-deny-all` | denies all ingress and egress |
| `NetworkPolicy/allow-dns` | egress to kube-dns only (UDP/TCP 53) |
| `ResourceQuota/default-quota` | requests 1 CPU / 2Gi, limits 4 CPU / 4Gi, 20 pods |
| `LimitRange/default-limits` | default 500m/256Mi, defaultRequest 50m/64Mi, max 2 CPU / 2Gi |
| `Secret/regcred` | cloned from `kyverno/regcred` and **kept in sync** |

- `synchronize: true` makes Kyverno restore a deleted or edited copy, and pushes a rotated source Secret to every namespace. Both were tested.
- The policies match `[CREATE, UPDATE]`. With CREATE only, Kyverno **deletes** the generated objects as soon as the namespace is updated (for example, a label is added). This was found during testing.
- The minikube CNI (kindnet) enforces NetworkPolicy. A pod in a generated namespace could not reach `vproapp-service.dev`.
- `kyverno/regcred` is a **placeholder**. Replace it with a real Docker Hub read token:
  ```bash
  kubectl create secret docker-registry regcred -n kyverno \
    --docker-server=https://index.docker.io/v1/ --docker-username=<user> --docker-password=<token> \
    --dry-run=client -o yaml | kubectl apply -f -
  ```

## Part 5: Audit → Enforce, exceptions

1. All validate policies started as `[Audit, Warn]`, with background scanning on.
2. The reports showed `dev/vproapp` (no `runAsNonRoot`) and `dev/vpromc` (no `runAsNonRoot`, no `allowPrivilegeEscalation: false`).
3. **Remediation:** the Part 3 mutations fix both at pod creation, and the pods were recreated. `dev` then showed 25 pass and 0 fail. The Helm charts on `helm-branch` were left unchanged on purpose.
4. **Switched to Enforce:** `validationActions: [Deny]`.
5. `require-probes` (in `policies/audit/`) stays in **Audit**. It is a best practice, not a security rule, so it reports and notifies but never blocks.

PolicyExceptions are turned on in `kyverno-values.yaml` and accepted **only from the `kyverno` namespace**, so developers cannot exempt their own workloads.

| Exception | Skips | Why |
|---|---|---|
| `vproapp-writable-rootfs` | `add-readonly-rootfs`, for pods labelled `app.kubernetes.io/name=vproapp` | Tomcat writes to `webapps/`, `work/`, `temp/` and `logs/` |
| `dev-namespace-baseline` | both generate policies, for namespace `dev` | `dev` already exists; a default-deny would cut traffic between the running app's services |

## Part 6: Policy Reporter and observability

```bash
kubectl apply -f kyverno/policy-reporter/alert-receiver.yaml     # local notification proof
kubectl create secret generic policy-reporter-slack -n policy-reporter \
  --from-literal=webhook='https://hooks.slack.com/services/XXX/YYY/ZZZ' --from-literal=channel='#k8s-security'
helm repo add policy-reporter https://kyverno.github.io/policy-reporter
helm upgrade --install policy-reporter policy-reporter/policy-reporter -n policy-reporter \
  --create-namespace --version 3.11.2 -f kyverno/policy-reporter/values.yaml --wait --timeout 15m
kubectl port-forward -n policy-reporter svc/policy-reporter-ui 8082:8080   # http://localhost:8082
```

| Requirement | How |
|---|---|
| UI + Kyverno plugin | `ui.enabled`, `plugin.kyverno.enabled` |
| Results per namespace / policy | Policy Reporter UI dashboards |
| Prometheus metrics | `metrics.enabled` → `policy_report_result`, `policy_report_summary` on `:8080/metrics`. If the Prometheus Operator is installed, also set `monitoring.enabled=true` |
| Slack by severity | `target.slack` with `minimumSeverity: high`; the webhook comes from Secret `policy-reporter-slack` |
| Local proof | `target.webhook` → `alert-receiver` with `minimumSeverity: medium`. Watch it with `kubectl logs -n policy-reporter deploy/alert-receiver -f` |
| PagerDuty | No native target. Use `target.alertManager` and route `severity=high` to a PagerDuty receiver in Alertmanager |

The severity comes from each policy's `policies.kyverno.io/severity` annotation.

## Part 7: GitOps and policy-as-code

```bash
kyverno/validate-policies.sh            # offline: what CI runs on every pull request
kyverno/validate-policies.sh --cluster  # + server-side dry-run against the live cluster
```

| Step | Checks |
|---|---|
| 1 | Kyverno CLI is v1.20.x, the same as the cluster |
| 2 | `kyverno test` on `tests/{validate,audit,mutate,generate}`: 45 expected results |
| 3 | `kyverno apply`: compliant samples pass every policy |
| 4 | `kyverno apply`: each of the 10 non-compliant samples is rejected **with the message in its `# expect:` line**. A weakened rule can't hide behind another rule of the same policy (tested by disabling rules on purpose) |
| 5 | `--cluster`: `kubectl apply --dry-run=server`, so Kyverno's own webhook accepts the policies |

- **PR gate:** `.github/workflows/kyverno-policies.yml` runs the script on every pull request that touches `kyverno/**`. In GitHub, go to Settings → Branches and protect `main`: require a pull request with an approval, and require the status check `kyverno-policies / validate`.
- **Git is the source of truth:** `argocd/kyverno-policies-app.yaml` syncs policies, exceptions and RBAC from `main`, with `selfHeal` and `prune`. Apply it once after this folder is merged to `main`. Until then, the policies were applied with `kubectl apply`.

## Part 8: Acceptance criteria

```bash
kyverno/acceptance/run-acceptance.sh | tee kyverno/evidence/part8-acceptance.txt
```

| # | Criterion | Shown by |
|---|---|---|
| 1 | privileged, root, untrusted-image and host-access pods are denied in `vprofileapp` | 9 samples, each denied with its message |
| 2 | a bare pod gets secure defaults | `kubectl get pod -o yaml` shows the injected fields |
| 3 | a new namespace gets NetworkPolicy, ResourceQuota, LimitRange and Secret | a temporary namespace is created and checked |
| 4 | reports, dashboard, notifications | PolicyReport counts, Policy Reporter metrics, an alert received |
| 5 | policies pass the CLI tests | `validate-policies.sh --cluster` |

**Criteria 1 and 2 conflict for "a pod without resource limits".** With mutation enabled, such a pod is **fixed, not denied**: Kyverno runs mutating webhooks before validating ones. The validate policy is still the backstop, and `no-resources.yaml` is rejected by the offline gate.

## Daily commands

```bash
kubectl get validatingpolicy,mutatingpolicy,generatingpolicy           # policies + READY
kubectl get policyexception.policies.kyverno.io -n kyverno             # exceptions
kubectl get policyreport -A                                            # results per resource
kubectl get policyreport -n dev -o yaml | grep -B3 -A8 'result: fail'  # what fails and why
kyverno apply kyverno/policies/validate --resource my-pod.yaml         # test a manifest offline
```
