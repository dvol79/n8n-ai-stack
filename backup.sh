#!/usr/bin/env bash
#
# Бэкап стека n8n: PostgreSQL + .env + community-ноды + коллекции Qdrant.
# Запускается из cron, сохраняет архивы в ./backups, хранит последние N дней.
#
#   ./backup.sh [ПРЕФИКС]   ПРЕФИКС имени файла (по умолчанию n8n_backup).
#                            restore.sh вызывает скрипт с pre_restore, чтобы снять
#                            страховочную копию текущего состояния перед восстановлением.
#
# Коды выхода: 0 — архив полный; 2 — архив создан, но не полностью (нет community-нод или части
# снимков Qdrant — что именно, написано в backup.log и в файле manifest внутри архива); 1 — архива нет.
# Для снимков Qdrant нужен curl: они создаются через API работающего Qdrant.
#

set -euo pipefail
umask 077 # В архиве лежит .env — читать его должен только владелец

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${SCRIPT_DIR}/backups"
LOG_FILE="${BACKUP_DIR}/backup.log"
PREFIX="${1:-n8n_backup}"
QDRANT_URL="http://localhost:6333" # Адрес, по которому Qdrant опубликован в docker-compose.yml
QDRANT_TIMEOUT="${BACKUP_QDRANT_TIMEOUT:-3600}" # Секунд на один запрос к Qdrant: снимок большой коллекции создаётся долго

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  set -a
  source "${SCRIPT_DIR}/.env"
  set +a
else
  echo "Ошибка: файл .env не найден в ${SCRIPT_DIR}" >&2
  exit 1
fi

RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-10}"
CONTAINER_NAME="${POSTGRES_CONTAINER_NAME:-n8n_ai_postgres}"

: "${POSTGRES_USER:?POSTGRES_USER не задан}"
: "${POSTGRES_DB:?POSTGRES_DB не задан}"

mkdir -p "${BACKUP_DIR}"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_FILE}"
}

fail() {
  log "ОШИБКА: $*"
  [[ -n "${BACKUP_FILE:-}" ]] && rm -f "${BACKUP_FILE}.part"
  exit 1
}

count() { # Число строк в таблице n8n на момент бэкапа; '?' — если запрос не прошёл
  docker exec "${CONTAINER_NAME}" psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -tAc "select count(*) from ${1}" 2>/dev/null || echo '?'
}

url_encode() { # percent-encoding имени коллекции: оно идёт и в URL, и в имя файла снимка
  local LC_ALL=C byte char out=""
  for byte in $(printf '%s' "$1" | od -An -v -tx1); do
    char="$(printf "\\x${byte}")"
    [[ "${char}" =~ [A-Za-z0-9._~-] ]] && out+="${char}" || out+="%${byte^^}"
  done
  printf '%s' "${out}"
}

qdrant_api() { # qdrant_api МЕТОД ПУТЬ [JSON] — ответ Qdrant, последняя строка — HTTP-код (000, если curl не подключился)
  local args=(-sS -m "${QDRANT_TIMEOUT}" -X "$1")
  [[ -n "${QDRANT_API_KEY:-}" ]] && args+=(-H "api-key: ${QDRANT_API_KEY}")
  [[ -n "${3:-}" ]] && args+=(-H 'Content-Type: application/json' -d "$3")
  curl "${args[@]}" -w '\n%{http_code}' "${QDRANT_URL}$2" || printf '\n000'
}

http_code() { printf '%s\n' "$1" | tail -n 1; }
http_body() { printf '%s\n' "$1" | sed '$d'; }
json_names() { grep -oE '"name":"[^"\\]*"' | sed -E 's/^"name":"//; s/"$//'; } # Все "name" из JSON-массива Qdrant

snapshot_collection() { # snapshot_collection ИМЯ — снять снимок коллекции в $TEMP_DIR/qdrant; false, если не получилось
  local name="$1" enc response snapshot checksum
  enc="$(url_encode "${name}")"
  response="$(qdrant_api POST "/collections/${enc}/snapshots?wait=true")"
  if [[ "$(http_code "${response}")" != 200 ]]; then
    log "Qdrant: снимок коллекции «${name}» не создан (HTTP $(http_code "${response}"))"
    return 1
  fi
  snapshot="$(http_body "${response}" | json_names | head -n 1)"
  if [[ -z "${snapshot}" ]]; then
    log "Qdrant: не удалось узнать имя снимка коллекции «${name}»"
    return 1
  fi
  snapshot="$(url_encode "${snapshot}")" # Qdrant включает в имя снимка имя коллекции — оно может быть с пробелами
  local args=(-sS -m "${QDRANT_TIMEOUT}")
  [[ -n "${QDRANT_API_KEY:-}" ]] && args+=(-H "api-key: ${QDRANT_API_KEY}")
  if ! curl "${args[@]}" -o "${TEMP_DIR}/qdrant/${enc}.snapshot" "${QDRANT_URL}/collections/${enc}/snapshots/${snapshot}"; then
    qdrant_api DELETE "/collections/${enc}/snapshots/${snapshot}" > /dev/null
    log "Qdrant: снимок коллекции «${name}» не скачан"
    return 1
  fi
  qdrant_api DELETE "/collections/${enc}/snapshots/${snapshot}" > /dev/null
  checksum="$(http_body "${response}" | grep -oE '"checksum":"[a-f0-9-]+"' | head -n 1 | cut -d'"' -f4 | sed 's/^sha256-//')"
  if [[ -n "${checksum}" && "$(sha256sum "${TEMP_DIR}/qdrant/${enc}.snapshot" | cut -d' ' -f1)" != "${checksum}" ]]; then
    log "Qdrant: скачанный снимок коллекции «${name}» не совпал по контрольной сумме"
    return 1
  fi
  [[ -s "${TEMP_DIR}/qdrant/${enc}.snapshot" ]]
}

if ! docker ps --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
  log "ОШИБКА: контейнер ${CONTAINER_NAME} не запущен."
  exit 1
fi

TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
BACKUP_FILE="${BACKUP_DIR}/${PREFIX}_${TIMESTAMP}.tar.gz"
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "${TEMP_DIR}"' EXIT
PROBLEMS=()

log "Начинаю бэкап (БД + .env + community-ноды + Qdrant) -> ${BACKUP_FILE}"

# 1. Копируем .env (обязательно для расшифровки n8n!)
cp "${SCRIPT_DIR}/.env" "${TEMP_DIR}/.env"

# 2. Делаем дамп базы
docker exec "${CONTAINER_NAME}" pg_dump -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" --clean --if-exists > "${TEMP_DIR}/dump.sql" \
  || fail "pg_dump завершился с ошибкой."

# 3. Community-ноды: каталог nodes из тома n8n_data. Читаем одноразовым контейнером того же образа,
#    поэтому не важно, запущен ли n8n (restore.sh снимает страховочную копию при остановленном)
NODES_STATUS=error
if (cd "${SCRIPT_DIR}" && docker compose run --rm --no-deps -T --entrypoint tar n8n -C /home/node/.n8n -czf - nodes) > "${TEMP_DIR}/nodes.tar.gz" 2> "${TEMP_DIR}/stage.err" \
  && tar -tzf "${TEMP_DIR}/nodes.tar.gz" > /dev/null; then
  NODES_STATUS=ok
else
  PROBLEMS+=("community-ноды: не читается каталог nodes в томе n8n_data ($(grep -v '^ Container ' "${TEMP_DIR}/stage.err" | tail -n 1 | cut -c1-160))")
  rm -f "${TEMP_DIR}/nodes.tar.gz"
fi

# 4. Qdrant: снимок каждой коллекции. Он создаётся на сервере, скачивается и сразу удаляется
#    там же — иначе останется занимать место в контейнере
QDRANT_STATUS=error
SAVED=() MISSING=() # Какие коллекции снялись, а какие нет
mkdir -p "${TEMP_DIR}/qdrant"
if ! command -v curl > /dev/null 2>&1; then
  PROBLEMS+=("Qdrant (не найден curl)")
else
  RESPONSE="$(qdrant_api GET /collections)"
  if [[ "$(http_code "${RESPONSE}")" != 200 ]]; then
    PROBLEMS+=("Qdrant (нет ответа на ${QDRANT_URL}, HTTP $(http_code "${RESPONSE}"))")
  else
    QDRANT_STATUS=ok
    mapfile -t COLLECTIONS < <(http_body "${RESPONSE}" | json_names)
    for name in "${COLLECTIONS[@]}"; do
      if snapshot_collection "${name}"; then
        SAVED+=("${name}")
      else
        MISSING+=("${name}")
        PROBLEMS+=("Qdrant (снимок коллекции «${name}»)")
        rm -f "${TEMP_DIR}/qdrant/$(url_encode "${name}").snapshot"
      fi
    done
    if (( ${#MISSING[@]} > 0 )); then # Что снялось — храним; архив помечаем неполным
      QDRANT_STATUS=partial
      (( ${#SAVED[@]} > 0 )) || QDRANT_STATUS=error
    fi
  fi
fi

# 5. Манифест — что именно вошло в архив. restore.sh по нему решает, что восстанавливать
{
  echo "format=2"
  echo "nodes=${NODES_STATUS}"
  echo "qdrant=${QDRANT_STATUS}"
  (( ${#SAVED[@]} == 0 )) || printf 'collection=%s\n' "${SAVED[@]}"
  (( ${#MISSING[@]} == 0 )) || printf 'missing=%s\n' "${MISSING[@]}"
} > "${TEMP_DIR}/manifest"

# 6. Упаковываем во временный файл и проверяем. Окончательное имя получает только целый
#    архив: недописанный не станет «самым свежим бэкапом» для restore.sh
MEMBERS=(./manifest ./.env ./dump.sql)
[[ "${NODES_STATUS}" == ok ]] && MEMBERS+=(./nodes.tar.gz)
[[ "${QDRANT_STATUS}" == error ]] || MEMBERS+=(./qdrant)
tar -czf "${BACKUP_FILE}.part" -C "${TEMP_DIR}" "${MEMBERS[@]}" || fail "не удалось упаковать архив."
CONTENTS="$(tar -tzf "${BACKUP_FILE}.part")" || fail "архив не читается."
check_member() { grep -qx "$1" <<< "${CONTENTS}" || fail "в архиве нет ${1#./}"; }
check_member ./manifest
check_member ./.env
check_member ./dump.sql
[[ -s "${TEMP_DIR}/dump.sql" ]] || fail "дамп базы пуст."
[[ "${NODES_STATUS}" != ok ]] || check_member ./nodes.tar.gz
for name in "${SAVED[@]}"; do
  check_member "./qdrant/$(url_encode "${name}").snapshot"
done
tar -xzOf "${BACKUP_FILE}.part" ./manifest | cmp -s - "${TEMP_DIR}/manifest" || fail "манифест в архиве не читается."
mv "${BACKUP_FILE}.part" "${BACKUP_FILE}"

SIZE=$(du -h "${BACKUP_FILE}" | cut -f1)
[[ "${NODES_STATUS}" == ok ]] && NODES_NOTE="сохранены" || NODES_NOTE="НЕ сохранены"
case "${QDRANT_STATUS}" in
  ok) QDRANT_NOTE="снимков — ${#SAVED[@]}" ;;
  partial) QDRANT_NOTE="ЧАСТИЧНО, снимков — ${#SAVED[@]}, не снялись — ${#MISSING[@]}" ;;
  *) QDRANT_NOTE="НЕ сохранены" ;;
esac
log "Бэкап создан. Размер: ${SIZE}. В базе на момент бэкапа: workflows — $(count workflow_entity), credentials — $(count credentials_entity). Community-ноды: ${NODES_NOTE}. Qdrant: ${QDRANT_NOTE}"

log "Удаляю бэкапы старше ${RETENTION_DAYS} дней..."
find "${BACKUP_DIR}" -maxdepth 1 -type f \( -name 'n8n_backup_*.tar.gz' -o -name 'pre_restore_*.tar.gz' -o -name '*.tar.gz.part' \) -mtime +${RETENTION_DAYS} -delete

if (( ${#PROBLEMS[@]} > 0 )); then
  log "----- Архив НЕПОЛНЫЙ, не вошли: ${PROBLEMS[*]} -----"
  exit 2
fi
log "----- Готово -----"
