# vprofile on AWS (Terraform + 5 EC2 instances)

This guide deploys the vprofile app on AWS with Terraform and sets up each server by hand.
It also records every problem hit along the way, with the symptom, the cause, the fix and how
to debug it.

For the local Vagrant version, see [README.md](README.md).

---

## Contents

1. [Architecture](#1-architecture)
2. [Servers and credentials](#2-servers-and-credentials)
3. [Deploy the infrastructure (Terraform)](#3-deploy-the-infrastructure-terraform)
4. [SSH access (bastion)](#4-ssh-access-bastion)
5. [Service setup](#5-service-setup), in this order:
   [db01 MariaDB](#51-db01--mariadb) →
   [mc01 Memcached](#52-mc01--memcached) →
   [rmq01 RabbitMQ](#53-rmq01--rabbitmq) →
   [app01 Tomcat + app](#54-app01--java-11-maven-tomcat-and-the-app) →
   [nginx01 Nginx](#55-nginx01--nginx-reverse-proxy)
6. [Issues and fixes](#6-issues-and-fixes)
7. [Debugging checklist](#7-debugging-checklist)
8. [Cost and teardown](#8-cost-and-teardown)

---

## 1. Architecture

```
                   Internet
                      │ :80 (HTTP), :22 (SSH)
          ┌───────────▼────────────┐   public subnet 10.0.1.0/24
          │ nginx01  10.0.1.10     │   Ubuntu 26.04, public IP
          │ reverse proxy + bastion│
          └───────────┬────────────┘
                      │ :8080
          ┌───────────▼────────────┐   private subnet 10.0.2.0/24 (no public IPs,
          │ app01    10.0.2.10     │   internet only outbound via NAT gateway)
          │ Tomcat 9 + vprofile    │   RHEL 10.2
          └──┬─────────┬────────┬──┘
       :3306 │  :11211 │  :5672 │
     ┌───────▼──┐ ┌────▼─────┐ ┌▼──────────┐
     │ db01     │ │ mc01     │ │ rmq01     │
     │ .2.20    │ │ .2.30    │ │ .2.40     │
     │ MariaDB  │ │ Memcached│ │ RabbitMQ  │   all RHEL 10.2
     └──────────┘ └──────────┘ └───────────┘
```

| Component | Purpose |
|---|---|
| VPC `10.0.0.0/16` | Isolated network |
| Public subnet + Internet Gateway | Only nginx01 lives here |
| Private subnet + NAT Gateway | Backends: no inbound from the internet, but can `dnf install` |
| `nginx_sg` | 80 and 22 from the internet |
| `backend_sg` | 8080 and 22 **only from nginx_sg**; 3306/11211/5672 only between backend servers; ICMP from inside the VPC |
| Route 53 private zone `vprofile.internal` | `db01`, `mc01`, `rmq01`, `app01`, `nginx01` A records |
| DHCP option set (`domain_name = vprofile.internal`) | Lets the **short** names (`db01`, ...) used in `application.properties` resolve |
| `tls_private_key` + `aws_key_pair` | SSH key, saved locally as `vprofile-lab-key.pem` (git-ignored) |

Requests flow **browser → nginx01:80 → app01:8080**, and the app talks to db01, mc01 and rmq01.

---

## 2. Servers and credentials

| Host | Private IP | OS / AMI | SSH user | Service | Port |
|---|---|---|---|---|---|
| nginx01 | 10.0.1.10 (+ public IP) | Ubuntu 26.04 `ami-05253e540604dbbae` | `ubuntu` | Nginx | 80 |
| app01 | 10.0.2.10 | RHEL 10.2 `ami-0854c9e11e58609b3` | `ec2-user` | Tomcat 9 (Java 11) | 8080 |
| db01 | 10.0.2.20 | RHEL 10.2 | `ec2-user` | MariaDB 10.11 | 3306 |
| mc01 | 10.0.2.30 | RHEL 10.2 | `ec2-user` | Memcached | 11211 |
| rmq01 | 10.0.2.40 | RHEL 10.2 | `ec2-user` | RabbitMQ 4.4 | 5672 |

Application credentials, which must match `src/main/resources/application.properties`:

| Service | User / password | Notes |
|---|---|---|
| MariaDB | `admin` / `admin123`, database `accounts` | |
| RabbitMQ | `test` / `test` | **Not** `guest`: `guest` only works from localhost ([issue 6.12](#612-site-shows-tomcat-404-app-fails-to-start-rabbitmq-guest-login-refused)) |
| App login | `admin_vp` / `admin_vp` | Seeded by `db_backup.sql` |

> These are lab passwords. Never reuse them anywhere real.

---

## 3. Deploy the infrastructure (Terraform)

### Prerequisites

- Terraform `>= 1.7`, AWS CLI v2.
- An **IAM access key** (not an EC2 key pair, see [6.4](#64-pasted-an-ec2-private-key-instead-of-an-iam-access-key)) for a user with
  `AmazonEC2FullAccess` and `AmazonRoute53FullAccess`.
- The region **must be `eu-north-1`**: our AWS Organization blocks EC2 everywhere else ([6.6](#66-ec2-explicit-deny-in-a-service-control-policy--only-eu-north-1-allowed)).

```bash
aws configure                 # access key ID + secret, region eu-north-1
aws sts get-caller-identity   # must print your real 12-digit account, NOT 000000000000
```

### Deploy

```bash
terraform init
terraform plan -out=tfplan    # review: 28 resources on first run
terraform apply tfplan
terraform output              # nginx public IP, private IPs, SSH commands
```

Files to keep local and **never commit** (already in `.gitignore`): `terraform.tfstate*`,
`vprofile-lab-key.pem`, `tfplan`, `*_override.tf`.
Commit `main.tf`, `.terraform.lock.hcl` and `.gitignore`.

> **Never change Terraform-managed resources in the AWS console.** The next `terraform apply`
> silently reverts them, and until then the console change can break things ([6.7](#67-ssh-to-a-private-server-connection-refused--timeout)).

### Optional: test locally with AWS Emulator (no cost, nothing real)

```bash
nohup aws-emulator -p 9297 > ~/.aws/emulator/9297.log 2>&1 &
( source ~/.aws/emulator/9297.env && terraform plan )   # ALWAYS in a subshell with the env file
```

You need a local `emulator_override.tf` (git-ignored) because of [6.3](#63-aws-emulator-ami-not-found-and-empty-availability-zone).
Emulator EC2 instances are **API records only**: you cannot SSH into them. Before going back
to real AWS, delete `emulator_override.tf` and `terraform.tfstate*`.

---

## 4. SSH access (bastion)

Only nginx01 has a public IP. You reach every other server **through** nginx01.

```bash
# nginx01
ssh -i vprofile-lab-key.pem ubuntu@<nginx-public-ip>

# a private server (swap the IP)
ssh -i vprofile-lab-key.pem \
  -o ProxyCommand="ssh -i vprofile-lab-key.pem -W %h:%p ubuntu@<nginx-public-ip>" \
  ec2-user@10.0.2.20
```

Shortcut: add this to `~/.ssh/config`, then run `ssh db01`:

```
Host nginx01
  HostName <nginx-public-ip>
  User ubuntu
  IdentityFile /full/path/to/vprofile-lab-key.pem

Host app01 db01 mc01 rmq01
  User ec2-user
  IdentityFile /full/path/to/vprofile-lab-key.pem
  ProxyJump nginx01
Match host app01
  HostName 10.0.2.10
Match host db01
  HostName 10.0.2.20
Match host mc01
  HostName 10.0.2.30
Match host rmq01
  HostName 10.0.2.40
```

---

## 5. Service setup

Order: **db01 → mc01 → rmq01 → app01 → nginx01**. The app needs all three backends to be up
before it can start.

On every RHEL server, first set the hostname. RabbitMQ in particular names its data after the
hostname:

```bash
sudo hostnamectl set-hostname <db01|mc01|rmq01|app01>
```

Verify private DNS works (from any server):

```bash
getent hosts db01 mc01 rmq01    # → 10.0.2.20 / .30 / .40
```

### 5.1 db01 – MariaDB

RHEL 10 ships **MariaDB** (MySQL-compatible). The Ubuntu `apt`/`ufw`/`auth_socket` steps in
[README.md](README.md) do **not** apply here.

```bash
sudo dnf install -y mariadb-server git
sudo systemctl enable --now mariadb
sudo mysql_secure_installation        # set a root password, answer Y to the rest
```

```sql
-- sudo mysql -u root -p
CREATE DATABASE accounts;
CREATE USER 'admin'@'%' IDENTIFIED BY 'admin123';
GRANT ALL PRIVILEGES ON accounts.* TO 'admin'@'%';
FLUSH PRIVILEGES;
```

```bash
# Import the initial data (role, user, user_role tables)
cd /tmp && git clone -b Master https://github.com/abdelrahmanonline4/sourcecodeseniorwr.git
sudo mysql -u root -p accounts < /tmp/sourcecodeseniorwr/src/main/resources/db_backup.sql
```

Verify:

```bash
sudo ss -ltnp | grep 3306                                         # 0.0.0.0:3306
# from app01:
mysql -h db01 -u admin -padmin123 accounts -e "SHOW TABLES;"      # needs: sudo dnf install -y mariadb
```

### 5.2 mc01 – Memcached

```bash
sudo dnf install -y memcached
sudo sed -i 's/^OPTIONS=.*/OPTIONS="-l 0.0.0.0 -U 0"/' /etc/sysconfig/memcached
sudo systemctl enable --now memcached
```

- `-l 0.0.0.0`: listen on the network so app01 can connect.
- `-U 0`: disable UDP. The app doesn't use it, and open UDP memcached is an amplification-attack vector.

> ⚠️ Do **not** also run `memcached -p 11211 -U 11111 -u memcached -d` by hand: it steals the
> port and the service fails ([6.8](#68-memcached-service-failed-address-already-in-use)). Use `systemctl` only.

Verify. Wait a few seconds first, because a crashing service can briefly show `active`:

```bash
sleep 5; systemctl is-active memcached; systemctl show memcached -p NRestarts
sudo ss -ltnp | grep 11211       # exactly ONE memcached process
```

### 5.3 rmq01 – RabbitMQ

RHEL 10 and EPEL 10 have no RabbitMQ, and RabbitMQ has no RHEL 10 builds yet, so use the
official **RHEL 9 (el9)** repos ([6.9](#69-rabbitmq-not-available-for-rhel-10)):

```bash
K=https://github.com/rabbitmq/signing-keys/releases/download/3.0
sudo tee /etc/yum.repos.d/rabbitmq.repo >/dev/null <<EOF
[rabbitmq-erlang]
name=RabbitMQ Erlang (el9)
baseurl=https://yum1.rabbitmq.com/erlang/el/9/\$basearch
        https://yum2.rabbitmq.com/erlang/el/9/\$basearch
repo_gpgcheck=1
gpgcheck=1
enabled=1
gpgkey=$K/cloudsmith.rabbitmq-erlang.E495BB49CC4BBE5B.key
       $K/rabbitmq-release-signing-key.asc

[rabbitmq-server]
name=RabbitMQ Server (el9 noarch)
baseurl=https://yum1.rabbitmq.com/rabbitmq/el/9/noarch
        https://yum2.rabbitmq.com/rabbitmq/el/9/noarch
repo_gpgcheck=1
gpgcheck=1
enabled=1
gpgkey=$K/cloudsmith.rabbitmq-server.9F4587F226208342.key
       $K/rabbitmq-release-signing-key.asc
EOF

sudo dnf install -y erlang rabbitmq-server
sudo systemctl enable --now rabbitmq-server

# Application user (guest cannot log in from other machines)
sudo rabbitmqctl add_user test test
sudo rabbitmqctl set_user_tags test administrator
sudo rabbitmqctl set_permissions -p / test ".*" ".*" ".*"
```

Verify:

```bash
sudo rabbitmqctl authenticate_user test test     # Success
sudo rabbitmq-diagnostics -q listeners           # port 5672 amqp
```

### 5.4 app01 – Java 11, Maven, Tomcat and the app

The app targets **Java 8** (Spring 4.2, jacoco 0.8.4), so build **and** run it on **Java 11**.
RHEL 10 only ships Java 21 and 25, so install **Eclipse Temurin 11** ([6.10](#610-java-11-not-available-on-rhel-10--low-memory)).

```bash
# 1 GB swap: t3.micro has only ~900 MB RAM
sudo dd if=/dev/zero of=/swapfile bs=1M count=1024 && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo "/swapfile none swap defaults 0 0" | sudo tee -a /etc/fstab

# Java 11 (Temurin) + build tools
sudo tee /etc/yum.repos.d/adoptium.repo >/dev/null <<'EOF'
[Adoptium]
name=Eclipse Adoptium (Temurin)
baseurl=https://packages.adoptium.net/artifactory/rpm/rhel/$releasever/$basearch
enabled=1
gpgcheck=1
gpgkey=https://packages.adoptium.net/artifactory/api/gpg/key/public
EOF
sudo dnf install -y temurin-11-jdk git maven wget

# Make Maven and login shells use Java 11 (see issue 6.11)
sudo sed -i 's|^JAVA_HOME=.*|JAVA_HOME=/usr/lib/jvm/temurin-11-jdk|' /etc/java/maven.conf
echo 'export JAVA_HOME=/usr/lib/jvm/temurin-11-jdk' | sudo tee /etc/profile.d/java_home.sh
```

**Tomcat 9:**

```bash
V=9.0.124; cd /tmp
wget https://archive.apache.org/dist/tomcat/tomcat-9/v$V/bin/apache-tomcat-$V.tar.gz \
     https://archive.apache.org/dist/tomcat/tomcat-9/v$V/bin/apache-tomcat-$V.tar.gz.sha512
sha512sum -c apache-tomcat-$V.tar.gz.sha512           # must print OK
tar xzf apache-tomcat-$V.tar.gz
sudo useradd --system --home-dir /usr/local/tomcat --shell /sbin/nologin tomcat
sudo mkdir -p /usr/local/tomcat && sudo cp -r apache-tomcat-$V/* /usr/local/tomcat/
sudo chown -R tomcat:tomcat /usr/local/tomcat

sudo tee /etc/systemd/system/tomcat.service >/dev/null <<'EOF'
[Unit]
Description=Apache Tomcat Web Application Container
After=network.target

[Service]
Type=forking
User=tomcat
Group=tomcat
Environment="JAVA_HOME=/usr/lib/jvm/temurin-11-jdk"
Environment="CATALINA_PID=/usr/local/tomcat/temp/tomcat.pid"
Environment="CATALINA_HOME=/usr/local/tomcat"
Environment="CATALINA_BASE=/usr/local/tomcat"
Environment="CATALINA_OPTS=-Xms256M -Xmx512M -server -XX:+UseParallelGC"
Environment="JAVA_OPTS=-Djava.awt.headless=true -Djava.security.egd=file:/dev/./urandom"
ExecStart=/usr/local/tomcat/bin/startup.sh
ExecStop=/usr/local/tomcat/bin/shutdown.sh
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now tomcat
```

No firewalld is needed: the security group already allows 8080 only from nginx01.

**Build and deploy the app.** Keep **one** source folder only ([6.12](#612-site-shows-tomcat-404-app-fails-to-start-rabbitmq-guest-login-refused)):

```bash
sudo mkdir -p /home/vagrant && cd /home/vagrant
sudo git clone -b Master https://github.com/abdelrahmanonline4/sourcecodeseniorwr.git
cd sourcecodeseniorwr
P=src/main/resources/application.properties
sudo sed -i -e 's|^jdbc.driverClassName=.*|jdbc.driverClassName=com.mysql.cj.jdbc.Driver|' \
            -e 's|^jdbc.username=.*|jdbc.username=admin|'   -e 's|^jdbc.password=.*|jdbc.password=admin123|' \
            -e 's|^rabbitmq.username=.*|rabbitmq.username=test|' -e 's|^rabbitmq.password=.*|rabbitmq.password=test|' $P
grep -E '^(jdbc|memcached|rabbitmq)\.' $P             # double-check before building

sudo bash -lc 'MAVEN_OPTS=-Xmx384m mvn clean install'  # BUILD SUCCESS, Tests run: 9, Failures: 0

sudo systemctl stop tomcat
sudo rm -rf /usr/local/tomcat/webapps/ROOT /usr/local/tomcat/webapps/ROOT.war
sudo cp target/vprofile-v2.war /usr/local/tomcat/webapps/ROOT.war
sudo chown tomcat:tomcat /usr/local/tomcat/webapps/ROOT.war
sudo systemctl start tomcat
```

Hostnames: `db01` and `db01.vprofile.internal` both work. `db01.vprofile` does **not** exist.

Verify. The app needs about 10–20 seconds to start:

```bash
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:8080/login        # 200
sudo grep -c "startup failed" /usr/local/tomcat/logs/catalina.out           # should not increase
```

### 5.5 nginx01 – Nginx reverse proxy

```bash
sudo apt update && sudo apt install -y nginx
sudo tee /etc/nginx/sites-available/vproapp >/dev/null <<'EOF'
upstream vproapp {
    server app01.vprofile.internal:8080;
}
server {
    listen 80;
    location / {
        proxy_pass http://vproapp;
    }
}
EOF
sudo rm -f /etc/nginx/sites-enabled/default
sudo ln -sf /etc/nginx/sites-available/vproapp /etc/nginx/sites-enabled/vproapp
sudo nginx -t && sudo systemctl restart nginx
```

Verify from your laptop:

```bash
curl -I http://<nginx-public-ip>/          # 302 → /login
curl -I http://<nginx-public-ip>/login     # 200
```

Then open it in a browser and log in as `admin_vp` / `admin_vp`.

---

## 6. Issues and fixes

Each entry: **Symptom → Cause → Fix → How to debug.**

### 6.1 Terraform code would not plan

| Symptom | Cause | Fix |
|---|---|---|
| Duplicate resource error | `aws_instance.db01` defined twice | Removed the copy |
| Instance launch fails | db01 IP `10.0.2.40` placed in the public subnet `10.0.1.0/24` | IPs must be inside their subnet's range; backends moved to the private subnet |
| `Cycle` error | `backend_sg` referenced its own ID in `security_groups` | Use `self = true` |
| Instances can't `dnf install` | No `egress` blocks. Terraform **removes** AWS's default allow-all egress | Added explicit `egress` 0.0.0.0/0 |
| Exposure + wasted NAT | Backends in the public subnet with public IPs and SSH open | Backends private, SSH only from `nginx_sg` |
| — | `tls`/`local` providers undeclared; `user_data_replace_on_change` with no `user_data` | Declared providers, removed the setting |

**Debug:** `terraform fmt -check && terraform validate`, then `terraform plan`.

### 6.2 `terraform plan` → `InvalidClientTokenId`

- **Symptom:** `api error InvalidClientTokenId: The security token included in the request is invalid`.
- **Cause:** `~/.aws/credentials` held an access key that AWS doesn't recognize. It had been set up for the local AWS Emulator, not real AWS.
- **Fix:** for real AWS, create a new **IAM access key** and run `aws configure`. For the emulator, run commands inside `( source ~/.aws/emulator/9297.env && ... )`.
- **Debug:**
  ```bash
  aws configure list            # which key and where it comes from (masked)
  env | grep ^AWS_              # env vars override the credentials file
  aws sts get-caller-identity   # 000000000000 = emulator; anything else = real AWS
  ```

### 6.3 AWS Emulator: AMI not found and empty Availability Zone

- **Symptom 1:** `collecting instance settings: couldn't find resource`.
  **Cause:** the emulator only has its own built-in Amazon Linux AMIs; real Ubuntu and RHEL IDs don't exist there.
- **Symptom 2:** `InvalidParameterValue: Invalid value '' for availabilityZone`.
  **Cause:** an emulator bug. The AWS provider sends an empty `Placement.AvailabilityZone`; real AWS ignores it, the emulator rejects it.
- **Fix:** a git-ignored `emulator_override.tf` that sets `ami` (a built-in AMI) and `availability_zone` for each instance. Terraform merges `*_override.tf` files over `main.tf`, so `main.tf` stays correct for real AWS.
- **Debug:**
  ```bash
  ( source ~/.aws/emulator/9297.env && aws ec2 describe-images --image-ids <ami> )
  TF_LOG=DEBUG TF_LOG_PATH=tf.log terraform apply ...   # see the exact API request
  ```

### 6.4 Pasted an EC2 private key instead of an IAM access key

- **Symptom:** a `-----BEGIN RSA PRIVATE KEY-----` block was offered as "the new key", but Terraform still failed.
- **Cause:** two different kinds of key:
  - **EC2 key pair** (`.pem`): SSH **into** a server.
  - **IAM access key** (`AKIA...` + secret): logs Terraform and the CLI **into the AWS account**.
- **Fix:** create the access key under IAM → Users → Security credentials → Access keys. **A private key that has been shared anywhere must be deleted and replaced.**
- **Rule:** never paste keys or secrets into chats, tickets or Git. Type them only into `aws configure`.

### 6.5 `UnauthorizedOperation` (no identity-based policy)

- **Symptom:** `not authorized to perform: ec2:DescribeImages because no identity-based policy allows ...`.
- **Cause:** the new IAM user had no permissions.
- **Fix:** attach `AmazonEC2FullAccess` and `AmazonRoute53FullAccess` to the lab user. These are broad, so use them for labs only.
- **Note:** `terraform plan` can still **pass** with missing permissions, because a plan for new resources makes few API calls. `apply` is where it fails.

### 6.6 EC2 explicit deny in a service control policy → only eu-north-1 allowed

- **Symptom:** `... with an explicit deny in a service control policy` in **every** region tried.
- **Cause:** the account belongs to an AWS Organization whose SCP denies EC2 except in `eu-north-1`. An explicit deny beats every allow, including the account's root user.
- **Fix:** set `region = "eu-north-1"` and AZ `eu-north-1a` in `main.tf`. The AMI IDs were already eu-north-1 IDs (they came from that console). **AMI IDs are different in every region.**
- **Debug:**
  ```bash
  for r in us-east-1 eu-north-1; do aws ec2 describe-vpcs --region $r >/dev/null && echo "$r OK"; done
  aws ec2 run-instances --dry-run --region eu-north-1 --image-id <ami> --instance-type t3.micro
  # DryRunOperation = allowed; UnauthorizedOperation = blocked
  ```
  The console URL also shows which region you're in (`?region=eu-north-1`).

### 6.7 SSH to a private server: `Connection refused` / timeout

**Part A: `ssh ec2-user@10.0.2.20` → `Connection refused`**
- **Cause:** `10.0.2.20` is a private VPC address and isn't reachable from a laptop. The packet went to the local VMware gateway, which refused it.
- **Fix:** always jump through nginx01 ([section 4](#4-ssh-access-bastion)).
- **Debug:** `ip route get 10.0.2.20` shows where your machine would send the packet.

**Part B: even through nginx01, every backend timed out**
- **Cause:** the backend SSH rule had been **edited in the AWS console** from "nginx_sg" to a single home IP `/32`. Private servers have no public IP, so nothing could reach them.
- **Fix:** `terraform plan` showed the drift, and `terraform apply` restored the rule from `main.tf`. To restrict SSH to your IP, change the **nginx** rule in `main.tf`, not the console.
- **Debug:**
  ```bash
  # from nginx01: is port 22 reachable on each backend?
  for h in app01 db01 mc01 rmq01; do timeout 5 bash -c "</dev/tcp/$h/22" && echo "$h ok" || echo "$h FAIL"; done
  aws ec2 describe-security-groups --region eu-north-1 --filters Name=group-name,Values=vprofile-lab-backend-sg
  terraform plan -refresh-only      # shows changes made outside Terraform
  ```

### 6.8 Memcached service failed: `Address already in use`

- **Symptom:** `systemctl status memcached` → `failed ... failed to listen on one of interface(s) 0.0.0.0: Address already in use`, exit status 71.
- **Cause:** a memcached started **by hand** (`memcached -p 11211 -U 11111 -u memcached -d`) already held port 11211, so the systemd service crashed on start. An earlier check reported `active` only because it ran in the split second before the crash.
- **Fix:** kill the manual process, then `sudo systemctl reset-failed memcached && sudo systemctl restart memcached`.
- **Debug:**
  ```bash
  sudo ss -ltnp | grep 11211                  # WHO owns the port (PID)
  ps -eo pid,ppid,args | grep [m]emcached     # PPID 1 + "-d" = manually daemonized
  sudo journalctl -u memcached -n 20          # service errors
  sleep 5; systemctl show memcached -p ActiveState -p NRestarts   # re-check after a delay
  ```

### 6.9 RabbitMQ not available for RHEL 10

- **Symptom:** `dnf list rabbitmq-server erlang` → no matching packages. RabbitMQ's `el/10` repo URLs return 404, and EPEL 10 doesn't have it either.
- **Fix:** use RabbitMQ's official **el9** repos with GPG checks on ([5.3](#53-rmq01--rabbitmq)). They install and run fine on RHEL 10. Switch to `el/10` once it's published.
- **Debug:**
  ```bash
  curl -s -o /dev/null -w "%{http_code}\n" https://yum1.rabbitmq.com/rabbitmq/el/10/noarch/repodata/repomd.xml
  sudo dnf repoquery --repofrompath=t,<repo-url> --disablerepo='*' rabbitmq-server
  ```

### 6.10 Java 11 not available on RHEL 10 + low memory

- **Symptom:** the original script's `dnf install java-11-openjdk` fails on RHEL 10 (only 21 and 25 exist).
- **Cause:** the app (Java 8 target, Spring 4.2, jacoco 0.8.4) isn't compatible with Java 21; jacoco 0.8.4 fails on it.
- **Fix:** install **Temurin 11** from the Adoptium repo. Also: t3.micro has about 900 MB RAM, so set `-Xmx512M` (not 1024M), add 1 GB swap, and use `MAVEN_OPTS=-Xmx384m`.
- **Version matrix:**

  | Tool | Version | Why |
  |---|---|---|
  | Java (build + Tomcat) | 11 (Temurin) | App targets Java 8; Java 21 breaks jacoco 0.8.4 |
  | Maven | 3.9.9 (RHEL package) | Works with Java 11 |
  | Tomcat | 9.0.x (latest, 9.0.124) | Tomcat 10+ is Jakarta EE and won't run this `javax` app. 9.0.75 has known security bugs |

### 6.11 `mvn` → `The JAVA_HOME environment variable is not defined correctly`

- **Cause:** RHEL's Maven reads `/etc/java/maven.conf`, which pointed at `/usr/lib/jvm/jre-21-openjdk`. That folder no longer existed after Temurin 21 was installed.
- **Fix:** set `JAVA_HOME=/usr/lib/jvm/temurin-11-jdk` in `/etc/java/maven.conf` and in `/etc/profile.d/java_home.sh`, then open a new shell.
- **Debug:**
  ```bash
  echo $JAVA_HOME; ls /usr/lib/jvm/
  grep -H JAVA_HOME /etc/java/maven.conf ~/.bashrc /etc/profile.d/* 2>/dev/null
  mvn -v              # shows which Java Maven actually uses
  ```
  `java -version` showing 21 is fine. Tomcat and Maven use their own `JAVA_HOME`.

### 6.12 Site shows Tomcat 404: app fails to start (RabbitMQ `guest` login refused)

- **Symptom:** `http://<nginx-ip>/` → `HTTP Status 404 – Not Found ... Apache Tomcat/9.0.124`.
- **Cause:** the WAR was built from a **second copy** of the source (`/home/vagrant/sourcecodeseniorwr`) whose `application.properties` used `rabbitmq.username=guest`. RabbitMQ only allows `guest` from localhost, so app01 got `ACCESS_REFUSED`. Spring's RabbitMQ listener failed, the whole app failed to start, and Tomcat (still running) returned 404.
- **Fix:** set `rabbitmq.username=test` / `rabbitmq.password=test`, rebuild and redeploy. Keep only **one** source folder.
- **How it was debugged, hop by hop:**

  | Step | Where | Command | Finding |
  |---|---|---|---|
  | 1 | laptop | `curl -I http://<nginx-ip>/` | 404 page footer says **Tomcat**, so nginx and the network are fine |
  | 2 | app01 | `ls -la /usr/local/tomcat/webapps/` and `curl localhost:8080/login` | WAR present, but 404 **locally** too, so the app isn't running |
  | 3 | app01 | `grep SEVERE /usr/local/tomcat/logs/catalina.out` | `Context [] startup failed due to previous errors` |
  | 4 | app01 | `grep "Caused by" /usr/local/tomcat/logs/localhost.*.log` | Last `Caused by:` → `ACCESS_REFUSED` from RabbitMQ |
  | 5 | app01 | `cat /usr/local/tomcat/webapps/ROOT/WEB-INF/classes/application.properties` | Running config uses `guest` |
  | 6 | app01 | `find / -name application.properties -path "*src/main/resources*"` + compare WAR sizes | The deployed WAR came from `/home/vagrant/...` |
  | 7 | rmq01 | `rabbitmqctl authenticate_user test test` | `test` works; `guest` is localhost-only |

- **Lessons:**
  - Read the error page **footer**: it tells you which server answered.
  - In Java stack traces, the **last** `Caused by:` is the real cause.
  - Check the config **inside the deployed app**, not only the source.
  - "Service is active" ≠ "app works": test the real URL.

---

## 7. Debugging checklist

Work **left to right** along the request path, one hop at a time:

| # | Where | Command | Tells you |
|---|---|---|---|
| 1 | laptop | `curl -I http://<nginx-ip>/` | Reachable? Which server answers (footer / `Server:` header)? |
| 2 | nginx01 | `sudo nginx -t`; `sudo tail /var/log/nginx/error.log` | Nginx config valid? Can it reach the upstream? |
| 3 | nginx01 | `curl -I http://app01:8080/login` | Tomcat reachable over the network (skips nginx) |
| 4 | app01 | `curl -I http://localhost:8080/login` | Tomcat answers locally (skips the network) |
| 5 | app01 | `systemctl status tomcat` | Tomcat process running? |
| 6 | app01 | `grep SEVERE /usr/local/tomcat/logs/catalina.out` | Did the app fail to deploy? |
| 7 | app01 | `grep "Caused by" /usr/local/tomcat/logs/localhost.*.log` | **The real reason**: read the last one |
| 8 | app01 | `cat /usr/local/tomcat/webapps/ROOT/WEB-INF/classes/application.properties` | The config actually running |
| 9 | app01 | `getent hosts db01 mc01 rmq01`; `timeout 3 bash -c '</dev/tcp/rmq01/5672' && echo open` | DNS and ports OK? |
| 10 | backends | `mysql -h db01 -u admin -padmin123 accounts` / `rabbitmqctl authenticate_user test test` / `systemctl status memcached` | Credentials and services OK on the far end? |

**Quick reading of results:**
- **nginx `502 Bad Gateway`:** check steps 2–5 (nginx can't reach Tomcat).
- **Tomcat `404` after a deploy:** check steps 6–8 (the app failed to start, usually config or a backend).
- **Timeouts:** check step 9, then the security groups (`terraform plan -refresh-only` for console drift).
- **A service shows `failed`:** run `journalctl -u <service> -n 30`, then `ss -ltnp | grep <port>` to see who owns the port.

---

## 8. Cost and teardown

While running, the main costs are:
- **NAT gateway:** about $1.10 a day, even when idle.
- **RHEL licence:** the RHEL "Hourly" AMIs add a fee per instance-hour.
- **Instances:** 5 × t3.micro.
- **Route 53:** the private zone is about $0.50 a month.

```bash
terraform destroy      # when you finish the lab
```

Don't delete `terraform.tfstate` before destroying, or Terraform loses track of what it created.
