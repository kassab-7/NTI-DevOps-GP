#!/bin/bash
# Launch template user data: download the bootstrap script from the repository and run it.
curl --retry 5 --retry-delay 10 -fsSL https://raw.githubusercontent.com/kassab-7/NTI-DevOps-GP/main/ansible/bootstrap/bootstrap-app.sh | bash
