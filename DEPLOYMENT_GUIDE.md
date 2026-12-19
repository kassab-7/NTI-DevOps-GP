# Deployment Guide

## Task 1: Containerize the App

### Run the stack locally
1. Create the env file and edit the values:
   - copy `.env.example` to `.env`
   - set `DB_HOST=db` and choose a strong `DB_PASSWORD`
2. Start everything with one command: `docker compose up -d --build`
3. Check that the app responds on port 3000:
   - `curl localhost:3000/healthz`
   - `curl localhost:3000/db-check`

### Design decisions
- **Gunicorn with 3 workers** (`WEB_CONCURRENCY=3`): each worker serves one request at a time, so a few workers keep the app responsive while one waits on the DB. Rule of thumb: (2 x CPU cores) + 1.
- **Health checks:** `/healthz` is for the load balancer and container health checks. `/db-check` is for monitoring only. If the load balancer used `/db-check`, a short DB outage would mark every instance unhealthy at once and the platform would replace all of them, causing a full outage that does not fix the DB.
- **Image best practices:** slim base image, non-root user, requirements installed before copying the code (build cache), `--no-cache-dir`, and `.dockerignore` keeps `.env` and `.git` out of the image.
- **No secrets in Git or in the image:** configuration comes from environment variables (`.env` is in `.gitignore` and `.dockerignore`).
- **Data persistence:** the `pgdata` named volume keeps PostgreSQL data across container restarts. The DB port is not published, so only the app container can reach it.
- **Startup order:** the app waits for the DB health check (`depends_on: condition: service_healthy`).

### CI
`.github/workflows/ci.yml` runs on every push: ruff (Python lint), hadolint (Dockerfile lint) and a Docker image build.

### Evidence

**1. The stack starts with one command and the app answers on port 3000**

![compose up](docs/01-compose-up.png)

**2. /db-check returns 500 when the database is stopped**

![db stopped](docs/02-db-stopped.png)

**3. /db-check returns 200 again when the database is back (app not restarted)**

![db restored](docs/03-db-restored.png)

**4. Data survives docker compose down and up**

![data persists](docs/04-data-persists.png)

**5. No secrets committed (.env is not tracked and is ignored)**

![no secrets](docs/05-no-secrets.png)

**6. CI pipeline passing**

![ci](docs/06-ci-green.png)

---

## Task 2: AWS infrastructure (built from the Management Console)

Region: **eu-north-1 (Stockholm)**. Every resource below lives in this one region.

![architecture](docs/architecture.png)

### What was built

| Layer | Resource | Key settings |
|---|---|---|
| Network | VPC `nti-vpc` | `10.0.0.0/16`, DNS hostnames and resolution enabled |
| Network | 2 public subnets | `10.0.0.0/24` (eu-north-1a), `10.0.1.0/24` (eu-north-1b) |
| Network | 2 private subnets | `10.0.10.0/24` (eu-north-1a), `10.0.11.0/24` (eu-north-1b) |
| Network | Internet Gateway | attached to `nti-vpc`, used by the public route table |
| Network | NAT Gateway `nti-nat` | in public subnet 1a with an Elastic IP; both private route tables send `0.0.0.0/0` to it |
| Security | `alb-sg` | inbound 443 and 80 from `0.0.0.0/0` |
| Security | `app-sg` | inbound 443 from `alb-sg` only |
| Security | `db-sg` | inbound 5432 from `app-sg` only |
| IAM | Role `nti-app-role` | `AmazonSSMManagedInstanceCore` + inline policy `nti-app-access` (ECR pull for repo `nti-app` only, `ecr:GetAuthorizationToken`, `secretsmanager:GetSecretValue` for one secret only) |
| IAM | Role `nti-db-role` | `AmazonSSMManagedInstanceCore` |
| IAM | User `nti-ecr-push` | `AmazonEC2ContainerRegistryPowerUser`, used only to push the image, access key deleted afterwards |
| Secrets | Secret `nti/db-credentials` | keys `DB_USER`, `DB_PASSWORD`, `DB_NAME`, `DB_HOST` |
| Registry | ECR repository `nti-app` | private, image tag `v1` |
| TLS | ACM certificate | self-signed certificate imported into ACM |
| Compute | Launch template `nti-app-lt` | Ubuntu 24.04, `t3.micro`, `app-sg`, instance profile `nti-app-role`, IMDSv2 required, user data installs NGINX with HTTPS and `/healthz` |
| Compute | Auto Scaling group `nti-asg` | min 2 / desired 2 / max 4, both private app subnets, ELB health checks, grace period 300 s |
| Load balancing | Target group `nti-tg` | HTTPS 443, health check `GET /healthz` over HTTPS, healthy 2 / unhealthy 2, interval 15 s, timeout 5 s |
| Load balancing | ALB `nti-alb` | internet-facing, both public subnets, `alb-sg`; listener 443 (ACM certificate) forwards to `nti-tg`; listener 80 redirects to HTTPS with 301 |
| Database | EC2 `nti-db` | Ubuntu 24.04, `t3.micro`, private subnet 1a, `db-sg`, `nti-db-role`, no public IP, IMDSv2 required |
| Database | EBS volume `nti-db-data` | 8 GiB gp3, encrypted, separate from the root volume, attached to `nti-db` (formatted and mounted in Task 3) |

### Build steps (console)

1. **VPC**: VPC console, *Create VPC*, *VPC and more*. Name `nti`, CIDR `10.0.0.0/16`, 2 AZs, 2 public and 2 private subnets with the CIDRs above, NAT gateways *None*, VPC endpoints *None*, DNS hostnames and resolution on.
   ![vpc preview](docs/t2-01-vpc-preview.png)
2. **Security groups** (in `nti-vpc`): create `alb-sg`, then `app-sg` (source `alb-sg`), then `db-sg` (source `app-sg`). Sources are security groups, not IP ranges, so new instances are accepted automatically.
   ![security groups](docs/t2-02-security-groups.png)
3. **Secrets Manager**: *Store a new secret*, type *Other*, the four keys above, name `nti/db-credentials`, rotation off.
4. **ECR**: create the private repository `nti-app`, then log in, build, tag and push `v1` from a workstation with an IAM user that can only push to ECR.
   ![ecr image](docs/t2-03-ecr-image.png)
5. **IAM roles**: `nti-app-role` and `nti-db-role` as in the table (trusted entity: EC2).
6. **Certificate**: create a self-signed certificate with `openssl req -x509 -newkey rsa:2048 -nodes -days 365`, then *ACM, Import a certificate*. The private key is never stored in the repository.
   ![acm](docs/t2-04-acm.png)
7. **NAT Gateway**: create `nti-nat` in public subnet 1a with a new Elastic IP, then add `0.0.0.0/0` to it in both private route tables.
   ![nat](docs/t2-05-nat.png)
8. **Launch template** `nti-app-lt` with the settings in the table and the user data below.
9. **Target group** `nti-tg`, then **ALB** `nti-alb` with the two listeners, then **Auto Scaling group** `nti-asg` attached to `nti-tg`.
   ![alb and target group](docs/t2-06-targets-healthy.png)
10. **Database server**: launch `nti-db`, then create the encrypted 8 GiB gp3 volume `nti-db-data` in the same AZ and attach it.

User data used in Task 2 (a temporary page so the load balancer has something healthy to check; the real app is deployed in Task 3):

```bash
#!/bin/bash
set -eux
apt-get update -y
apt-get install -y nginx openssl
mkdir -p /etc/nginx/tls
openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
  -subj "/CN=$(hostname)" \
  -keyout /etc/nginx/tls/app.key -out /etc/nginx/tls/app.crt
chmod 600 /etc/nginx/tls/app.key
cat > /etc/nginx/sites-available/default <<'EOF'
server {
  listen 443 ssl default_server;
  ssl_certificate     /etc/nginx/tls/app.crt;
  ssl_certificate_key /etc/nginx/tls/app.key;
  default_type text/plain;
  location = /healthz { return 200 "OK\n"; }
  location / { return 200 "hello from $hostname\n"; }
}
EOF
systemctl restart nginx
```

### Evidence

**HTTPS through the load balancer returns a healthy response, and HTTP redirects to HTTPS**

```
curl -I http://<alb-dns>/             -> 301, Location: https://<alb-dns>:443/
curl -k https://<alb-dns>/healthz     -> OK
```

![https](docs/t2-07-curl-https.png)

**Instances are spread across two Availability Zones** (responses alternate between `ip-10-0-10-x` in eu-north-1a and `ip-10-0-11-x` in eu-north-1b)

![two azs](docs/t2-08-two-azs.png)

**Terminating an instance causes an automatic replacement that becomes healthy.** One instance was terminated, `/healthz` kept answering from the other one, and the Auto Scaling group launched a replacement on its own.

![asg activity](docs/t2-09-asg-activity.png)
![targets healthy again](docs/t2-10-targets-after.png)

**App servers and the database have no direct route from the internet.** They have no public IP, sit in private subnets, and their security groups only accept traffic from the load balancer (app) and from the app servers (database).

![private instances](docs/t2-11-no-public-ip.png)

**Access for troubleshooting without opening ports:** Session Manager (no SSH, port 22 is not open anywhere).

![session manager](docs/t2-12-ssm.png)

### Tear down (reverse order)

1. Auto Scaling group `nti-asg` (delete; this terminates its instances).
2. Load balancer `nti-alb` (delete listeners with it), then target group `nti-tg`.
3. Launch template `nti-app-lt`.
4. EC2 instance `nti-db`, then the EBS volume `nti-db-data` (it is a separate volume and stays after the instance is gone, so it must be deleted by hand).
5. NAT Gateway `nti-nat`, wait until it shows *Deleted*, then release its Elastic IP.
6. Security groups `db-sg`, `app-sg`, `alb-sg` (in this order), then the VPC `nti-vpc` (this removes the subnets, route tables and Internet Gateway).
7. ECR repository `nti-app` (delete with its images).
8. Secrets Manager secret `nti/db-credentials` (the console schedules deletion; set the shortest recovery window).
9. ACM certificate.
10. IAM: roles `nti-app-role` and `nti-db-role`, policy `nti-app-access`, user `nti-ecr-push` (delete its access keys first).

Final check after the teardown: EC2 Instances, Volumes, Load Balancers, NAT gateways, Elastic IPs and VPCs are all empty in eu-north-1 (screenshots in the final evidence section).


### Application running in the browser through the public DNS name

The load balancer answers on HTTPS at its public DNS name. The browser shows "not secure" because the certificate is self-signed, which the task allows.

![browser](docs/t2-13-browser.png)

### Why each AWS resource was used

| Resource | Why it is used | Trade-off or alternative |
|---|---|---|
| Own VPC `nti-vpc` (`10.0.0.0/16`) | A dedicated, isolated network where we decide what is public and what is private. The default VPC has only public subnets. A /16 leaves room to add subnets later. | None needed for this size. |
| Two Availability Zones | Two separate data centers. If one fails, the other keeps serving. The load balancer and the Auto Scaling group both need at least two. | A third AZ would add resilience and cost. |
| Public subnets | Hold only what must face the internet: the load balancer and the NAT Gateway. | None. |
| Private subnets | Hold the app servers and the database. They have no route from the internet, so nothing can connect to them directly. | The database shares the private subnets with the app. Isolation between the two is done with security groups. Separate database subnets would be the next step. |
| Internet Gateway | The door between the public subnets and the internet. The load balancer needs it to receive traffic. | Required. |
| NAT Gateway `nti-nat` | Lets private instances go out (install packages, reach ECR and Secrets Manager) without letting anything come in. | One NAT keeps cost low, but the private subnet in the other AZ depends on a NAT in eu-north-1a. Production would use one per AZ. VPC endpoints are another option. |
| Security groups `alb-sg` -> `app-sg` -> `db-sg` | Each layer accepts traffic only from the layer in front of it, by security group, not by IP. New instances from the Auto Scaling group are accepted automatically. No SSH port is open anywhere. | None. |
| Application Load Balancer `nti-alb` | The single public entry point. It ends TLS, checks instance health, spreads requests across both AZs, and redirects HTTP to HTTPS. It works at layer 7, which is what the redirect needs. | A Network Load Balancer would be faster but cannot redirect HTTP to HTTPS. |
| Target group `nti-tg` with HTTPS health check on `/healthz` | The list of servers behind the load balancer. `/healthz` only says "the process is up", so a short database problem does not take every server out of rotation. HTTPS to the servers keeps traffic encrypted inside the VPC. | None. |
| Certificate in ACM (imported, self-signed) | Gives the load balancer a certificate for HTTPS at no cost. The task allows self-signed. | A real deployment would use a certificate from a public CA for a real domain. |
| Launch template `nti-app-lt` | A fixed, repeatable definition of an app server, so every instance is built the same way. IMDSv2 is required to protect instance credentials from SSRF attacks. There is no key pair because we never use SSH. | None. |
| Auto Scaling group `nti-asg` (2 / 2 / 4) | Keeps two servers running across two AZs and replaces any that fail. ELB health checks mean it replaces a server whose app is down, not only a server whose VM is down. The 300 s grace period covers the boot and install time. | No scaling policy yet; capacity is fixed at 2. |
| `t3.micro` instances | Enough for NGINX and a small Flask app, and the cheapest suitable size. | Larger sizes for real load. |
| Database on EC2 `nti-db` | Task 3 requires Ansible to install and configure PostgreSQL, create the database and user, restrict connections to the app servers, take backups and restore them. That needs a server we control. | RDS would be simpler to run (managed backups, Multi-AZ) but would remove most of the configuration work this project is about. |
| Separate encrypted EBS volume `nti-db-data` | The data lives apart from the server. If the instance is lost, the volume (set not to delete on termination) can be attached to a new one. Encryption protects data at rest. | A single volume is not redundant; backups to S3 (Task 3) cover that. |
| Secrets Manager `nti/db-credentials` | Keeps database credentials out of the code, the image and Git. Servers read them at run time, and only the app role can read this one secret. | None. |
| IAM roles `nti-app-role` and `nti-db-role` | Servers get permissions through roles, so there are no access keys on any server. Each role has only what that server needs (ECR pull for one repository, one secret, Session Manager). | None. |
| ECR repository `nti-app` | A private registry in the same region, protected by IAM, from which the servers pull the image. Versions are tagged (`v1`) instead of `latest`, so we know what runs and can roll back. | Docker Hub would be public or rate limited. |
| Session Manager (SSM) | Gives access to the servers for troubleshooting without opening port 22, without key pairs and without public IPs. Access is controlled and logged by IAM. | None. |
| IAM user `nti-ecr-push` | A narrow identity used only to push the image from a workstation. Its access key is deleted when the work is finished. | In a pipeline a role would be used instead of a user. |


---

## Task 3: Configuration management with Ansible

All server configuration lives in the `ansible/` folder of this repository. Nothing is configured by hand: every server (app and database) is built from the same playbooks, and running them again changes nothing.

### How servers configure themselves

```
New app instance (Auto Scaling group)
  -> launch template user data (2 lines)
     -> downloads ansible/bootstrap/bootstrap-app.sh from this repository
        -> installs Ansible, then runs ansible-pull against this repository
           -> roles: common, hardening, secrets, docker, tls, nginx, app
```

The database server is configured with one command from a Session Manager shell:

```
curl -fsSL https://raw.githubusercontent.com/kassab-7/NTI-DevOps-GP/main/ansible/bootstrap/bootstrap-db.sh | sudo bash
```

`ansible-pull` was chosen because the Auto Scaling group creates servers at any time, so each new server has to configure itself. There is no control machine and no SSH.

### Repository layout

```
ansible/
  app.yml                 playbook for app servers
  db.yml                  playbook for the database server
  inventory/
    prod/  hosts_app.yml  hosts_db.yml  group_vars/{all,app,db}.yml
    dev/   (same structure, different values)
  roles/
    common  hardening  secrets  docker  tls  nginx  app  postgres  backup
  bootstrap/
    user-data-app.sh      (launch template user data)
    bootstrap-app.sh      (full app bootstrap)
    bootstrap-db.sh       (database bootstrap)
```

Variables are separated by environment (`inventory/prod`, `inventory/dev`) and by server group (`group_vars/all.yml`, `app.yml`, `db.yml`). The version of the app that runs is one variable, `app_image_tag`.

### What each role does

| Role | What it configures |
|---|---|
| `common` | base packages, one-time package update, time sync (chrony), journald retention (14 days, 200 MB) |
| `hardening` | SSH without passwords or root login, host firewall (UFW) allowing only the ports the role needs, automatic security updates (unattended-upgrades) |
| `secrets` | reads the database credentials from AWS Secrets Manager with the instance role |
| `docker` | Docker with log rotation (10 MB x 3 files per container) |
| `tls` | private key (root only, mode 600) and self-signed certificate |
| `nginx` | HTTPS reverse proxy to the app, TLS 1.2 and 1.3 only, security headers, rate limiting, HTTP redirect, log retention |
| `app` | environment file from the secret (mode 600), pulls the image from ECR, systemd service that restarts on failure and on boot, waits for the health check |
| `postgres` | formats and mounts the separate EBS volume, installs PostgreSQL on it, allows only the app servers (password and TLS), creates the app user and database |
| `backup` | daily backup to S3, restore script, systemd timer |

### Security choices

- **Secrets:** read from Secrets Manager at run time. Tasks that touch them use `no_log`, and the file task hides its diff. The environment file is `root:root 600`. The Ansible logs were checked and contain no password.
- **TLS on the servers:** only TLS 1.2 and 1.3 with forward-secret AEAD ciphers, HSTS and other security headers, no server version in responses, and the private key readable by root only.
- **Host hardening:** SSH password login and root login are disabled (servers are reached with Session Manager), the firewall denies everything inbound except the role's ports, security updates install automatically.
- **Database access:** PostgreSQL accepts only the app user, from the app subnets, over TLS with a SCRAM password. The app user is not a superuser, and the default right of everyone to connect to the database is removed.
- **Logs:** NGINX logs rotate with a 14 day retention, container logs rotate at 10 MB x 3, and the journal is limited to 14 days and 200 MB.

### Database server

- **Separate persistent volume:** the 8 GiB encrypted EBS volume is formatted and mounted at `/var/lib/postgresql` by Ansible, and mounted again on every reboot. PostgreSQL's data directory is on that volume.
- **Backups:** a systemd timer runs `nti-pg-backup` every day at 02:00. It dumps the database and uploads it to an S3 bucket (server-side encrypted). The instance role can only write and read under `db-backups/` in that bucket.
- **Restore:** `nti-pg-restore` downloads the newest backup (or a chosen one) and restores it. It was tested: data was written, backed up, then dropped, then restored.

![database run twice, second run changed=0](docs/t3-01-idempotent-db.png)
![data on the separate volume, app user without special privileges](docs/t3-02-db-volume.png)
![backup file in S3](docs/t3-03-backup-in-s3.png)
![backup created](docs/t3-04-backup-created.png)
![restore brings the data back](docs/t3-05-restore.png)
![server reboot: volume remounted, data still there](docs/t3-06-reboot.png)

### Database access control

The database only accepts the app user, from the app subnets, over TLS with a password. This was tested three ways:

- From the database server itself (`127.0.0.1`), the connection is rejected before any password is asked: `no pg_hba.conf entry for host "127.0.0.1"` (with and without encryption).
- From an app server **without TLS**, the connection is rejected: `no pg_hba.conf entry ... no encryption`.
- From an app server **with TLS but a wrong password**, the connection is accepted and authentication fails: `password authentication failed for user "appuser"`.

![connection from outside the app subnets is rejected](docs/t3-22-db-rejects-other.png)
![connection without TLS is rejected, wrong password is refused](docs/t3-23-db-rejects-unencrypted.png)

### App servers

![first Ansible run on an app server](docs/t3-07-app-first-run.png)
![the app in the browser through the public DNS name](docs/t3-08-app-browser.png)
![/db-check: the app reaches the database](docs/t3-09-db-check.png)
![second run on an app server: changed=0](docs/t3-10-idempotent-app.png)
![hardening: SSH, firewall, updates, time](docs/t3-11-hardening.png)
![TLS versions and ciphers, key permissions](docs/t3-12-tls.png)
![TLS settings in the NGINX config, env file permissions, no password in logs](docs/t3-13-config-secrets.png)
![the app service restarts by itself after its container is killed](docs/t3-14-service-restart.png)

### Self-healing

An instance was terminated while requests were sent every second. The Auto Scaling group launched a replacement, and the replacement configured itself with Ansible without any manual step (51 tasks, 0 failed, only TLS 1.2 and 1.3 enabled).

Observed behaviour, stated as it happened: terminating an instance abruptly makes the load balancer keep sending some requests to it until two health checks fail (about 30 seconds), so a few requests in that window got no answer. The other instance kept serving, and the application stayed available overall. Planned replacements, such as a deployment, do not have this gap because the new instance is started and healthy before the old one is removed (next section).

![Auto Scaling activity: terminate and launch](docs/t3-15-selfheal-activity.png)
![request monitor during the termination](docs/t3-15b-selfheal-monitor.png)
![the replacement server, configured by Ansible](docs/t3-16-selfheal-new-server.png)

### Zero-downtime deployment

A new version is deployed in four steps, all from Git and the console:

1. Build and push the new image to ECR with a new tag (`v2`).
2. Change one variable in the repository: `app_image_tag: v2` in `ansible/inventory/prod/group_vars/app.yml`.
3. Start an Auto Scaling **instance refresh** with *skip matching* turned off (the other settings are in the screenshot below).
4. Each new server starts, configures itself with Ansible (which now pulls `v2`), and joins the load balancer. Only when it is healthy is an old server removed, and the load balancer drains its connections first, so the capacity never drops.

The change that was deployed: the home page text became `Welcome to the Python App! (v2)`.

**A mistake worth recording.** The first instance refresh reported *Successful* but replaced nothing. The *skip matching* option was on, and the running servers already used the latest launch template, so the refresh skipped all of them. It was caught because the app still answered with the old text, and on a server the container was still `nti-app:v1` and the server had been up for 1 day 20 hours. The refresh was started again with *skip matching* off, and this time the servers were replaced.

**Result.** The request monitor (one request every two seconds) shows the old and the new text mixed for about half a minute while the servers changed, then only `(v2)`.

![request monitor during the deployment](docs/t3-17-deploy-monitor.png)

Two requests in the monitor got no answer (`000`, a timeout on the client side). The load balancer's own metrics for the same period do not show them as errors: the request count shows traffic during the whole deployment, while the metrics for 5XX responses, 502 responses and failed connections to the servers have no data, and these metrics are only reported when their value is not zero. Timeouts of the same kind also appeared in an earlier monitor run while no deployment was happening, which points to the connection of the machine running the monitor. That is the most likely explanation, but it was not proven.

![load balancer request count during the deployment](docs/t3-18a-alb-requests.png)
![load balancer error metrics during the same period: no data](docs/t3-18b-alb-errors.png)
![instance refresh settings and result](docs/t3-19-instance-refresh.png)
![the new version answers through the load balancer](docs/t3-20-v2-live.png)
![both servers healthy after the deployment](docs/t3-21-targets-after-deploy.png)

### Running only part of the configuration

Every role is tagged, so one part can be run on its own:

```
sudo ansible-pull -U https://github.com/kassab-7/NTI-DevOps-GP.git -C main -d /opt/nti-ansible \
  -i ansible/inventory/prod/hosts_app.yml ansible/app.yml --tags nginx
```

Available tags on app servers: `common`, `hardening`, `docker`, `tls`, `nginx`, `app` (also `deploy`). On the database server: `common`, `hardening`, `postgres`, `backup`. Adding `--check --diff` shows what would change without changing it.

![running only the nginx part](docs/t3-24-tags-nginx.png)
![check mode with diff](docs/t3-25-check-diff.png)

### Quality checks

`ansible-lint` runs in the CI pipeline on every push (`lint-ansible` job), together with the ruff, hadolint and Docker build checks from Task 1.

---

## Design decisions

Each decision lists what was chosen, why, and what the alternative would have been.

### Task 1: the container

| Decision | Why | Alternative |
|---|---|---|
| Gunicorn with 3 workers, not the Flask development server | The development server is not meant for real traffic. Each worker serves one request at a time, so a few workers keep the app responsive while one waits on the database. | More workers on bigger instances. |
| `/healthz` for the load balancer, `/db-check` for monitoring only | If the load balancer used `/db-check`, a short database problem would mark every server unhealthy at once and the platform would replace all of them, which turns a small problem into a full outage and does not fix the database. | A single health endpoint. |
| Non-root user, slim image, dependencies copied before the code | Smaller attack surface, and faster rebuilds because dependency layers are cached. | None. |
| Configuration only through environment variables, `.env` ignored by Git and Docker | No secrets in the image or in the repository. | A secrets manager on a laptop. |
| PostgreSQL data in a named volume, database port not published | Data survives container restarts and only the app container can reach the database. | A bind mount. |

### Task 2: the AWS infrastructure

The reason for each resource is in the table "Why each AWS resource was used". The main design decisions were:

- **Three layers with security groups that reference each other** (load balancer, app, database). Each layer accepts traffic only from the layer in front of it, and new instances are accepted automatically.
- **Private subnets for the app and the database**, with a NAT Gateway for outbound access only. Nothing in the private subnets can be reached from the internet, and there is no SSH: Session Manager is used for troubleshooting.
- **Self-signed certificate imported into ACM**, as the task allows. A real deployment would use a certificate from a public authority for a real domain.
- **Database on EC2 with a separate encrypted EBS volume**, not RDS. Task 3 requires configuring PostgreSQL with Ansible (user, database, access rules, backups, restore), which needs a server we control. RDS would be easier to operate (managed backups, Multi-AZ).
- **Instance profiles instead of access keys** on every server, with least-privilege policies (one ECR repository, one secret, one S3 prefix).

### Task 3: configuration management

| Decision | Why | Alternative |
|---|---|---|
| `ansible-pull` run by the instance itself at first boot | Auto Scaling creates servers at any time, so each new server must configure itself. There is no control machine to maintain and no SSH. | A pre-built image (Packer): faster boot, but every change needs a new image. Or Ansible over Session Manager from a control host: more moving parts. |
| Launch template user data is only two lines and downloads the bootstrap script from the repository | A long script in user data was copied wrongly once and broke a launch. A short loader cannot be damaged that way, and the bootstrap logic changes through Git instead of through new template versions. | Full script inside user data. |
| App version is one variable (`app_image_tag`) in the repository | A deployment is a normal Git change that is reviewed and can be reverted. | Editing servers directly. |
| Deployments with an Auto Scaling **instance refresh** that starts new servers before removing old ones (minimum healthy 100%) | The new servers are created, configured and healthy before the old ones are removed, and the load balancer drains the old ones. The capacity never drops. | Updating the container in place on each server: that restarts the app and drops requests. A blue/green setup with two load balancer target groups would also work but needs more infrastructure. |
| Database credentials read from Secrets Manager by the instance role, with `no_log` | The secret never appears in the repository, in the logs or in the Ansible output. | Ansible Vault: needs a vault password to be delivered to every server. |
| PostgreSQL `hostssl` rules with SCRAM passwords, restricted to the app subnets | Connections must be encrypted and come from the app servers only. The network (security group) and the database (`pg_hba.conf`) both enforce it. | `host` rules without TLS. |
| First-run package update only, then unattended security updates | Running `apt upgrade` on every Ansible run reports changes and breaks idempotency. Unattended-upgrades keeps security patches coming. | A scheduled maintenance playbook. |
| Backups to S3 with a systemd timer and a restore script that was tested | Backups on the database server would be lost with it. A backup that was never restored is not proven. | Snapshots of the EBS volume. |

### Known limitations

- **One NAT Gateway** is a single point of failure for outbound access from the other Availability Zone. One per zone would double the cost.
- **The database is a single server.** If it fails, the app cannot reach it until it is replaced. The data survives on the separate volume and in the backups, but there is no automatic failover.
- **The database address in the secret is its private IP.** If the database server is replaced, that value has to be updated (private DNS would remove this step).
- **Abrupt termination of an app server** leaves a window of about 30 seconds in which some requests get no answer, until the load balancer's health check notices. This is shown in the self-healing test.
- **TLS between the load balancer and the servers uses a self-signed certificate** (the load balancer does not verify it) and the browser warning comes from the same self-signed certificate on the load balancer.
- **The Ansible repository is public**, so servers can clone it without credentials. For a private repository a deploy token would be stored in Secrets Manager.

### What I would do with more time

Terraform for the infrastructure, a second NAT Gateway, database replication with automatic failover (or RDS), a real domain with a public certificate, centralised logs and alarms in CloudWatch, and a pipeline that builds, tests and pushes the image and then starts the instance refresh.


---

## Teardown: everything was deleted

All AWS resources created for Tasks 2 and 3 were deleted in the reverse order of how they were built. This is the order that was actually used, with a screenshot after each step.

| # | Resource | Notes | Evidence |
|---|---|---|---|
| 1 | Auto Scaling group `nti-asg` | deleting it terminates its instances | ![](docs/t3-30-asg-deleted.png) ![](docs/t3-31-instances-terminating.png) |
| 2 | Load balancer `nti-alb` | its listeners are deleted with it | ![](docs/t3-32-alb-deleted.png) |
| 3 | Target group `nti-tg` | only possible after the load balancer is gone | ![](docs/t3-33-tg-deleted.png) |
| 4 | Launch template `nti-app-lt` | all 3 versions | ![](docs/t3-34-lt-deleted.png) |
| 5 | EC2 instance `nti-db` | | ![](docs/t3-35-all-instances-terminated.png) |
| 6 | EBS volume `nti-db-data` | kept on purpose after the instance was deleted (delete on termination was off), so it was deleted by hand | ![](docs/t3-36-volumes-deleted.png) |
| 7 | NAT Gateway `nti-nat` | | ![](docs/t3-37-nat-deleted.png) |
| 8 | Elastic IP | an Elastic IP that is not attached is still charged, so it was released | ![](docs/t3-38-eip-released.png) |
| 9 | Security groups `db-sg`, `app-sg`, `alb-sg` | **in this order**: a group cannot be deleted while another group's rule still refers to it (`app-sg` refers to `alb-sg`, `db-sg` refers to `app-sg`) | ![](docs/t3-39-sgs-deleted.png) |
| 10 | VPC `nti-vpc` | removes its subnets, route tables and Internet Gateway | ![](docs/t3-40-vpc-deleted.png) |
| 11 | ECR repository `nti-app` | with the images `v1` and `v2` | ![](docs/t3-41-ecr-deleted.png) |
| 12 | Secret `nti/db-credentials` | Secrets Manager does not delete a secret immediately: it is scheduled for deletion after the shortest waiting period (7 days) | ![](docs/t3-42-secret-deleted.png) |
| 13 | ACM certificate | | ![](docs/t3-43-acm-deleted.png) |
| 14 | S3 bucket for backups | the bucket was emptied first, then deleted | ![](docs/t3-44-s3-deleted.png) |
| 15 | IAM roles `nti-app-role` and `nti-db-role`, user `nti-ecr-push` (its access key first) | | ![](docs/t3-45-iam-roles-clean.png) ![](docs/t3-45-iam-user-clean.png) |

The access key that was used to push the images from a workstation was deleted, and the local AWS credentials file on that workstation was removed.

**Final check.** The EC2 dashboard shows no instances, volumes, load balancers or Elastic IPs in eu-north-1, and the only VPC left is the default one that every account has.

![EC2 dashboard after the teardown](docs/t3-46-ec2-dashboard-empty.png)

