# Деплой jenkins.qa.guru

Jenkins controller + inbound agents через Docker Compose на prod-хосте.

## Текущая схема на сервере

```
/var/docker-compose-config/
  docker-compose.yml
  agents.env              ← секреты (не в git)
  java-jdk21-agent/Dockerfile
  python-python314-agent/Dockerfile
  js-node24-agent/Dockerfile
  java-jdk21-chrome-agent/Dockerfile
  python-python314-chrome-agent/Dockerfile
  js-node24-chrome-agent/Dockerfile
  chromium-wrapper.sh
  telegram-egress/Dockerfile       ← Telegram-only egress relay
  telegram-egress/telegram_egress_relay.py
  qa-guru/send-allure-telegram.sh   ← baked into agents → /opt/qa-guru/bin/
  qa-guru/allure-notifications.version  ← pin (= docs/allure-notifications/VERSION)
  bin/sync-nginx.sh

/var/jenkins_home/         ← данные Jenkins (volume, сохраняется)
```

| Сервис | Образ | Порты |
|--------|-------|-------|
| jenkins | `jenkins/jenkins:2.581-jdk21@sha256:1446dbeea31e…` | **`127.0.0.1:8082`→8080**, **`127.0.0.1:50000`** (не `0.0.0.0`) |
| java-jdk21-jenkins-agent-{1..5} | `java-jdk21-jenkins-agent-ext` (Node **26.7.0** for A3 CLI) | internal |
| python-python314-jenkins-agent-{1..5} | `python-python314-jenkins-agent-ext` (Node **26.7.0** musl) | internal |
| js-node24-jenkins-agent-{1..5} | `js-node24-jenkins-agent-ext` (Node **26.7.0**, label stays `js-node24`) | internal |
| java-jdk21-chrome-jenkins-agent-1 | `java-jdk21-chrome-jenkins-agent-ext` (base + Debian Chromium/driver) | internal |
| python-python314-chrome-jenkins-agent-1 | `python-python314-chrome-jenkins-agent-ext` (base + Alpine Chromium/driver) | internal |
| js-node24-chrome-jenkins-agent-1 | `js-node24-chrome-jenkins-agent-ext` (base + Playwright Chromium baked) | internal |
| telegram-egress-relay | `telegram-egress-relay-ext` (Python 3.14, stdlib-only) | internal only; network alias `api.telegram.org` |

Nginx: `/etc/nginx/sites-available/jenkins` → `127.0.0.1:8082`.

### Backup конфигурации контроллера

`/var/jenkins_home` — это ~21G, из которых почти всё занимают build history и artifacts.
Они воспроизводимы, а вот job definitions, credentials, security realm, users и node definitions — нет.
Поэтому backup покрывает **recovery-critical config слой** (мегабайты, а не гигабайты):

- root-level `*.xml` (`config.xml`, `credentials.xml`, plugin configs) и key material;
- `secrets/` (master key — без него `credentials.xml` не расшифровать);
- `users/`, `nodes/*/config.xml`, `init.groovy.d/`;
- все `jobs/**/config.xml` на любой глубине вложенности + `nextBuildNumber`;
- `jenkins-plugins-*.txt` — manifest версий плагинов (бинарники плагинов перекачиваются).

Реализация: `deploy/backup-jenkins-config.sh` → `/var/docker-compose-config/bin/` через deploy sync,
запуск ежедневно в 03:30 через systemd timer (`deploy/systemd/jenkins-config-backup.{service,timer}`),
архивы в `/var/backups/jenkins-config/` (`root`, `700/600`), retention 14 копий.
Одноразовая установка timer — см. раздел Recovery. **Не входит:** build history, workspaces, artifacts.

Off-host копия: `deploy/sync-jenkins-backup-offhost.sh` зеркалит архивы на box3-zoo
(`qaguru@212.92.101.15:~/backups/jenkins-offhost/`) через выделенный root-ключ
`/root/.ssh/jenkins_backup_offhost_ed25519`; запускается автоматически как `ExecStartPost`
того же сервиса, ротация наследуется от зеркала (`rsync --delete`). Падение sync не роняет
локальный backup — ошибка видна в journal. Провижининг ключа — комментарий в шапке скрипта.

### Privilege model

Controller работает под штатным непривилегированным пользователем `jenkins` (uid 1000) официального
образа — без `privileged`, без host docker.sock/docker binary, единственный mount `/var/jenkins_home`.
Миграция с root выполнена одноразовым `chown -R 1000:1000 /var/jenkins_home` при остановленном контроллере.

Deploy выполняется от `qaguru` **без root**: membership в группе `docker` + ownership
`/var/docker-compose-config` (`qaguru:docker`, `agents.env` — `qaguru:docker 600`). Root нужен только
для nginx sync — sudoers ограничен ровно одной командой
(`/etc/sudoers.d/qaguru-jenkins-nginx`, как и исторический `selenoid-jenkins-nginx`).
`/etc/sudoers.d/qaguru` с `NOPASSWD:ALL` пока остаётся: inventory 2026-12-15 показал, что
deploy-скрипты grafana/prometheus/selenoid-edge на этом же хосте ходят через `qaguru@box2-ci`
с произвольными `sudo certbot/nginx/mv/tee` — их сужение это отдельная cross-project задача.
Jenkins-контур от broad sudo больше не зависит, поэтому после миграции тех сервисов запись
можно удалить без влияния на Jenkins. Recovery path — root SSH key
(`PermitRootLogin without-password`) и тот же ключ у пользователя `selenoid`.

### Embedded Chrome agents

**Box2, 2026-12-14:** профиль `embedded-chrome` введён в строй. Все три inbound-ноды online,
каждая в режиме `EXCLUSIVE` с одним исполнителем и рабочим каталогом `/home/jenkins/agent`.
После штатного GitHub deploy `49374684290` контроллер не пересоздавался, агенты были пересозданы
и снова подключились. Post-deploy проверка `test-evolution/run` без `browserFarm`: Java/Selenide `#483`,
Python/Selene `#484` и JavaScript/Playwright `#485` получили соответствующие Chrome-ноды из таблицы.
Контрольный Java/Selenide `#486` с `browserFarm=selenoid` прошёл на `java-jdk21-jenkins-agent-5`.
Все четыре прогона завершились `SUCCESS`, в каждом JUnit записал один пройденный тест.

Deploy hardening проверен двумя подряд запусками `49388770122` и `49389183514` на одном commit:
второй запуск не изменил fingerprint всех 20 compose-контейнеров (container ID, image ID, start time).
После финальной нормализации контрольный Java/Selenide `#487` с `browserFarm=selenoid` завершился
`SUCCESS`, в JUnit записан один пройденный тест.

Обычные учебные агенты намеренно остаются browserless: базовые курсы работают через Selenoid.
Для Test Evolution embedded-прогонов существуют отдельные parallel nodes:

| Node | Label | Browser contract |
|------|-------|------------------|
| `java-jdk21-chrome-jenkins-agent-1` | `java-jdk21-chrome` | Debian `chromium` + `chromium-driver`, binary wrapper `--no-sandbox --disable-dev-shm-usage` |
| `python-python314-chrome-jenkins-agent-1` | `python-python314-chrome` | Alpine `chromium` + `chromium-chromedriver` (musl-compatible), тот же wrapper |
| `js-node24-chrome-jenkins-agent-1` | `js-node24-chrome` | Playwright-managed Chromium, запечённый в image по pin `1.65.1` |

Только при первичной настройке создайте эти три ноды в Jenkins и добавьте их секреты в
`/var/docker-compose-config/agents.env` (`qaguru:docker`, `600`). Не добавляйте Chrome-лейблы учебным нодам.
Сервисы находятся в compose profile `embedded-chrome`: пока secrets не заполнены, обычный deploy
строит и поднимает только существующий учебный fleet и явно пишет skip вместо запуска сломанных агентов.
В этом degraded bootstrap режиме deploy также не передаёт `--remove-orphans`, чтобы случайно не удалить
уже существующие Chrome-контейнеры на частично восстановленном хосте.

**Security canon (P4 2026-09-05):** `oic-auth` + Role Strategy (`/staff` `/mentors` `/students`). `/signup` 404. Break-glass — `escapeHatch` user `admin`. OIDC username/group **CaseInsensitive** (explicit, matches Keycloak). Project naming — **Role-based** (`forceExistingJobs=false`). Controller pin **`jenkins/jenkins:2.581-jdk21@sha256:1446dbeea31e…`** (effective host `agents.env`; legacy `.env` держим тем же значением для manual compose, weekly 2.581 cosmetics 2026-09-10, not security). Re-apply: `python3 deploy/oidc.py verify`. **Do not** run `../dev/scripts/harden-jenkins-security.sh` — it rewinds to HudsonPrivate.

**Security canon (2026-08-10, superseded):** matrix `Hudson.Administer` только у `admin`; публичный HTTP только nginx → `127.0.0.1:8082`.

---

## Первый раз (bootstrap)

На сервере **от root**:

```bash
# из клона qa-guru/jenkins.qa.guru
sudo DEPLOY_USER=selenoid ./deploy/bootstrap.sh
```

Миграция секретов из старого compose (один раз):

```bash
sudo bash deploy/migrate-agents-env.sh
# или вручную: cp deploy/agents.env.example → /var/docker-compose-config/agents.env
```

```bash
sudo chown selenoid:docker /var/docker-compose-config/agents.env
sudo chmod 600 /var/docker-compose-config/agents.env
```

---

## Ручной деплой

```bash
# на Box2 от production deploy user (qaguru): sudo нужен из-за selenoid-ownership config dir
sudo JENKINS_CONFIG_DIR=/var/docker-compose-config ./deploy/deploy.sh
```

Обновляет compose и Dockerfiles, `docker compose build`, `up -d`, затем bounded wait до `jenkins=running/healthy` (до 240s). **`/var/jenkins_home` не удаляется.**
Перед запуском убедитесь, что Jenkins не выполняет билды и очередь пуста: deploy пересоздаёт agent containers при изменении их образов или compose-конфигурации.

`deploy.sh` выставляет `BUILDX_NO_DEFAULT_ATTESTATIONS=1`: образы локальные и не публикуются, а default provenance attestation в containerd image store содержит timestamp/invocation id. Каждый buildable image также собирается только один раз: параллельная сборка нескольких compose-сервисов с одним image name перезаписывает metadata. Без этого даже cache hit меняет image ID и Compose пересоздаёт неизменённые агенты.

Base images в Dockerfiles и controller default пинятся по immutable digest; mutable tag остаётся только для читаемости. Node.js tarballs проверяются по SHA256 из официального `SHASUMS256.txt` перед распаковкой. Distro packages (`apt`/`apk`) пока остаются floating внутри зафиксированного base image и требуют отдельной политики snapshot/pinning.

Controller не должен иметь host-root access: `privileged` и mounts `/var/run/docker.sock`/`/usr/local/bin/docker` удалены. Built-In Node держит `0 executors`, docker-plugin отсутствует, поэтому jobs и Jenkins core не используют Docker API на controller.

Все compose-сервисы Jenkins используют bounded `json-file` logs (`max-size=10m`, `max-file=3`). Глобальный Docker daemon на Box2 rotation не настраивает, поэтому контракт задан per-service и применяется при recreate. Не-Jenkins контейнеры на хосте этим изменением не затрагиваются.

---

## GitHub Actions

Workflow [`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml):

| Триггер | Когда |
|---------|-------|
| `workflow_dispatch` | Actions → deploy → Run workflow |
| `repository_dispatch: deploy-jenkins` | Вызов из внешнего CI |

Workflow делает раннюю проверку публичного Jenkins API, а `deploy.sh` повторяет её перед sync и непосредственно
перед `up`: deploy останавливается, если `busyExecutors != 0`, очередь не пуста или API недоступен при healthy
controller. Если controller уже не healthy, скрипт пишет warning и разрешает recovery deploy. Дополнительно
`${JENKINS_CONFIG_DIR}/.deploy.lock` через `flock` не даёт двум deploy-процессам одновременно менять хост.
Это fail-closed guard и host-local mutex, а не distributed lock для Jenkins jobs — не запускайте прогоны
вручную в окне deploy.

### Environment `jenkins-production`

Можно не переиспользовать Selenoid SSH: Jenkins живёт на **другом** хосте (Box2).

| Secret | Fallback | Описание |
|--------|----------|----------|
| `JENKINS_DEPLOY_HOST` | — | `89.248.193.83` (Box2; не Selenoid Box1) |
| `JENKINS_DEPLOY_USER` | `SELENOID_DEPLOY_USER` | SSH deploy user на Box2 (production: `qaguru` с sudo) |
| `JENKINS_DEPLOY_KEY` | `SELENOID_DEPLOY_KEY` | SSH private key |

| Variable | Default | Описание |
|----------|---------|----------|
| `JENKINS_CONFIG_DIR` | `/var/docker-compose-config` | Каталог compose |
| `JENKINS_PUBLIC_URL` | `https://jenkins.qa.guru` | Busy-executor guard и smoke test |

Workflow inputs:

- `jenkins_image` — override `JENKINS_IMAGE` в `agents.env`
- `sync_nginx` — применить `nginx-jenkins.conf` (proxy на `127.0.0.1:8082`)

`repository_dispatch` принимает те же `ref`/`jenkins_image`/`sync_nginx` в `client_payload`; отсутствующий `ref` означает `main`.

### Secrets agent'ов

**Не хранить в GitHub.** Файл `/var/docker-compose-config/agents.env` создаётся один раз на сервере (`migrate-agents-env.sh` или вручную).

---

## OIDC (P4)

Keycloak [auth.qa.guru](https://auth.qa.guru), client `jenkins`. Группы в claim `groups` со слешем. Секреты — `~/.config` (mode 600).

```bash
python3 ./deploy/oidc.py inventory          # первый запуск → before.json
python3 ./deploy/oidc.py seed-idp          # пилоты + live students; пароли в ~/.config
python3 ./deploy/oidc.py install-plugins   # oic-auth + role-strategy, restart Jenkins
python3 ./deploy/oidc.py configure
python3 ./deploy/oidc.py login-check      # staff ≠ mentors ≠ students
python3 ./deploy/oidc.py verify          # /signup 404, user count, admin token
python3 ./deploy/oidc.py break-glass      # sudo docker stop/start IdP-контейнера
```

Инвентарь — `~/.config/jenkins/p4-inventory/` (не git). escapeHatch — `~/.config/jenkins/escape-hatch.env`.

---

## Nginx

Справочный конфиг: [`nginx-jenkins.conf`](nginx-jenkins.conf) — proxy на `127.0.0.1:8082` (вместо публичного IP в legacy-конфиге).

Signup (captcha off): `limit_req` on `GET /signup` (30r/m burst 20) and `POST /securityRealm/createAccount` (6r/m burst 8) → **429**. Zones are at the top of this file (`http{}` via `sites-enabled`).

```bash
sudo NGINX_CONF_SRC=./deploy/nginx-jenkins.conf ./deploy/sync-nginx.sh
```

Единственный Allure-specific блок — redirect `…/allure3/(awesome|dashboard)/` → `index.html`:
навигация **внутри** отчёта (корневая страница Allure 3 линкует подкаталоги), плагин на них
отвечает 500. Публикуемые ссылки идут сразу на `index.html` и этого правила не касаются — ADR 010.

---

## Allure notifications на агентах

`qa-guru/` — SSOT-копия из `jenkins-qa-guru-home/dev/` (обновляется `apply-jenkins-ssot.sh bake`),
запекается в образы агентов в `/opt/qa-guru/`:

| Файл | Назначение |
|------|------------|
| `send-allure-telegram.sh` | post-build отправка (jar 4.x для A2, CLI 6.x для A3) |
| `render-allure-notifications-config.sh` | build step: шаблон → `notifications/config.json` + URL contract |
| `allure3.json.tmpl` · `allure2.json.tmpl` | общий конфиг allure-notifications на все стеки |
| `allure-notifications.version` · `allure-notifications-jar-a2.version` | version pins |

### Telegram egress relay

`telegram-egress-relay` поднят в той же Docker network и имеет network alias `api.telegram.org`.
Поэтому agents и controller продолжают использовать обычный hostname Telegram API, но TCP/443
прозрачно попадает в relay. Relay фиксирует destination `api.telegram.org:443`: это не generic
proxy, и student jobs не содержат proxy host или upstream credentials. Режим по умолчанию —
direct Telegram edge (`149.154.167.220`, fallback `149.154.166.110`). Опциональный authenticated
SOCKS upstream можно добавить только в server-side `agents.env` через `TELEGRAM_SOCKS_*`; он не
попадает ни в job XML, ни в workspace, ни в student-controlled agent containers.

---

## Проверка

```bash
./deploy/smoke-remote.sh https://jenkins.qa.guru   # + smoke-allure-jenkins-urls.sh (URL contract, ADR 010)
curl -sf http://127.0.0.1:8082/login -o /dev/null && echo OK
docker compose -f /var/docker-compose-config/docker-compose.yml ps
```

---

## Безопасность

- Agent secrets вынесены из `docker-compose.yml` в `agents.env` (chmod 600).
- Telegram upstream credentials, если включён optional SOCKS fallback, живут только в server-side `agents.env`; job XML и agent workspaces не содержат proxy secrets.
- Не коммитить `agents.env` и не логировать secrets в CI.
- При ротации secret в Jenkins UI — обновить `agents.env` и `docker compose up -d`.
