#!/bin/bash
# Run on the database server (through Session Manager):
#   curl -fsSL https://raw.githubusercontent.com/kassab-7/NTI-DevOps-GP/main/ansible/bootstrap/bootstrap-db.sh | sudo bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive

REPO_URL="https://github.com/kassab-7/NTI-DevOps-GP.git"
BRANCH="main"

apt-get update -y
apt-get install -y ansible git python3-boto3 python3-botocore python3-psycopg2

ansible-pull -U "$REPO_URL" -C "$BRANCH" -d /opt/nti-ansible \
  -i ansible/inventory/prod/hosts_db.yml ansible/db.yml
