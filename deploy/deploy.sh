#!/usr/bin/env bash
# Deploy Jenkins stack to jenkins.qa.guru host.
# Runs as the production deploy user on Box2 — no root required.
# Root is needed only for the optional nginx sync (scoped sudoers entry).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${JENKINS_CONFIG_DIR:-/var/docker-compose-config}"
ENV_FILE="${JENKINS_AGENTS_ENV:-${CONFIG_DIR}/agents.env}"
COMPOSE="${DOCKER_COMPOSE:-docker compose}"
export BUILDX_NO_DEFAULT_ATTESTATIONS=1

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "Missing ${ENV_FILE}" >&2
  echo "Copy deploy/agents.env.example → ${ENV_FILE} and fill agent secrets." >&2
  exit 1
fi

LOCK_FILE="${CONFIG_DIR}/.deploy.lock"
exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
  echo "Refusing production deploy: another deploy holds ${LOCK_FILE}" >&2
  exit 1
fi

jenkins_idle_counts() {
  local base_url="$1" computer_json queue_json
  computer_json="$(curl -gfsS --max-time 20 --retry 2 --retry-all-errors "${base_url}/computer/api/json?tree=busyExecutors")" || return 1
  queue_json="$(curl -gfsS --max-time 20 --retry 2 --retry-all-errors "${base_url}/queue/api/json?tree=items[id]")" || return 1
  python3 -c 'import json,sys; computer=json.loads(sys.argv[1]); queue=json.loads(sys.argv[2]); print(computer.get("busyExecutors", -1), len(queue.get("items", [])))' "$computer_json" "$queue_json"
}

assert_jenkins_idle() {
  local phase="$1" base_url counts busy queued controller_state
  base_url="${JENKINS_PUBLIC_URL:-https://jenkins.qa.guru}"
  base_url="${base_url%/}"
  if counts="$(jenkins_idle_counts "$base_url")"; then
    read -r busy queued <<<"$counts"
    echo "jenkins idle check (${phase}): busyExecutors=${busy}, queuedItems=${queued}"
    if [[ "$busy" != "0" || "$queued" != "0" ]]; then
      echo "Refusing production deploy: agents are busy or jobs are queued" >&2
      return 1
    fi
    return 0
  fi

  controller_state="$(docker inspect -f '{{.State.Status}}{{if .State.Health}} {{.State.Health.Status}}{{end}}' jenkins 2>/dev/null || true)"
  controller_state="${controller_state:-missing}"
  if [[ "$controller_state" == "running healthy" ]]; then
    echo "Refusing production deploy: Jenkins idle check is unavailable while the controller is running healthy" >&2
    return 1
  fi
  echo "WARN: Jenkins idle check unavailable (${phase}); controller state is '${controller_state}', continuing recovery deploy" >&2
}

assert_jenkins_idle "before sync"

echo "=== sync compose + agent Dockerfiles → ${CONFIG_DIR} ==="
install -d "${CONFIG_DIR}/java-jdk21-agent" "${CONFIG_DIR}/python-python314-agent" "${CONFIG_DIR}/js-node24-agent" "${CONFIG_DIR}/java-jdk21-chrome-agent" "${CONFIG_DIR}/python-python314-chrome-agent" "${CONFIG_DIR}/js-node24-chrome-agent" "${CONFIG_DIR}/telegram-egress" "${CONFIG_DIR}/bin"
install -m 644 "${SCRIPT_DIR}/docker-compose.yml" "${CONFIG_DIR}/docker-compose.yml"
install -m 644 "${SCRIPT_DIR}/telegram-egress/Dockerfile" "${CONFIG_DIR}/telegram-egress/Dockerfile"
install -m 755 "${SCRIPT_DIR}/telegram-egress/telegram_egress_relay.py" "${CONFIG_DIR}/telegram-egress/telegram_egress_relay.py"
install -m 644 "${SCRIPT_DIR}/java-jdk21-agent/Dockerfile" "${CONFIG_DIR}/java-jdk21-agent/Dockerfile"
install -m 644 "${SCRIPT_DIR}/python-python314-agent/Dockerfile" "${CONFIG_DIR}/python-python314-agent/Dockerfile"
install -m 644 "${SCRIPT_DIR}/js-node24-agent/Dockerfile" "${CONFIG_DIR}/js-node24-agent/Dockerfile"
install -m 644 "${SCRIPT_DIR}/java-jdk21-chrome-agent/Dockerfile" "${CONFIG_DIR}/java-jdk21-chrome-agent/Dockerfile"
install -m 644 "${SCRIPT_DIR}/python-python314-chrome-agent/Dockerfile" "${CONFIG_DIR}/python-python314-chrome-agent/Dockerfile"
install -m 644 "${SCRIPT_DIR}/js-node24-chrome-agent/Dockerfile" "${CONFIG_DIR}/js-node24-chrome-agent/Dockerfile"
install -m 755 "${SCRIPT_DIR}/chromium-wrapper.sh" "${CONFIG_DIR}/chromium-wrapper.sh"
install -d "${CONFIG_DIR}/qa-guru"
install -m 755 "${SCRIPT_DIR}/qa-guru/send-allure-telegram.sh" "${CONFIG_DIR}/qa-guru/send-allure-telegram.sh"
install -m 755 "${SCRIPT_DIR}/qa-guru/render-allure-notifications-config.sh" "${CONFIG_DIR}/qa-guru/render-allure-notifications-config.sh"
install -m 644 "${SCRIPT_DIR}/qa-guru/allure3.json.tmpl" "${CONFIG_DIR}/qa-guru/allure3.json.tmpl"
install -m 644 "${SCRIPT_DIR}/qa-guru/allure2.json.tmpl" "${CONFIG_DIR}/qa-guru/allure2.json.tmpl"
install -m 644 "${SCRIPT_DIR}/qa-guru/allure-notifications.version" "${CONFIG_DIR}/qa-guru/allure-notifications.version"
install -m 644 "${SCRIPT_DIR}/qa-guru/allure-notifications-jar-a2.version" "${CONFIG_DIR}/qa-guru/allure-notifications-jar-a2.version"
install -m 755 "${SCRIPT_DIR}/sync-nginx.sh" "${CONFIG_DIR}/bin/sync-nginx.sh"
install -m 755 "${SCRIPT_DIR}/backup-jenkins-config.sh" "${CONFIG_DIR}/bin/backup-jenkins-config.sh"

echo "=== pull Jenkins controller image ==="
# shellcheck disable=SC1090
set -a && source "${ENV_FILE}" && set +a
docker pull "${JENKINS_IMAGE:-jenkins/jenkins:2.581-jdk21@sha256:1446dbeea31e0b6c28a22e45984f5e0dee19ac0e2203b99c6c74fba7a8db7808}"

echo "=== build agent images ==="
cd "${CONFIG_DIR}"
# Chrome variants intentionally layer on the regular images. Build one base
# service per fleet first so a fresh host does not depend on compose build order.
# Each image is built exactly once: parallel builds of services sharing one
# image rewrite its metadata and produce unstable image IDs with the containerd image store.
${COMPOSE} --env-file "${ENV_FILE}" build \
  telegram-egress-relay java-jdk21-jenkins-agent-1 python-python314-jenkins-agent-1 js-node24-jenkins-agent-1

chrome_ready=1
for var in JAVA_JDK21_CHROME_AGENT_1_SECRET PYTHON_PYTHON314_CHROME_AGENT_1_SECRET JS_NODE24_CHROME_AGENT_1_SECRET; do
  value="${!var:-}"
  if [[ -z "$value" || "$value" == "replace-me" ]]; then
    echo "embedded-chrome: skip ($var is missing)" >&2
    chrome_ready=0
  fi
done

profile_args=()
remove_orphans_args=(--remove-orphans)
if [[ "$chrome_ready" == "1" ]]; then
  profile_args=(--profile embedded-chrome)
  ${COMPOSE} --env-file "${ENV_FILE}" "${profile_args[@]}" build \
    java-jdk21-chrome-jenkins-agent-1 python-python314-chrome-jenkins-agent-1 js-node24-chrome-jenkins-agent-1
else
  echo "embedded-chrome: create Jenkins nodes/secrets first; regular educational agents are still deployed" >&2
  # Inactive-profile services are treated as orphans by Compose. During the
  # first bootstrap they do not exist yet, but on a partially repaired host
  # --remove-orphans would delete the production Chrome fleet together with
  # the missing secrets. Skip orphan removal only in this degraded mode.
  remove_orphans_args=()
fi

assert_jenkins_idle "before up"

echo "=== up (preserve /var/jenkins_home) ==="
${COMPOSE} --env-file "${ENV_FILE}" "${profile_args[@]}" up -d "${remove_orphans_args[@]}"

echo "=== wait for controller health ==="
controller_state=""
for _ in $(seq 1 48); do
  controller_state="$(docker inspect -f '{{.State.Status}}{{if .State.Health}} {{.State.Health.Status}}{{end}}' jenkins 2>/dev/null || true)"
  if [[ "$controller_state" == "running healthy" ]]; then
    echo "controller is healthy"
    break
  fi
  sleep 5
done
if [[ "$controller_state" != "running healthy" ]]; then
  echo "Controller did not become healthy within 240s (last state: '${controller_state:-missing}')" >&2
  exit 1
fi

echo "=== status ==="
${COMPOSE} --env-file "${ENV_FILE}" "${profile_args[@]}" ps

echo "Deploy complete."
