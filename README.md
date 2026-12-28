# vprofile: CI/CD with Jenkins, GitHub Actions and ArgoCD (GitOps)

This branch (`gitops`) holds the vprofile app code and a **GitHub Actions** pipeline that
does the same job as the **Jenkins** pipeline: build, test, build the Docker image, push it
to Docker Hub, and write the new image tag into Git. **ArgoCD** sees that commit and
deploys it to the minikube cluster.

Neither pipeline touches the cluster. **Git is the handoff** between CI and CD.

```
 push to gitops ──► GitHub Actions ─┐
                                    ├─► Docker Hub ──► commit  tag: "<tag>"  ──► helm-branch ──► ArgoCD ──► minikube (ns dev)
 "Build Now"    ──► Jenkins ────────┘   ahmedessam404/     envs/dev/vproapp-values.yaml            vproapp-dev
                                        vprofileapp:<tag>                                           (auto-sync)
```

| Pipeline | Image tag | Example |
|---|---|---|
| GitHub Actions | `gha-<run number>` (+ `sha-<commit>`) | `gha-6`, `sha-224cd10` |
| Jenkins | `<build number>` | `37` |

---

## Contents

1. [Branches](#1-branches)
2. [Jenkins vs GitHub Actions](#2-jenkins-vs-github-actions)
3. [GitHub Actions pipeline](#3-github-actions-pipeline)
4. [Jenkins pipeline](#4-jenkins-pipeline)
5. [ArgoCD (CD)](#5-argocd-cd)
6. [Deploy and check, end to end](#6-deploy-and-check-end-to-end)
7. [Roll back](#7-roll-back)
8. [Troubleshooting (things we actually hit)](#8-troubleshooting-things-we-actually-hit)
9. [Known issues / TODO](#9-known-issues--todo)

---

## 1. Branches

| Branch | Holds | Who reads it |
|---|---|---|
| **`gitops`** (this one) | app code + [`.github/workflows/vprofile.yml`](.github/workflows/vprofile.yml) | GitHub Actions (on every push) |
| `jenkins` | app code + [`Jenkinsfile`](Jenkinsfile) | Jenkins (on "Build Now") |
| **`helm-branch`** | Helm charts (`helm/`), values (`envs/dev/`), ArgoCD apps (`argocd/`) | **ArgoCD**. Both pipelines commit the image tag here |
| `monitor` | Prometheus + Grafana setup (`monitoring/`) | you (`kubectl apply`) |

Files the image is built from (same on `gitops` and `jenkins`):

| File | Purpose |
|---|---|
| [`docker/app/Dockerfile`](docker/app/Dockerfile) | Tomcat 10 + JDK 21, copies the WAR built by Maven, runs as user `tomcat` |
| [`docker/app/setenv.sh`](docker/app/setenv.sh) | starts the Prometheus JMX exporter agent (port 9404) and sets the heap to 60% of the memory limit |
| [`docker/app/jmx-exporter.yaml`](docker/app/jmx-exporter.yaml) | which Tomcat metrics the agent exports |
| [`.dockerignore`](.dockerignore) | only the WAR and those files go into the build context |

---

## 2. Jenkins vs GitHub Actions

Both pipelines run the same build with the same versions, so they produce the same image.

| | Jenkins | GitHub Actions |
|---|---|---|
| Runs on | Docker container on the laptop (`http://localhost:8080`) | GitHub-hosted runner `ubuntu-24.04` |
| Starts | "Build Now" (manual) | push to `gitops`, pull request, or "Run workflow" |
| JDK / Maven | Temurin 21 / 3.9.9 | Temurin 21 / 3.9.9 (checksum verified) |
| Checkstyle plugin | 3.6.0 | 3.6.0 (pinned) |
| Docker build | legacy builder, Docker CLI 27 | Docker on the runner |
| Image tests | user `tomcat`, `ROOT.war`, JMX agent files | the same, **plus a smoke test** (container starts, Tomcat answers, metrics on 9404) |
| Docker Hub login | Jenkins credential `docker-jenkins` | repo secret `DOCKERHUB_TOKEN` |
| Git push to `helm-branch` | Jenkins credential `github-creds` (personal token) | built-in `GITHUB_TOKEN` (no extra secret) |
| Reports | in the job workspace | downloadable artifacts (WAR, tests, coverage, checkstyle), kept 7 days |
| SonarQube | stages written, commented out | not used |

**Both deploy to the same `dev` environment, so the pipeline that ran last decides
which image is running.** Check the current one with:

```bash
git fetch origin && git show origin/helm-branch:envs/dev/vproapp-values.yaml | grep -E '^  (repository|tag):'
```

---

## 3. GitHub Actions pipeline

File: [`.github/workflows/vprofile.yml`](.github/workflows/vprofile.yml). Three jobs, each
starts only if the previous one passed:

```
build-test ──► docker ──► gitops
```

### Job 1: `build-test` (Build, test, analyse)

| Step | Command / action | Fails when |
|---|---|---|
| Checkout | `actions/checkout@v7` | |
| Set up JDK 21 | `actions/setup-java@v6`, Temurin, Maven cache | |
| Set up Maven 3.9.9 | download from archive.apache.org, check SHA-512 | checksum doesn't match |
| Build with Maven | `mvn clean install -DskipTests` | code doesn't compile |
| Unit tests | `mvn test` | a test fails |
| Integration test | `mvn verify -DskipTests` (package + JaCoCo report, see [9](#9-known-issues--todo)) | |
| Checkstyle | `mvn ...maven-checkstyle-plugin:3.6.0:checkstyle` (report only, never fails the build) | |
| Upload WAR / reports | `actions/upload-artifact@v7` | WAR missing |

### Job 2: `docker` (Docker image build, test, push)

| Step | What it does |
|---|---|
| Download WAR | the WAR from job 1 (the image never runs Maven) |
| Docker build | `docker build -t ahmedessam404/vprofileapp:gha-<N> -f docker/app/Dockerfile .` |
| Image checks | runs as `tomcat`, `ROOT.war` present, JMX agent + config readable |
| Smoke test | starts the container (no DB needed): waits for "Deployment of web application archive ... ROOT.war ... has finished", Tomcat answers on 8080, `/metrics` on 9404 has `jvm_*` and `tomcat_*` |
| Push to Docker Hub | **only on push / manual run, never on pull requests**: tags `gha-<N>` and `sha-<7-char commit>`, no `latest` |
| Docker logout | always |

### Job 3: `gitops` (Update GitOps, ArgoCD dev)

| Step | What it does |
|---|---|
| Checkout `helm-branch` | with `GITHUB_TOKEN`; this job alone has `contents: write` |
| Set image tag | `sed` sets `repository:` and `tag: "gha-<N>"` in `envs/dev/vproapp-values.yaml`, then **checks** that the file now has exactly that image |
| Commit and push | as `github-actions[bot]`: `dev: vproapp image tag gha-<N> [skip ci]`. No commit if the tag is already set. If Jenkins pushed first, `pull --rebase` and retry (3 times) |

Only push and manual runs deploy. The job uses the GitHub environment **`dev`**, so every
deployment is listed under the repo's **Environments**.

### Settings in the workflow

| Variable | Value | Why |
|---|---|---|
| `JAVA_VERSION` / `JAVA_DISTRIBUTION` | `21` / `temurin` | same as Jenkins (`jenkins/jenkins:lts-jdk21`) and the Tomcat image; the pom still compiles for Java 17 |
| `MAVEN_VERSION` + `MAVEN_SHA512` | `3.9.9` + official checksum | same as Jenkins tool `maven-3.9.9` |
| `CHECKSTYLE_PLUGIN_VERSION` | `3.6.0` | same as Jenkins |
| `MAVEN_ARGS` | `-B -ntp` | batch mode, no download progress in the logs |
| `DOCKERHUB_USERNAME`, `IMAGE_NAME` | `ahmedessam404`, `ahmedessam404/vprofileapp` | not secret |
| `IMAGE_TAG` | `gha-${{ github.run_number }}` | the `gha-` prefix never collides with Jenkins' numeric tags |
| `GITOPS_BRANCH`, `GITOPS_VALUES_FILE` | `helm-branch`, `envs/dev/vproapp-values.yaml` | what ArgoCD reads |

Other behaviour:

- **Permissions:** read-only by default; only the `gitops` job can write.
- **Concurrency:** a new push cancels the still-running older run (you'll see `cancelled`, that's normal). Tag updates never run in parallel.
- **Timeouts:** 20 minutes per build job, 10 for `gitops`.

### One-time setup

1. Docker Hub → Account settings → Personal access tokens → **Read & Write** token.
2. GitHub repo → Settings → Secrets and variables → Actions → New repository secret:
   **`DOCKERHUB_TOKEN`** = the token. Use a different token from the Jenkins one, so you
   can revoke one without breaking the other pipeline.
3. `helm-branch` must not be protected against pushes from GitHub Actions (it isn't today).

Without the secret, the push step fails with `secret DOCKERHUB_TOKEN is not set`.

---

## 4. Jenkins pipeline

Full guide: **[jenkins/README.md](jenkins/README.md)** (install, plugins, credentials,
SonarQube, troubleshooting). Pipeline: [`Jenkinsfile`](Jenkinsfile), which builds branch `jenkins`.

| # | Stage | What it does |
|---|---|---|
| 1 | Checkout | clones branch `jenkins` |
| 2 | Build | `mvn clean install -DskipTests` → `target/vprofile-v2.war` |
| 3 | Test | `mvn test` |
| 4 | Integration Test | `mvn verify -DskipUnitTests` |
| 5 | Checkstyle | `mvn checkstyle:checkstyle` |
| - | SonarQube + Quality Gate | commented out (memory) |
| 6 | Docker Build | `ahmedessam404/vprofileapp:$BUILD_NUMBER` |
| 7 | Docker Image Test | user `tomcat`, `ROOT.war`, JMX agent files |
| 8 | Docker Push | token from credential `docker-jenkins`, then removes the local image |
| 9 | Update GitOps (ArgoCD) | clones `helm-branch`, sets the tag in `envs/dev/vproapp-values.yaml`, commits, pushes |

Jenkins needs these on the laptop: the `jenkins` container running (`docker start jenkins`)
and the credentials `docker-jenkins` (Docker Hub) and `github-creds` (GitHub token with push rights).

---

## 5. ArgoCD (CD)

Full guide: **[argocd/README.md](argocd/README.md)** (install, bootstrap, sync/health,
troubleshooting). The Application files are on `helm-branch` under `argocd/apps/`.

```
vprofile-dev-root   (app of apps, applied once by hand)
   ├── mysql-dev      wave 0 → helm/mysql     + envs/dev/mysql-values.yaml     → ns dev
   ├── memcached-dev  wave 0 → helm/memcached + envs/dev/memcached-values.yaml → ns dev
   ├── rabbitmq-dev   wave 0 → helm/rabbitmq  + envs/dev/rabbitmq-values.yaml  → ns dev
   └── vproapp-dev    wave 1 → helm/vproapp   + envs/dev/vproapp-values.yaml   → ns dev   ← the pipelines change this file
```

| Setting on `vproapp-dev` | Value | Meaning |
|---|---|---|
| `targetRevision` | `helm-branch` | the branch the pipelines commit to |
| `automated.prune` | `true` | resources removed from Git are deleted |
| `automated.selfHeal` | `true` | manual `kubectl` changes are undone |
| `retry` | 5 times, 5s → 3m backoff | transient sync errors heal on their own |

**How a deploy happens:**

1. A pipeline commits `tag: "<tag>"` to `helm-branch`.
2. ArgoCD checks Git about every **3 minutes**. To skip the wait, press **Refresh** in the UI.
3. The app goes `OutOfSync` → sync → `Progressing` while new pods start → `Synced` + `Healthy`.
4. The Deployment does a rolling update: a new pod must be Ready before an old one stops.

The whole chain takes ~3 to 7 minutes: polling plus pulling the ~300 MB image over a slow network.

---

## 6. Deploy and check, end to end

```bash
# 1. change code on gitops and push (or Actions → "Vprofile CI Pipeline" → Run workflow)
git switch gitops
git commit -am "my change" && git push origin gitops

# 2. GitHub → Actions: build-test, docker, gitops all green

# 3. the tag commit
git fetch origin && git log origin/helm-branch --oneline -2
#    → dev: vproapp image tag gha-<N> [skip ci]

# 4. ArgoCD (optional: refresh now instead of waiting ~3 min)
kubectl annotate application vproapp-dev -n argocd argocd.argoproj.io/refresh=normal --overwrite
kubectl get application vproapp-dev -n argocd \
  -o jsonpath='{.status.sync.revision}{"  "}{.status.sync.status}{"  "}{.status.health.status}{"\n"}'

# 5. the rollout
kubectl rollout status deploy/vproapp -n dev --timeout=300s
kubectl get pods -n dev -l app.kubernetes.io/name=vproapp \
  -o custom-columns=POD:.metadata.name,IMAGE:.spec.containers[0].image,READY:.status.containerStatuses[0].ready

# 6. the app
minikube service vproapp-service -n dev --url
```

Example of a verified run (#5): `gha-5` pushed → `helm-branch` commit `8bdcdf2` → ArgoCD
Synced/Healthy → 2/2 pods on `gha-5`, 0 restarts, about 3.5 minutes after the commit.

---

## 7. Roll back

Never roll back with `kubectl`: `selfHeal` would undo it. Roll back in Git:

```bash
git fetch origin
git log origin/helm-branch --oneline -5          # find the bad tag commit
git switch helm-branch && git pull --ff-only
git revert --no-edit <bad-commit>                # puts the previous tag back
git push origin helm-branch
git switch gitops
```

Every tag stays on Docker Hub, so you can also set any older tag (`gha-5`, `37`, ...) in
`envs/dev/vproapp-values.yaml` and push. The next pipeline run overwrites it again.

---

## 8. Troubleshooting (things we actually hit)

| Symptom | Cause | Fix |
|---|---|---|
| Pipeline pushed the tag but ArgoCD still shows the old revision | ArgoCD polls Git every ~3 min | wait, or press **Refresh** (command in section 6) |
| A run shows `cancelled` | a newer push to `gitops` replaced it | normal; the newer run deploys |
| `secret DOCKERHUB_TOKEN is not set` | secret missing or misspelled | add the repo secret (section 3) |
| `denied: requested access to the resource is denied` on push | token is Read-only | new token with **Read & Write** |
| `gitops` job: push rejected | Jenkins committed to `helm-branch` at the same time | the job rebases and retries 3 times on its own |
| `bash: unexpected EOF while looking for matching '` | stray quote in a `run:` line (the first version had `checkstyle:checkstyle'`) | lint with `actionlint` before pushing |
| `vproapp-dev` stays `Progressing` for minutes | new image is still downloading (slow network) | `kubectl get events -n dev --sort-by=.lastTimestamp \| tail` |
| `GET /login` returns **405** | the app only accepts `POST /login` (the form); the login page is `/` | not a bug: open `/` |
| `kubectl`: `no route to host 192.168.49.2:8443` | minikube is stopped | `minikube start` |

Lint the workflow locally before pushing:

```bash
docker run --rm -v "$PWD/.github/workflows/vprofile.yml:/w/vprofile.yml:ro" rhysd/actionlint:latest /w/vprofile.yml
```

---

## 9. Known issues / TODO

- **Two pipelines, one environment.** Jenkins and GitHub Actions both deploy `dev`. Pick
  one as the deployer, or give each its own environment (for example `envs/ci-dev/` with its own
  ArgoCD Application).
- **`-DskipUnitTests` in the Jenkinsfile does nothing.** The pom has no such property, so
  Jenkins' Integration Test stage runs every unit test a second time. GitHub Actions
  uses `mvn verify -DskipTests` instead. There are no real integration tests yet (no failsafe plugin).
- **Actions pinned to major tags** (`@v7`). For stricter supply-chain safety, pin each to a
  full commit SHA and let Dependabot update them.
- **No image scan.** Add a CVE scan (for example Trivy) after Docker Build, before the push.
- **No SonarQube in either pipeline** right now (Jenkins stages are commented out).
- **Passwords in `envs/dev/*-values.yaml`** (on `helm-branch`). Fine for dev; use Sealed
  Secrets or External Secrets for real environments.
