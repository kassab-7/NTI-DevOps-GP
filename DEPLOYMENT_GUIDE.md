# Deployment Guide

## Task 1: Containerize the App

### Run the stack locally
1. Create the env file and edit the values:
   - copy .env.example to .env
   - set DB_HOST=db and choose a strong DB_PASSWORD
2. Start everything with one command:
   docker compose up -d --build
3. Check:
   curl localhost:3000/healthz
   curl localhost:3000/db-check

### Design decisions
- Gunicorn with 3 workers (WEB_CONCURRENCY): each worker serves one request at a time, so a few workers keep the app responsive while one waits on the DB.
- /healthz is used by the load balancer and container health checks. /db-check is used only for monitoring. If the load balancer used /db-check, a short DB outage would mark every instance unhealthy at once and cause a full outage.
- Non-root user, slim base image, requirements installed before copying code (build cache), .env excluded from the image and from Git.
- The DB volume (pgdata) keeps data across container restarts. The DB port is not published outside Docker.

### Evidence
(screenshots go here)
- docker compose ps
- /db-check returns 500 with the DB stopped, then 200 after restart (no app restart)
- Data survives docker compose down + up
- git status shows .env is not tracked
