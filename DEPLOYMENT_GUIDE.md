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

