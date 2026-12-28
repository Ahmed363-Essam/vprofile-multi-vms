# Jenkins CI for vprofile

Jenkins is the **CI** half of this project. It builds and checks the code, builds a
Docker image, pushes it to Docker Hub, and writes the new image tag into git.
**ArgoCD** is the **CD** half: it sees that git commit and deploys it to Kubernetes.
Jenkins never runs `kubectl` or `helm` and has no access to the cluster.

```
git push ──► Jenkins (CI)                                   Docker Hub        GitHub (helm-branch)       ArgoCD (CD)
             1 Checkout                                          │                    │                       │
             2 Build WAR (mvn)                                   │                    │                       │
             3 Unit + integration tests                          │                    │                       │
             4 Checkstyle                                        │                    │                       │
             5 SonarQube + Quality Gate (optional)               │                    │                       │
             6 Docker Build  ahmedessam404/vprofileapp:<N>       │                    │                       │
             7 Docker Image Test                                 │                    │                       │
             8 Docker Push ─────────────────────────────────────►│ image :<N>         │                       │
             9 Update GitOps: tag: "<N>" ─────────────────────────────────────────────►│ commit ──────────────►│ sync ─► minikube
```

`<N>` is the Jenkins build number (`$BUILD_NUMBER`). Every build makes a new,
unique tag; the pipeline never uses `latest`.

---

## Contents

1. [What runs where](#1-what-runs-where)
2. [Install Jenkins (Docker)](#2-install-jenkins-docker)
3. [First login and plugins](#3-first-login-and-plugins)
4. [Tools: Maven and Docker](#4-tools-maven-and-docker)
5. [Credentials](#5-credentials)
6. [SonarQube (optional)](#6-sonarqube-optional)
7. [Create the pipeline job](#7-create-the-pipeline-job)
8. [The stages, one by one](#8-the-stages-one-by-one)
9. [Run it and check the result](#9-run-it-and-check-the-result)
10. [Memory: what can run at the same time](#10-memory-what-can-run-at-the-same-time)
11. [Troubleshooting (errors we actually hit)](#11-troubleshooting-errors-we-actually-hit)
12. [Daily commands](#12-daily-commands)
13. [Known issues / TODO](#13-known-issues--todo)

---

## 1. What runs where

| Piece | Where | URL |
|---|---|---|
| Jenkins | Docker container `jenkins` on the laptop | http://localhost:8080 |
| SonarQube | Docker container `sonarqube` (same `cicd` network) | http://localhost:9000 |
| Docker engine | the laptop; Jenkins uses it through `/var/run/docker.sock` | - |
| Images | Docker Hub `ahmedessam404/vprofileapp` | https://hub.docker.com/r/ahmedessam404/vprofileapp |
| Pipeline code | [`Jenkinsfile`](../Jenkinsfile) on branch `jenkins` | - |
| What ArgoCD deploys | `envs/dev/vproapp-values.yaml` on branch `helm-branch` | - |
| Image recipe | [`docker/app/Dockerfile`](../docker/app/Dockerfile) + [`.dockerignore`](../.dockerignore) | - |

Container names matter. Inside a container, `localhost` means **that container**,
not the laptop, so containers reach each other by name over the `cicd` network:

| Who connects | URL to use |
|---|---|
| You, in the browser | `http://localhost:8080`, `http://localhost:9000` |
| Jenkins → SonarQube | `http://sonarqube:9000` |
| SonarQube → Jenkins (webhook) | `http://jenkins:8080/sonarqube-webhook/` |

---

## 2. Install Jenkins (Docker)

Use the official **`jenkins/jenkins`** image. The old `jenkins` image (for example
`jenkins:2.60.3`) is from 2017: its plugin list is empty and it cannot run current plugins.

```bash
docker volume create jenkins_home

docker run -d --name jenkins --restart unless-stopped \
  -p 8080:8080 -p 50000:50000 \
  -v jenkins_home:/var/jenkins_home \
  -v /var/run/docker.sock:/var/run/docker.sock \
  --group-add $(stat -c %g /var/run/docker.sock) \
  jenkins/jenkins:lts-jdk21
```

| Flag | Why |
|---|---|
| `-v jenkins_home:/var/jenkins_home` | jobs, plugins, credentials and tools live in this volume, so you can recreate the container without losing anything |
| `-v /var/run/docker.sock:...` | lets pipelines use the laptop's Docker engine (`docker build`, `docker push`) |
| `--group-add <gid of docker.sock>` | gives the `jenkins` user permission on that socket; without it: `permission denied ... docker.sock` |
| `--restart unless-stopped` | Jenkins restarts itself after installing plugins by **exiting**; without a restart policy the container just stays stopped |

Check:

```bash
docker ps --filter name=jenkins                 # STATUS: Up
curl -sI http://localhost:8080/login | grep X-Jenkins   # X-Jenkins: 2.5xx (not 2.60.3)
docker exec jenkins id                          # groups=...,<docker gid>
```

> Mounting `docker.sock` is the same as giving root on the laptop to anything that
> runs in Jenkins. Fine for a local learning setup; on a shared server use a separate
> build agent instead.

---

## 3. First login and plugins

The first admin password lives **inside the container**, so read it with `docker exec`
(running `cat /var/jenkins_home/...` on the laptop gives "No such file"):

```bash
docker exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword
```

Open http://localhost:8080, paste it, choose **Install suggested plugins**, create your
admin user.

Then **Manage Jenkins → Plugins → Available** and install:

| Plugin | Used for |
|---|---|
| Pipeline (comes with suggested plugins) | `pipeline { ... }` Jenkinsfiles |
| Git, GitHub | checkout, pushing the tag commit |
| Credentials Binding | `withCredentials`, `credentials(...)` |
| Maven Integration, Pipeline Maven Integration | the `maven` tool |
| Docker Commons, Docker Pipeline | the `docker` tool |
| SonarQube Scanner | `withSonarQubeEnv`, `waitForQualityGate` |

---

## 4. Tools: Maven and Docker

**Manage Jenkins → Tools.** The **Name** must match the Jenkinsfile exactly
(capitals, dashes, spaces).

### Maven

| Field | Value |
|---|---|
| Name | `maven-3.9.9` |
| Install automatically | ✅ → Install from Apache → **3.9.9** |

Stay on Maven 3.9.x; Maven 4 can break older plugins in `pom.xml`.

No JDK tool is configured: Maven uses the Java 21 inside the Jenkins container.
`pom.xml` compiles for Java 17, which Java 21 handles fine.

### Docker

The **"Download from docker.com"** installer is outdated: it only offers Docker 17.05
(2017), which today's Docker engine rejects (`client version 1.29 is too old`).
Use the generic archive installer instead:

| Field | Value |
|---|---|
| Name | `docker` |
| Install automatically | ✅ |
| Installer | **Extract \*.zip/\*.tar.gz** (remove any "Download from docker.com" installer) |
| Label | *(empty)* |
| Download URL for binary archive | `https://download.docker.com/linux/static/stable/x86_64/docker-27.3.1.tgz` |
| Subdirectory of extracted archive | `docker` |

The plugin's `tools { dockerTool 'docker' }` adds `<tool>/bin` to `PATH`, but this
archive has no `bin/` folder, so `docker` would be "not found". The Jenkinsfile
therefore adds the folder itself:

```groovy
withEnv(["PATH+DOCKER=${tool 'docker'}"]) {
    sh 'docker version'
}
```

If you ever switch installers, delete the old download so Jenkins fetches the new one:

```bash
docker exec jenkins rm -rf /var/jenkins_home/tools/org.jenkinsci.plugins.docker.commons.tools.DockerTool
```

---

## 5. Credentials

**Manage Jenkins → Credentials → System → Global credentials → Add Credentials.**
Use the **System / Global** store; credentials saved under your user are not visible
to pipelines. Use **tokens**, never your real passwords.

| ID | Kind | Contents | Used by |
|---|---|---|---|
| `docker-jenkins` | **Secret text** | Docker Hub access token with **Read & Write** | Docker Push |
| `github-creds` | **Username with password** | username `Ahmed363-Essam` + GitHub token | Update GitOps |
| `sonar-token` | **Secret text** | SonarQube token | SonarQube Analysis |

### Docker Hub token
Docker Hub → Account settings → Personal access tokens → Generate:
**Access permissions: Read & Write**. A read-only token logs in fine but fails on
push with `access token has insufficient scopes`.

The kind decides the variable names:

| Kind | `credentials('docker-jenkins')` gives |
|---|---|
| Secret text (used here) | `$DOCKERHUB_CREDENTIALS` = the token |
| Username with password | `$DOCKERHUB_CREDENTIALS_USR` and `$DOCKERHUB_CREDENTIALS_PSW` |

### GitHub token
GitHub → Settings → Developer settings → Personal access tokens → **Fine-grained**:

| Field | Value |
|---|---|
| Repository access | Only select repositories → `Ahmed363-Essam/vprofile-multi-vms` |
| Permissions → Contents | **Read and write** |

Test a token before giving it to Jenkins (`read -s` keeps it out of shell history):

```bash
read -s -p "token: " T; echo
curl -s -H "Authorization: Bearer $T" \
  https://api.github.com/repos/Ahmed363-Essam/vprofile-multi-vms | grep '"push"'
unset T
# "push": true  → can push
```

Rules:
- Never write a secret in the Jenkinsfile or in git; refer to it by ID.
- Use `sh '''...'''` (single quotes) so the **shell** expands `$SECRET`, not Groovy.
- Pass passwords with `--password-stdin`, never `-p`.
- Don't `echo` secrets. Jenkins masks them as `****`, but don't rely on that.

---

## 6. SonarQube (optional)

SonarQube scans the **source code** (bugs, vulnerabilities, code smells). It does not
scan the Docker image; use Trivy for that.

### Run it

```bash
# Elasticsearch inside SonarQube refuses to start below this value
sudo sysctl -w vm.max_map_count=524288
echo "vm.max_map_count=524288" | sudo tee /etc/sysctl.d/99-sonarqube.conf

docker network create cicd
docker network connect cicd jenkins

docker run -d --name sonarqube --network cicd --restart unless-stopped \
  -p 9000:9000 \
  -v sonarqube_data:/opt/sonarqube/data \
  -v sonarqube_extensions:/opt/sonarqube/extensions \
  -v sonarqube_logs:/opt/sonarqube/logs \
  sonarqube:community

docker logs -f sonarqube          # wait for "SonarQube is operational"
docker exec jenkins curl -s http://sonarqube:9000/api/system/status   # "status":"UP"
```

### Configure SonarQube (http://localhost:9000, first login `admin` / `admin`)

1. **Token:** avatar → My Account → Security → Generate Token (type *Global Analysis
   Token*) → save it in Jenkins as `sonar-token`.
2. **Allow the Docker network for webhooks:** Administration → Configuration →
   General Settings → search `webhook` → **Allowed addresses**
   (`sonar.validateWebhooks.allowedAddresses`) = the `cicd` subnet:
   ```bash
   docker network inspect cicd --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}'   # e.g. 172.22.0.0/16
   ```
   Without this, creating the webhook fails with "Invalid URL ... private network addresses".
3. **Webhook:** Administration → Configuration → Webhooks → Create:
   name `jenkins`, URL `http://jenkins:8080/sonarqube-webhook/` (trailing `/` required).

### Configure Jenkins

Manage Jenkins → System → **SonarQube servers**:

| Field | Value |
|---|---|
| Environment variables | ✅ |
| Name | `sonarqube` |
| Server URL | `http://sonarqube:9000` (**not** `localhost`) |
| Server authentication token | `sonar-token` |

### The stages

They are in the Jenkinsfile but **commented out** (see [section 10](#10-memory-what-can-run-at-the-same-time)).
Uncomment both to use them. The Maven plugin is called by its full name, because the
short `sonar:sonar` is not found by Maven (`No plugin found for prefix 'sonar'`):

```groovy
withSonarQubeEnv('sonarqube') {
    sh 'mvn org.sonarsource.scanner.maven:sonar-maven-plugin:5.9.0.7382:sonar -Dsonar.projectKey=vprofile ...'
}
...
timeout(time: 5, unit: 'MINUTES') {
    waitForQualityGate abortPipeline: true    // a failed gate stops the build before any image is pushed
}
```

Results: http://localhost:9000/dashboard?id=vprofile (the scanner prints
`http://sonarqube:9000/...`; replace `sonarqube` with `localhost` in the browser).

---

## 7. Create the pipeline job

**Dashboard → New Item → name → Pipeline → OK.** (Freestyle and Maven-project jobs
can't run a `Jenkinsfile`.)

Pipeline section:

| Field | Value |
|---|---|
| Definition | **Pipeline script from SCM** |
| SCM | Git |
| Repository URL | `https://github.com/Ahmed363-Essam/vprofile-multi-vms.git` |
| Credentials | none (public repo) |
| Branch Specifier | `*/jenkins` |
| Script Path | `Jenkinsfile` |

With "Pipeline script" (the text box) instead, the workspace is empty and Maven fails
with `there is no POM in this directory`.

**Trigger:** none for now, start builds with **Build Now**. A local Jenkins can't
receive GitHub webhooks; to build automatically, tick **Poll SCM** (`H/5 * * * *`) or
expose Jenkins with a tunnel. See the loop warning in [section 13](#13-known-issues--todo)
before you do.

---

## 8. The stages, one by one

| # | Stage | What it does | Fails when |
|---|---|---|---|
| 1 | Checkout | clones branch `jenkins` | repo/branch unreachable |
| 2 | Build | `mvn clean install -DskipTests` → `target/vprofile-v2.war` | code doesn't compile |
| 3 | Test | `mvn test` | a unit test fails (none run today, see section 13) |
| 4 | Integration Test | `mvn verify -DskipUnitTests` | |
| 5 | Checkstyle | `mvn checkstyle:checkstyle` → `target/checkstyle-result.xml` | |
| - | SonarQube + Quality Gate | commented out, see section 6 | gate is red |
| 6 | Docker Build | `docker build -t ahmedessam404/vprofileapp:$BUILD_NUMBER -f docker/app/Dockerfile .` | WAR missing, Dockerfile error |
| 7 | Docker Image Test | image runs as user `tomcat` and contains `ROOT.war` | |
| 8 | Docker Push | `docker login` (token) → `push` → `logout`; then `docker rmi` the local image | token not Read & Write |
| 9 | Update GitOps (ArgoCD) | clones `helm-branch`, sets `repository`/`tag` in `envs/dev/vproapp-values.yaml`, commits, pushes | GitHub token wrong / no write |

### Why the Dockerfile copies the WAR (and doesn't run Maven)

[`docker/app/Dockerfile`](../docker/app/Dockerfile) is just Tomcat 10 (JDK 21) + the
WAR from stage 2. So the image contains exactly the code that was tested and scanned.
The build context is the repo root `.`, and [`.dockerignore`](../.dockerignore) sends
only `target/vprofile-v2.war` and `docker/app/setenv.sh` (about 83 MB instead of the
whole repo).

To build it by hand:

```bash
mvn clean install -DskipTests
docker build -t vprofileapp:local -f docker/app/Dockerfile .
```

### How stage 9 edits the values file

```bash
sed -i -E \
  -e 's|^(  repository:).*|\1 ahmedessam404/vprofileapp|' \
  -e 's|^(  tag:).*|\1 "<BUILD_NUMBER>"|' \
  envs/dev/vproapp-values.yaml
```

It matches lines that start with **two spaces** then `repository:` / `tag:`. Keep that
layout in the file, or `sed` silently changes nothing. Everything else in the file
(for example `replicaCount`) is left alone.

The GitHub token is handed to git through a one-time credential helper
(`git -c credential.helper=...`), so it is never stored in `.git/config` or printed.

---

## 9. Run it and check the result

1. Jenkins → job → **Build Now** → the build → **Console Output**. The end should be:
   ```
   6:  repository: ahmedessam404/vprofileapp
   7:  tag: "31"
   [helm-branch xxxxxxx] dev: vproapp image tag 31 [skip ci]
   To https://github.com/Ahmed363-Essam/vprofile-multi-vms.git
      aaaaaaa..xxxxxxx  HEAD -> helm-branch
   Finished: SUCCESS
   ```
2. Docker Hub shows tag `31` under `ahmedessam404/vprofileapp`.
3. GitHub → branch `helm-branch` → newest commit is "dev: vproapp image tag 31".
4. ArgoCD picks it up within ~3 minutes (or force it):
   ```bash
   kubectl annotate application vproapp-dev -n argocd argocd.argoproj.io/refresh=normal --overwrite
   kubectl get applications -n argocd                   # vproapp-dev  Synced  Healthy
   kubectl get application vproapp-dev -n argocd -o jsonpath='{.status.sync.revision}{"\n"}'
   ```
5. The cluster runs the new image:
   ```bash
   kubectl get deploy vproapp -n dev -o jsonpath='{..image}{"\n"}'     # ahmedessam404/vprofileapp:31
   kubectl rollout status deploy/vproapp -n dev
   kubectl logs deploy/vproapp -n dev | grep -E "Server version name|JVM Version"
   # Apache Tomcat/10.x and JVM 21  → our image
   # Apache Tomcat/9.0.x and JVM 11 → still the old 3booda24 image
   ```
6. In the browser: `minikube service vproapp-service -n dev --url`, log in as
   `admin_vp` / `admin_vp`.

---

## 10. Memory: what can run at the same time

| Container | Roughly needs |
|---|---|
| Jenkins | 1–1.5 GB |
| SonarQube | 2 GB+ |
| minikube (MySQL, RabbitMQ, Memcached, 2 Tomcat pods, ArgoCD) | 6 GB limit |

When memory runs out, the minikube API server gets killed: `kubectl` shows
`TLS handshake timeout` and ArgoCD stays **Progressing**. What helped:

- minikube's container limit was raised from 3 GB to 6 GB without deleting the cluster:
  ```bash
  docker update --memory 6g --memory-swap 6g minikube
  minikube stop && minikube start
  ```
- `replicaCount: 2` in `envs/dev/vproapp-values.yaml` (was 4).
- SonarQube only runs while you need it: `docker stop sonarqube` / `docker start sonarqube`.
  This is why the SonarQube stages are commented out right now.

---

## 11. Troubleshooting (errors we actually hit)

| Error | Cause | Fix |
|---|---|---|
| `cat: /var/jenkins_home/secrets/initialAdminPassword: No such file` | ran on the laptop, file is in the container | `docker exec jenkins cat ...` |
| Plugin list empty, "Update information obtained: N/A" | ancient `jenkins:2.60.3` image | use `jenkins/jenkins:lts-jdk21` |
| Jenkins "stops" after installing a plugin | restart = container exit, no restart policy | `docker update --restart unless-stopped jenkins && docker start jenkins` |
| `Tool type "maven" does not have an install of "Maven 3.9.9"` | name mismatch | use the exact name from Tools (`maven-3.9.9`) |
| `there is no POM in this directory` | job uses "Pipeline script", nothing checked out | "Pipeline script from SCM" or a `git` checkout stage |
| `package javax.persistence does not exist` (and gson, elasticsearch) | `src/` and `pom.xml` came from different app versions | `src/` from upstream `hkhcoder/vprofile-project` branch `docker` |
| `java -jar target/` → `Invalid or corrupt jarfile` | a folder, and a WAR isn't runnable anyway | WARs run in Tomcat (the Docker image) |
| `Cannot connect to the Docker daemon` | `docker.sock` not mounted | recreate container with `-v /var/run/docker.sock:...` |
| `client version 1.29 is too old` | "Download from docker.com" installer = Docker 17.05 | Extract installer with docker-27.3.1.tgz |
| `docker: not found` (tool installed) | tool adds `bin/` that doesn't exist | `withEnv(["PATH+DOCKER=${tool 'docker'}"])` |
| `Tool type "dockerTool" does not have an install of "docker"` | Docker tool not saved | add it under Tools and click **Save** |
| `Scripts not permitted to use method ... Docker login` | `docker.login()` doesn't exist | shell `docker login --password-stdin`, or `docker.withRegistry` (don't approve the script) |
| `docker login -u  --password-stdin` / `Must provide --username` | `_USR`/`_PSW` used with a Secret text credential | use `$DOCKERHUB_CREDENTIALS` |
| `Cannot perform an interactive login from a non TTY device` | password variable empty | same as above |
| `access token has insufficient scopes` | Docker Hub token is read-only | token with **Read & Write** |
| `No plugin found for prefix 'sonar'` | Maven doesn't know the short name | full name `org.sonarsource.scanner.maven:sonar-maven-plugin:<ver>:sonar` |
| `Call to URL [http://localhost:9000/...] failed` | `localhost` = Jenkins container | Server URL `http://sonarqube:9000` |
| Quality Gate times out after 5 min, Sonar log `globalWebhooks=0` | no webhook | create webhook `http://jenkins:8080/sonarqube-webhook/` |
| "Invalid URL ... private network addresses" when creating the webhook | SonarQube webhook validation | add the `cicd` subnet to Allowed addresses |
| `Could not find credentials entry with ID 'github-creds'` | token created on GitHub only | add it in Jenkins, System → Global store |
| `Invalid username or token. Password authentication is not supported` | password field isn't a valid token | paste the full `github_pat_...` token |
| `Permission to ... denied` / 403 on push | token lacks write | Contents: **Read and write**, correct repo selected |
| ArgoCD Synced but **Progressing**, `kubectl` TLS timeout | minikube out of memory | section 10 |

Read the **first** error in the console log, not the last lines: later stages only say
"skipped due to earlier failure(s)". To grab the newest log from the terminal:

```bash
docker exec jenkins sh -c 'L=$(ls -td /var/jenkins_home/jobs/*/builds/[0-9]* | head -1); grep -nE "ERROR|FAIL" $L/log | head'
```

---

## 12. Daily commands

```bash
# start / stop the CI tools
docker start jenkins sonarqube
docker stop sonarqube                     # free ~2 GB before working with minikube

# Jenkins logs and shell
docker logs --tail 50 jenkins
docker exec -it jenkins bash

# back up everything Jenkins knows (jobs, credentials, plugins)
docker run --rm -v jenkins_home:/data -v "$PWD":/backup busybox tar czf /backup/jenkins_home.tgz -C /data .

# upgrade Jenkins (data stays in the volume)
docker pull jenkins/jenkins:lts-jdk21
docker stop jenkins && docker rm jenkins
# then the same "docker run" as in section 2
```

---

## 13. Known issues / TODO

- **Unit tests don't run.** Surefire finds the 5 test classes but runs 0 tests, so a
  green Test stage proves nothing yet, and SonarQube coverage is 0%.
- **SonarQube stages are commented out** (memory). Re-enable them before Docker Build
  so a failed Quality Gate blocks the push.
- **Build loop if you add a trigger.** The pipeline itself pushes a commit to GitHub.
  Today that is harmless: the job builds branch `jenkins` and the bot commit goes to
  `helm-branch`, and builds are manual. If the job ever builds `helm-branch`, or you
  add a webhook for all branches, every bot commit starts a new build. `[skip ci]` in
  the message is **not** honored by Jenkins by default; add an exclusion (Git plugin
  "Polling ignores commits with certain messages", or a branch filter).
- **Commit author.** Stage 9 uses `git config user.email` with a real address, which is
  public in the GitHub history. A GitHub noreply address
  (`<id>+Ahmed363-Essam@users.noreply.github.com`) keeps it private.
- **`docker-compose.yaml` no longer builds the app image.** It still uses context
  `./docker/app`; the Dockerfile now needs the repo root as context and a built WAR.
- **No image scan.** Add Trivy after Docker Build to check the image for CVEs.
- **Builds run on the controller.** Best practice is a separate build agent (VM, or
  Kubernetes pods with Kaniko) so the controller doesn't need `docker.sock`.
