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
