#!/usr/bin/env bash
# Mirror local Jenkins config backups to the off-host copy on box3-zoo.
#
# The source directory already applies retention (14 newest), so an exact
# rsync --delete mirror inherits rotation for free. Runs as root right after
# jenkins-config-backup.service via ExecStartPost; a failure here must not
# fail the local backup — check the journal for off-host sync errors.
#
# One-time provisioning (not automated here):
#   1. ssh keypair as root on box2-ci:
#        ssh-keygen -t ed25519 -N "" -C jenkins-backup-offhost@box2-ci \
#          -f /root/.ssh/jenkins_backup_offhost_ed25519
#   2. install the .pub line into ~qaguru/.ssh/authorized_keys on box3-zoo
#   3. mkdir -m 700 ~qaguru/backups/jenkins-offhost on box3-zoo
set -euo pipefail

SOURCE="/var/backups/jenkins-config/"
TARGET="qaguru@212.92.101.15:/home/qaguru/backups/jenkins-offhost/"
KEY="/root/.ssh/jenkins_backup_offhost_ed25519"

rsync -az --delete --timeout=120 \
  -e "ssh -i ${KEY} -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15" \
  "${SOURCE}" "${TARGET}"

echo "off-host mirror synced -> ${TARGET}"
