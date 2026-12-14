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
6. Security groups `app-sg`, `db-sg`, `alb-sg` (in this order), then the VPC `nti-vpc` (this removes the subnets, route tables and Internet Gateway).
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

