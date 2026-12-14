#!/usr/bin/env bash
# Backup recovery-critical Jenkins controller configuration.
#
# Deliberately excludes build history, workspaces, artifacts, logs and caches:
# this backup restores job definitions, folder structure, node definitions,
# credentials (secrets/ + credentials.xml), security realm, users and the
# plugin version manifest. Build artifacts are reproducible; configuration is not.
#
# Runs as root from systemd (jenkins-config-backup.timer) or manually:
#   sudo /var/docker-compose-config/bin/backup-jenkins-config.sh
set -euo pipefail

JENKINS_HOME="${JENKINS_HOME:-/var/jenkins_home}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/jenkins-config}"
RETENTION="${BACKUP_RETENTION:-14}"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run as root (systemd service or sudo)" >&2
  exit 1
fi
if [[ ! -d "${JENKINS_HOME}" ]]; then
  echo "Missing ${JENKINS_HOME}" >&2
  exit 1
fi

ts="$(date -u +%Y%m%dT%H%M%SZ)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

cd "${JENKINS_HOME}"
{
  # Root-level plugin/realm/credentials configuration and key material.
  find . -maxdepth 1 -type f \( -name '*.xml' -o -name '*.key' -o -name '*.enc' \)
  # Master key + credential encryption keys — without these credentials.xml is useless.
  [[ ! -d secrets ]] || find secrets -type f
  # User accounts and API token metadata.
  [[ ! -d users ]] || find users -type f
  # Inbound agent node definitions.
  [[ ! -d nodes ]] || find nodes -type f -name config.xml
  # Custom init hooks, if any.
  [[ ! -d init.groovy.d ]] || find init.groovy.d -type f
  # Job and folder definitions at any nesting depth. Build records use
  # build.xml, not config.xml, so history is not matched here.
  [[ ! -d jobs ]] || find jobs -type f -name config.xml
  [[ ! -d jobs ]] || find jobs -type f -name nextBuildNumber
} | sort -u >"${tmp}/files.list"

count="$(wc -l <"${tmp}/files.list" | tr -d ' ')"
if [[ "${count}" -lt 5 ]]; then
  echo "Suspiciously few config files matched (${count}) — refusing to write a hollow backup" >&2
  exit 1
fi

install -d -m 700 "${BACKUP_DIR}"

# Plugin versions manifest: plugin binaries are re-downloadable, the pin list is not.
manifest="${BACKUP_DIR}/jenkins-plugins-${ts}.txt"
if [[ -d plugins ]]; then
  for m in plugins/*/META-INF/MANIFEST.MF; do
    [[ -f "$m" ]] || continue
    name="$(basename "$(dirname "$(dirname "$m")")")"
    version="$(awk -F': ' '/^Plugin-Version:/ {print $2; exit}' "$m" | tr -d '\r')"
    echo "${name} ${version}"
  done | sort >"${tmp}/plugins.txt"
  install -m 600 "${tmp}/plugins.txt" "${manifest}"
fi

archive="${BACKUP_DIR}/jenkins-config-${ts}.tar.gz"
rc=0
tar -czf "${archive}" -C "${JENKINS_HOME}" --files-from="${tmp}/files.list" || rc=$?
# tar rc=1 means "file changed as we read it" — acceptable on a live controller,
# the next run picks up the newer copy. Anything above 1 is a real failure.
if [[ "${rc}" -gt 1 ]]; then
  echo "tar failed with rc=${rc}" >&2
  rm -f "${archive}"
  exit 1
fi
chmod 600 "${archive}"

# Retention: keep the newest N archives and their plugin manifests.
ls -1t "${BACKUP_DIR}"/jenkins-config-*.tar.gz 2>/dev/null | tail -n "+$((RETENTION + 1))" | xargs -r rm -f
ls -1t "${BACKUP_DIR}"/jenkins-plugins-*.txt 2>/dev/null | tail -n "+$((RETENTION + 1))" | xargs -r rm -f

size="$(du -h "${archive}" | awk '{print $1}')"
echo "OK: ${archive} (${count} files, ${size})"
