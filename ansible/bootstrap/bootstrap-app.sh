#!/bin/bash
# Full bootstrap for app servers.
# The launch template user data only downloads and runs this file, so the logic
# can change here without creating a new launch template version.
set -euxo pipefail
exec > >(tee /var/log/nti-bootstrap.log) 2>&1
export DEBIAN_FRONTEND=noninteractive

REPO_URL="https://github.com/kassab-7/NTI-DevOps-GP.git"
BRANCH="main"

for attempt in 1 2 3 4 5; do
  apt-get update -y && break || sleep 15
done
apt-get install -y ansible git python3-boto3 python3-botocore python3-docker python3-cryptography

for attempt in 1 2 3; do
  ansible-pull -U "$REPO_URL" -C "$BRANCH" -d /opt/nti-ansible \
    -i ansible/inventory/prod/hosts_app.yml ansible/app.yml && break || sleep 30
done
