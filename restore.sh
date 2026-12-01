#!/usr/bin/env bash
#
# Автоматическое восстановление стека n8n из архива, созданного backup.sh:
# PostgreSQL + .env + community-ноды + коллекции Qdrant.
# По умолчанию берёт самый свежий архив в ./backups.
#
#   ./restore.sh [АРХИВ] [ПАРАМЕТРЫ]
#
#     АРХИВ         путь к архиву .tar.gz; по умолчанию — последний в ./backups
#     -y, --yes     не спрашивать подтверждение (обязательно при запуске без терминала)
#     --with-env    заменить текущий .env файлом из архива (старый — в .env.bak.<время>)
#     --force       продолжить, даже если страховочная копия текущего состояния не создалась
#     -h, --help    эта справка
#
# Порядок: остановить n8n -> поднять postgres -> страховочная копия (pre_restore_*)
#          -> залить дамп во временную базу -> заменить ею основную
#          -> community-ноды в том n8n_data -> коллекции Qdrant -> поднять стек.
# Текущая база не удаляется, пока дамп не загрузится во временную без ошибок.
# Пароль роли PostgreSQL приводится к значению из действующего .env.
# Для Qdrant нужен curl. Части, которых нет в архиве (старый или неполный бэкап),
# пропускаются с предупреждением; локальные коллекции, которых нет в архиве, не трогаются.
#

set -euo pipefail
umask 077 # Распакованные .env и дамп содержат секреты

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${SCRIPT_DIR}/backups"
LOG_FILE="${BACKUP_DIR}/restore.log"
ENV_FILE="${SCRIPT_DIR}/.env"
HEALTH_TIMEOUT="${RESTORE_HEALTH_TIMEOUT:-180}" # Секунд ожидания готовности n8n после восстановления
QDRANT_URL="http://localhost:6333" # Адрес, по которому Qdrant опубликован в docker-compose.yml
QDRANT_TIMEOUT="${RESTORE_QDRANT_TIMEOUT:-3600}" # Секунд на один запрос к Qdrant: большой снимок грузится долго
QDRANT_WAIT="${RESTORE_QDRANT_WAIT:-120}" # Секунд ожидания готовности Qdrant после запуска
YES=false WITH_ENV=false FORCE=false ARCHIVE=""
TEMP_DIR="" TMP_DB="" RESTART_N8N_ON_FAIL=false
PROBLEMS=()

log() {
  mkdir -p "${BACKUP_DIR}" # Каталог создаётся при первой записи: --help его не оставляет
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_FILE}"
}

die() {
  mkdir -p "${BACKUP_DIR}"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ❌ Ошибка: $*" | tee -a "${LOG_FILE}" >&2
  exit 1
}

usage() {
  sed -nE 's/^# ?//p' "${BASH_SOURCE[0]}" | sed -n '/^ *\.\/restore\.sh/,/^пропускаются/p'
}

cleanup() {
  local status=$?
  [[ -n "${TEMP_DIR}" ]] && rm -rf "${TEMP_DIR}"
  # Недозагруженную временную базу удаляем. Полностью загруженная TMP_DB не попадает
  # в cleanup — её нельзя терять, если не удалось заменить основную базу.
  if [[ -n "${TMP_DB}" ]]; then
    docker exec "${CONTAINER_NAME:-}" psql -U "${POSTGRES_USER:-}" -d postgres -qAc "DROP DATABASE IF EXISTS \"${TMP_DB}\" WITH (FORCE)" >/dev/null 2>&1 || true
  fi
  # Сбой до подмены базы: данные не изменились, n8n возвращаем в работу
  if [[ "${status}" -ne 0 && "${RESTART_N8N_ON_FAIL}" == true ]]; then
    compose start n8n >/dev/null 2>&1 && log "n8n запущен обратно — данные не изменены." || true
  fi
  exit "${status}"
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -y|--yes) YES=true ;;
    --with-env) WITH_ENV=true ;;
    --force) FORCE=true ;;
    -*) die "неизвестный параметр: $1 (--help — справка)" ;;
    *) [[ -z "${ARCHIVE}" ]] || die "указано два архива: ${ARCHIVE} и $1"; ARCHIVE="$1" ;;
  esac
  shift
done

# 1. Выбираем и проверяем архив, ничего не меняя в системе
ARCHIVE_GIVEN=true
if [[ -z "${ARCHIVE}" ]]; then
  ARCHIVE_GIVEN=false
  for f in "${BACKUP_DIR}"/n8n_backup_*.tar.gz; do
    [[ -e "${f}" ]] && ARCHIVE="${f}" # glob перебирает имена по порядку: последнее — самое свежее
  done
  [[ -n "${ARCHIVE}" ]] || die "в ${BACKUP_DIR} нет архивов n8n_backup_*.tar.gz. Укажите путь к архиву."
fi
[[ -f "${ARCHIVE}" ]] || die "архив не найден: ${ARCHIVE}"
ARCHIVE="$(cd "$(dirname -- "${ARCHIVE}")" && pwd)/$(basename -- "${ARCHIVE}")"

url_encode() { # percent-encoding имени коллекции: так оно записано в имя файла снимка
  local LC_ALL=C byte char out=""
  for byte in $(printf '%s' "$1" | od -An -v -tx1); do
    char="$(printf "\\x${byte}")"
    [[ "${char}" =~ [A-Za-z0-9._~-] ]] && out+="${char}" || out+="%${byte^^}"
  done
  printf '%s' "${out}"
}

TEMP_DIR="$(mktemp -d)"
CONTENTS="$(tar -tzf "${ARCHIVE}")" || die "архив не читается: повреждён или это не архив backup.sh."
for member in './.env' './dump.sql'; do
  grep -qx "${member}" <<< "${CONTENTS}" || die "в архиве нет ${member#./} — это не архив backup.sh."
done

# Манифест говорит, что вошло в архив. Его нет только в бэкапах старого формата —
# там были лишь база и .env
if grep -qx './manifest' <<< "${CONTENTS}"; then
  MANIFEST="$(tar -xzOf "${ARCHIVE}" ./manifest)" || die "манифест архива не читается."
  [[ "$(sed -nE 's/^format=//p' <<< "${MANIFEST}" | tail -n 1)" == 2 ]] || die "архив записан в неизвестном формате."
  NODES_PART="$(sed -nE 's/^nodes=//p' <<< "${MANIFEST}" | tail -n 1)"
  QDRANT_PART="$(sed -nE 's/^qdrant=//p' <<< "${MANIFEST}" | tail -n 1)"
  mapfile -t COLLECTIONS < <(sed -nE 's/^collection=//p' <<< "${MANIFEST}")
  mapfile -t MISSING < <(sed -nE 's/^missing=//p' <<< "${MANIFEST}")
else
  NODES_PART=old QDRANT_PART=old COLLECTIONS=() MISSING=()
fi
[[ "${NODES_PART}" == ok || "${NODES_PART}" == error || "${NODES_PART}" == old ]] || die "неизвестное значение nodes в манифесте: ${NODES_PART}"
[[ "${QDRANT_PART}" =~ ^(ok|partial|error|old)$ ]] || die "неизвестное значение qdrant в манифесте: ${QDRANT_PART}"

MEMBERS=('./.env' './dump.sql')
[[ "${NODES_PART}" != ok ]] || {
  grep -qx './nodes.tar.gz' <<< "${CONTENTS}" || die "архив повреждён: нет nodes.tar.gz."
  MEMBERS+=('./nodes.tar.gz')
}
if [[ "${QDRANT_PART}" == ok || "${QDRANT_PART}" == partial ]]; then
  for name in "${COLLECTIONS[@]}"; do
    member="./qdrant/$(url_encode "${name}").snapshot"
    grep -qx "${member}" <<< "${CONTENTS}" || die "архив повреждён: нет снимка коллекции «${name}»."
    MEMBERS+=("${member}")
  done
fi
tar -xzf "${ARCHIVE}" -C "${TEMP_DIR}" "${MEMBERS[@]}"
[[ -s "${TEMP_DIR}/dump.sql" ]] || die "dump.sql в архиве пуст."

case "${NODES_PART}" in
  ok) NODES_NOTE="восстановлены из архива" ;;
  error) NODES_NOTE="в архиве их нет — не сохранились при бэкапе" ;;
  *) NODES_NOTE="в архиве их нет — бэкап старого формата" ;;
esac
case "${QDRANT_PART}" in
  ok) QDRANT_NOTE="будет восстановлено коллекций — ${#COLLECTIONS[@]}" ;;
  partial) QDRANT_NOTE="будет восстановлено коллекций — ${#COLLECTIONS[@]}; без снимков остались: ${MISSING[*]}" ;;
  error) QDRANT_NOTE="снимков в архиве нет — не сохранились при бэкапе" ;;
  *) QDRANT_NOTE="снимков в архиве нет — бэкап старого формата" ;;
esac
[[ "${NODES_PART}" != error && "${QDRANT_PART}" != error && "${QDRANT_PART}" != partial ]] || INCOMPLETE=true

# 2. Решаем, что делать с .env: ключ шифрования должен быть тем же, каким шифровались credentials в дампе
env_value() { # env_value ИМЯ ФАЙЛ — значение переменной из .env без source
  local v
  v="$(sed -nE "s/^$1=//p" "$2" | tail -n 1)"
  if [[ "${v}" == \"*\" || "${v}" == \'*\' ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s\n' "${v}"
}

BACKUP_KEY="$(env_value N8N_ENCRYPTION_KEY "${TEMP_DIR}/.env")"
[[ -n "${BACKUP_KEY}" ]] || die "в .env из архива нет N8N_ENCRYPTION_KEY — расшифровать credentials будет невозможно."

if [[ ! -f "${ENV_FILE}" ]]; then
  ENV_MODE="restore"
  ENV_NOTE="будет восстановлен из архива (сейчас его нет)"
elif [[ "${WITH_ENV}" == true ]]; then
  ENV_MODE="replace"
  ENV_NOTE="будет заменён файлом из архива, текущий — в .env.bak.<время>"
elif [[ "$(env_value N8N_ENCRYPTION_KEY "${ENV_FILE}")" != "${BACKUP_KEY}" ]]; then
  die "N8N_ENCRYPTION_KEY в текущем .env отличается от ключа в архиве — после восстановления credentials не расшифруются.
Если текущий .env потерян или перегенерирован через init.sh, добавьте --with-env, чтобы взять .env из архива."
else
  ENV_MODE="keep"
  ENV_NOTE="текущий остаётся (ключ шифрования совпадает)"
fi

log "Архив: ${ARCHIVE} ($(du -h "${ARCHIVE}" | cut -f1))"
log ".env:  ${ENV_NOTE}"
log "Ноды:  community-ноды ${NODES_NOTE}."
log "Qdrant: ${QDRANT_NOTE}."
if [[ "${INCOMPLETE:-}" == true ]]; then
  log "⚠️ Архив неполный: того, чего в нём нет, после восстановления останется текущее состояние."
  if [[ "${ARCHIVE_GIVEN}" != true ]]; then
    log "   Что вошло в другие архивы: for f in ${BACKUP_DIR}/n8n_backup_*.tar.gz; do echo \"\$f: \$(tar -xzOf \"\$f\" ./manifest 2>/dev/null | tr '\n' ' ')\"; done"
  fi
fi
if [[ "${YES}" != true ]]; then
  [[ -t 0 ]] || die "запуск без терминала — добавьте --yes."
  read -r -p "База PostgreSQL и коллекции Qdrant из архива будут заменены, n8n будет перезапущен. Продолжить? [y/N] " answer
  [[ "${answer}" =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "Отменено."; exit 0; }
fi

case "${ENV_MODE}" in
  restore) cp "${TEMP_DIR}/.env" "${ENV_FILE}" ;;
  replace)
    cp "${ENV_FILE}" "${ENV_FILE}.bak.$(date +%Y%m%d_%H%M%S)"
    cp "${TEMP_DIR}/.env" "${ENV_FILE}"
    ;;
esac
chmod 600 "${ENV_FILE}"

set -a
source "${ENV_FILE}"
set +a
: "${POSTGRES_USER:?POSTGRES_USER не задан в .env}"
: "${POSTGRES_DB:?POSTGRES_DB не задан в .env}"
: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD не задан в .env}"
CONTAINER_NAME="${POSTGRES_CONTAINER_NAME:-n8n_ai_postgres}"
[[ "${POSTGRES_DB}" != "postgres" && "${POSTGRES_DB}" != "template1" ]] || die "восстановление в базу ${POSTGRES_DB} не поддерживается."
log "База:  ${POSTGRES_DB} в контейнере ${CONTAINER_NAME} будет заменена содержимым архива."

compose() { (cd "${SCRIPT_DIR}" && docker compose "$@"); }
run_psql() { # run_psql БАЗА — выполняет SQL из stdin; при ошибке печатает её и возвращает 1
  local err
  err="$(docker exec -i "${CONTAINER_NAME}" psql -U "${POSTGRES_USER}" -d "$1" -v ON_ERROR_STOP=1 -q 2>&1 >/dev/null)" \
    || { echo "psql: ${err}" >&2; return 1; }
}
row_count() { psql_query -tAc "select count(*) from ${1}" 2>/dev/null </dev/null || echo '?'; }
psql_query() { docker exec -i "${CONTAINER_NAME}" psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -v ON_ERROR_STOP=1 -q "$@"; }
sql_id() { printf '"%s"' "${1//\"/\"\"}"; }  # Идентификатор SQL
sql_lit() { printf "'%s'" "${1//\'/\'\'}"; } # Строковый литерал SQL

qdrant_api() { # qdrant_api МЕТОД ПУТЬ — ответ Qdrant, последняя строка — HTTP-код (000, если curl не подключился)
  local args=(-sS -m "${QDRANT_TIMEOUT}" -X "$1")
  [[ -n "${QDRANT_API_KEY:-}" ]] && args+=(-H "api-key: ${QDRANT_API_KEY}")
  curl "${args[@]}" -w '\n%{http_code}' "${QDRANT_URL}$2" || printf '\n000'
}
http_code() { printf '%s\n' "$1" | tail -n 1; }
http_body() { printf '%s\n' "$1" | sed '$d'; }
json_names() { grep -oE '"name":"[^"\\]*"' | sed -E 's/^"name":"//; s/"$//'; } # Все "name" из JSON-массива Qdrant

# Если с текущим состоянием что-то не так, продолжаем только с --force
keep_or_abort() {
  if [[ "${FORCE}" == true ]]; then
    log "⚠️ $* — продолжаю (--force)."
  else
    die "$*. Данные не изменены. Если текущее состояние не нужно — добавьте --force."
  fi
}

# 3. Останавливаем n8n (единственный пишущий в базу) и поднимаем PostgreSQL
log "Останавливаю n8n на время восстановления..."
RESTART_N8N_ON_FAIL="$([[ -n "$(compose ps --status running -q n8n)" ]] && echo true || echo false)"
compose stop n8n >/dev/null 2>&1 || true
[[ -z "$(compose ps --status running -q n8n)" ]] || die "не удалось остановить n8n."

log "Запускаю PostgreSQL..."
if ! OUT="$(compose up -d --wait --wait-timeout 120 postgres 2>&1)"; then
  die "PostgreSQL не стал здоровым за 120 с. Если том с данными повреждён, удалите его вручную и повторите.
${OUT}"
fi

# 4. Страховочная копия текущего состояния — из неё можно откатиться этим же скриптом.
#    Код 2 от backup.sh означает, что копия неполная (например, Qdrant был недоступен)
DB_HAS_DATA="$(psql_query -tAc "select to_regclass('public.workflow_entity') is not null" 2>/dev/null </dev/null || echo unknown)"
case "${DB_HAS_DATA}" in
  t)
    SNAPSHOT_RC=0
    "${SCRIPT_DIR}/backup.sh" pre_restore || SNAPSHOT_RC=$?
    case "${SNAPSHOT_RC}" in
      0) log "Для отката: ./restore.sh backups/$(ls -1 "${BACKUP_DIR}" | grep '^pre_restore_' | tail -n 1)" ;;
      2) log "⚠️ Страховочная копия неполная — в ней нет части данных (см. backup.log). Для отката: ./restore.sh backups/$(ls -1 "${BACKUP_DIR}" | grep '^pre_restore_' | tail -n 1)" ;;
      *) keep_or_abort "страховочная копия текущего состояния не создалась" ;;
    esac
    ;;
  f) log "Текущая база пустая — страховочная копия не нужна." ;;
  *) keep_or_abort "текущая база не читается" ;;
esac

# 5. Заливаем дамп во временную базу. Ошибки на этом этапе оставляют текущую базу нетронутой
log "Загружаю дамп во временную базу ${POSTGRES_DB}_restore_tmp..."
run_psql postgres <<SQL || die "не удалось создать временную базу."
DROP DATABASE IF EXISTS $(sql_id "${POSTGRES_DB}_restore_tmp") WITH (FORCE);
CREATE DATABASE $(sql_id "${POSTGRES_DB}_restore_tmp") OWNER $(sql_id "${POSTGRES_USER}");
SQL
TMP_DB="${POSTGRES_DB}_restore_tmp"
run_psql "${TMP_DB}" < "${TEMP_DIR}/dump.sql" \
  || die "дамп не загрузился — архив повреждён или несовместим. Текущая база не изменена."
TMP_DB="" # Загружен целиком: временную базу больше не удаляем автоматически

# 6. Подмена. Пароль роли — из .env: при восстановлении на другую машину он может отличаться от пароля в томе
RESTART_N8N_ON_FAIL=false # С этого момента база меняется — n8n оставляем остановленным
run_psql postgres <<SQL || die "не удалось заменить базу. Восстановленные данные сохранены в базе ${POSTGRES_DB}_restore_tmp."
DROP DATABASE $(sql_id "${POSTGRES_DB}") WITH (FORCE);
ALTER DATABASE $(sql_id "${POSTGRES_DB}_restore_tmp") RENAME TO $(sql_id "${POSTGRES_DB}");
ALTER ROLE $(sql_id "${POSTGRES_USER}") WITH PASSWORD $(sql_lit "${POSTGRES_PASSWORD}");
SQL

# 7. Community-ноды — в том n8n_data, пока n8n остановлен: он загрузит их при первом же запуске.
#    Пишем тем же одноразовым контейнером от пользователя node, поэтому права остаются верными
NODES_DONE=false
if [[ "${NODES_PART}" == ok ]]; then
  log "Восстанавливаю community-ноды в том n8n_data..."
  if (cd "${SCRIPT_DIR}" && docker compose run --rm --no-deps -T --entrypoint sh n8n -c 'rm -rf /home/node/.n8n/nodes && tar -xzf - -C /home/node/.n8n') \
    < "${TEMP_DIR}/nodes.tar.gz" > /dev/null 2> "${TEMP_DIR}/stage.err"; then
    NODES_DONE=true
  else
    PROBLEMS+=("community-ноды не восстановлены: $(tail -n 1 "${TEMP_DIR}/stage.err" | cut -c1-160)")
  fi
fi

# 8. Qdrant: загрузка снимка заменяет содержимое коллекции целиком, а если коллекции нет — создаёт её.
#    Сначала удалять коллекцию не нужно: при сбое загрузки она останется в прежнем виде
QDRANT_DONE=false
if [[ "${QDRANT_PART}" == ok || "${QDRANT_PART}" == partial ]]; then
  if ! command -v curl > /dev/null 2>&1; then
    PROBLEMS+=("Qdrant не восстановлен: не найден curl")
  else
    log "Запускаю Qdrant и восстанавливаю коллекции..."
    if ! OUT="$(compose up -d qdrant 2>&1)"; then
      PROBLEMS+=("Qdrant не запущен: $(tail -n 1 <<< "${OUT}")")
    else
      READY=false
      for ((i = 0; i < QDRANT_WAIT; i += 2)); do
        RESPONSE="$(qdrant_api GET /collections)"
        CODE="$(http_code "${RESPONSE}")"
        [[ "${CODE}" == 200 ]] && { READY=true; break; }
        [[ "${CODE}" == 401 || "${CODE}" == 403 ]] && break # Ключ отклонён — ждать нечего
        sleep 2
      done
      if [[ "${READY}" != true ]]; then
        if [[ "${CODE}" == 401 || "${CODE}" == 403 ]]; then
          PROBLEMS+=("Qdrant отклонил ключ API (HTTP ${CODE}) — проверьте QDRANT_API_KEY в .env")
        else
          PROBLEMS+=("Qdrant не ответил за ${QDRANT_WAIT} с. Если том qdrant_data повреждён, удалите его вручную (docker compose down && docker volume rm <проект>_qdrant_data) и повторите запуск")
        fi
      else
        mapfile -t LOCAL_COLLECTIONS < <(http_body "${RESPONSE}" | json_names)
        QDRANT_DONE=true
        for name in "${COLLECTIONS[@]}"; do
          enc="$(url_encode "${name}")"
          UPLOAD_ARGS=(-sS -m "${QDRANT_TIMEOUT}")
          [[ -n "${QDRANT_API_KEY:-}" ]] && UPLOAD_ARGS+=(-H "api-key: ${QDRANT_API_KEY}")
          CODE="$(curl "${UPLOAD_ARGS[@]}" -F "snapshot=@${TEMP_DIR}/qdrant/${enc}.snapshot" \
            -o "${TEMP_DIR}/qdrant.response" -w '%{http_code}' \
            "${QDRANT_URL}/collections/${enc}/snapshots/upload?wait=true&priority=snapshot" || true)"
          if [[ "${CODE}" == 200 ]]; then
            log "   коллекция «${name}» восстановлена"
            # Qdrant оставляет загруженный файл у себя — удаляем, как backup.sh удаляет снятые снимки
            qdrant_api DELETE "/collections/${enc}/snapshots/$(url_encode "${enc}.snapshot")" > /dev/null
          else
            QDRANT_DONE=false
            PROBLEMS+=("Qdrant: коллекция «${name}» не восстановлена (HTTP ${CODE}): $(head -c 200 "${TEMP_DIR}/qdrant.response" 2>/dev/null)")
          fi
        done
        LEFT=()
        for local_name in "${LOCAL_COLLECTIONS[@]}"; do
          FOUND=false
          for name in "${COLLECTIONS[@]}"; do [[ "${name}" == "${local_name}" ]] && FOUND=true; done
          [[ "${FOUND}" == true ]] || LEFT+=("${local_name}")
        done
        (( ${#LEFT[@]} == 0 )) || log "Коллекции, которых нет в архиве, оставлены без изменений: ${LEFT[*]}"
      fi
    fi
  fi
fi

# 9. Поднимаем стек и ждём готовности n8n (подключение к БД + миграции)
log "Запускаю стек..."
if ! OUT="$(compose up -d 2>&1)"; then
  die "стек не запустился. База восстановлена, смотрите docker compose logs.
${OUT}"
fi

EXIT_CODE=0
if command -v curl > /dev/null 2>&1; then
  URL="http://localhost:${N8N_PORT:-5678}/healthz/readiness"
  READY=false
  for ((i = 0; i < HEALTH_TIMEOUT; i += 5)); do
    if curl -fsS -m 4 -o /dev/null "${URL}" 2>/dev/null; then READY=true; break; fi
    sleep 5
  done
  if [[ "${READY}" == true ]]; then
    log "n8n готов (${URL})"
  else
    EXIT_CODE=1
    log "⚠️ n8n не ответил на ${URL} за ${HEALTH_TIMEOUT} с. Логи: docker compose logs n8n"
    if compose logs --no-color --tail 200 n8n 2>/dev/null | grep -qi "Mismatching encryption keys"; then
      log "   В логах n8n ошибка Mismatching encryption keys: ключ в томе n8n_data не совпадает с N8N_ENCRYPTION_KEY."
    fi
  fi
else
  log "curl не найден — готовность n8n не проверена."
fi

log "В базе после восстановления: workflows — $(row_count workflow_entity), credentials — $(row_count credentials_entity)."
[[ "${NODES_DONE}" != true ]] || log "Community-ноды восстановлены из архива."
[[ "${QDRANT_DONE}" != true ]] || log "Qdrant: восстановлено коллекций — ${#COLLECTIONS[@]}."
PACKAGES="$(row_count installed_packages)"
if [[ "${PACKAGES}" != "?" && "${PACKAGES}" != "0" && "${NODES_DONE}" != true ]]; then
  log "⚠️ Файлы community-нод не восстановлены из архива, а в базе записано community-нод: ${PACKAGES}. Если они не установлены в текущем томе n8n_data, workflows с ними не заработают — переустановите их в n8n или восстановите архив, в котором они есть."
fi
if (( ${#PROBLEMS[@]} > 0 )); then
  EXIT_CODE=1
  for problem in "${PROBLEMS[@]}"; do log "⚠️ ${problem}"; done
  log "База и .env восстановлены. Устраните причину и повторите запуск, чтобы восстановить остальное."
fi
[[ "${EXIT_CODE}" == 0 ]] && log "✅ Восстановление завершено."
exit "${EXIT_CODE}"
