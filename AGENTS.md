# AGENTS.md — проект n8n-ai-stack (инструкция для ИИ-агентов)

> Документация для людей — `README.md`, но она местами расходится с кодом (см. «Расхождения README с кодом»).
> Источник истины — `docker-compose.yml`, `litellm_config.yaml`, `init.sh`, `backup.sh`, `restore.sh`.

## Что это за проект

Локальный стек ИИ-автоматизации на Docker Compose: **n8n** (оркестратор workflows) + **PostgreSQL** (его БД) +
**Qdrant** (векторная БД для RAG) + **LiteLLM** (OpenAI-совместимый шлюз к внешнему LLM-провайдеру).
n8n обращается к LiteLLM как к обычному OpenAI, поэтому смена провайдера или модели — это правка
`DEFAULT_MODEL` и `PROVIDER_API_KEY` в `.env` (для OpenAI-совместимых агрегаторов — ещё `PROVIDER_API_BASE`), без изменений в n8n.

Кода приложения, тестов, линтеров и CI нет: весь репозиторий — compose-файл, конфиг LiteLLM,
три bash-скрипта и README.

## Состав стека

| Сервис (compose) | Контейнер | Образ | Порт на хосте | Данные |
|---|---|---|---|---|
| `postgres` | `n8n_ai_postgres` | `postgres:16-alpine` | нет | том `postgres_data`: всё содержимое n8n (workflows, credentials, executions) |
| `qdrant` | `n8n_ai_qdrant` | `qdrant/qdrant:latest` | 6333 (HTTP) | том `qdrant_data`; доступ по `QDRANT_API_KEY` |
| `litellm` | `n8n_ai_litellm` | `ghcr.io/berriai/litellm:main-latest` | 4000 | нет |
| `n8n` | `n8n_ai_app` | `n8nio/n8n:latest` | `${N8N_PORT:-5678}` | том `n8n_data` (`/home/node/.n8n`: `config` с `encryptionKey`, community-ноды в `nodes/`); bind-mount `./shared` → `/data/shared` |

`./shared` в репозитории и в `.gitignore` отсутствует — Docker создаёт каталог при первом запуске.
Полные имена томов — с префиксом проекта: `n8n-ai-stack_postgres_data` и т.д.

n8n 2.49.7 (`n8nio/n8n:latest` на 2026-11-26) при старте предупреждает: «Postgres 16 is outside the supported
range and receives compatibility support only. Upgrade to Postgres 17 or newer» — стек на `postgres:16-alpine`
работает, но для n8n это уже не поддерживаемая версия.

Все контейнеры в одной сети `n8n_network` и видят друг друга по имени сервиса:

| Куда | Из n8n (и любого контейнера) | С хоста |
|---|---|---|
| PostgreSQL | `postgres:5432` | только через `docker exec` — порт наружу не публикуется |
| LiteLLM | `http://litellm:4000` | `http://localhost:4000` |
| Qdrant | `http://qdrant:6333` | `http://localhost:6333/dashboard` |
| n8n UI | — | `http://localhost:5678` |

Подключение n8n к LiteLLM — credential типа *OpenAI API*: API Key — `$env.LITELLM_MASTER_KEY`
(весь `.env` попадает в контейнер n8n через `env_file`) либо значение вручную; Base URL —
`http://litellm:4000`; Model — `universal-ai` (alias из `litellm_config.yaml`).

Готовность n8n — `GET /healthz/readiness` (200, когда база подключена и миграции применены); `/healthz`
отвечает 200, даже если база недоступна, и годится только как проверка «процесс слушает порт».

## Файлы

| Файл | Роль |
|---|---|
| `docker-compose.yml` | 4 сервиса, тома, сеть. Секреты — только ссылками `${VAR}` из `.env`; дефолты — `${VAR:-значение}` |
| `litellm_config.yaml` | Один alias `universal-ai` → `DEFAULT_MODEL` (+ `api_base` из `PROVIDER_API_BASE`); значения читаются через `os.environ/` |
| `.env.example` | Шаблон `.env`; генерируемые значения помечены `__GENERATE__` |
| `init.sh` | Разовый запуск: создаёт `.env` (права 600) и вписывает `POSTGRES_PASSWORD`, `QDRANT_API_KEY`, `LITELLM_MASTER_KEY`, `N8N_ENCRYPTION_KEY` |
| `backup.sh` | Бэкап → `backups/<префикс>_<ГГГГММДД_ЧЧММСС>.tar.gz` (права 600; префикс по умолчанию `n8n_backup`, `pre_restore` — страховочная копия перед восстановлением). Внутри: `manifest`, `dump.sql`, `.env`, `nodes.tar.gz` (каталог `nodes` из тома `n8n_data`), `qdrant/<имя>.snapshot` на каждую коллекцию. Код выхода: 0 — архив полный, 2 — создан, но неполный, 1 — архива нет. Лог `backups/backup.log` |
| `restore.sh` | Восстановление из архива `backup.sh` по его `manifest`: `.env`, замена базы PostgreSQL (дамп сначала грузится во временную базу, текущее состояние снимается в `pre_restore_*`), community-ноды в том `n8n_data`, коллекции Qdrant. Перезаписывает базу и коллекции из архива — на рабочем стеке запускать только по просьбе пользователя |
| `docs/` | Документация: `docs/rag-assistant.md` — RAG-помощник (загрузка документов и чат по базе знаний), `docs/workflows/` — готовые workflow для импорта в n8n. При изменении поведения workflow или стека, о котором написано там, обновлять вместе с кодом |
| `.env` | Реальные секреты, в `.gitignore`. Вручную заполняются `PROVIDER_API_KEY` (обязательно), `DEFAULT_MODEL` (с префиксом провайдера LiteLLM) и `PROVIDER_API_BASE` (только для OpenAI-совместимых агрегаторов — грабли 13) |

В `.env.example` есть переменные, не используемые в compose: `POSTGRES_PORT` (не читает ни один сервис;
комментарий про «внешний порт для отладки с хоста» неверен — порт не публикуется) и `N8N_BASIC_AUTH_*`
(`init.sh` их не генерирует, в контейнер n8n они попадают только через `env_file`).

Окончательное имя получает только проверенный архив: недописанный остаётся `*.part`, и `restore.sh` его не выбирает.
Что вошло в архив, описывает `manifest` (`nodes=` и `qdrant=` принимают `ok`, `partial` или `error`; далее строки
`collection=` и `missing=`). Архив без манифеста — старый формат (только база и `.env`), `restore.sh` его принимает.

## Команды

```bash
./init.sh                             # только если .env ещё нет (env_file у n8n обязателен)
docker compose up -d                  # запуск; применяет правки .env и compose
docker compose ps
docker compose logs -f n8n            # n8n | litellm | postgres | qdrant — имена сервисов
docker compose down                   # остановка, тома остаются
./backup.sh                           # нужны запущенные postgres и Qdrant, .env и curl; код 2 — архив неполный
./restore.sh [архив] [-y] [--with-env] [--force]    # .env + база + community-ноды + Qdrant; перезаписывает их
docker exec -it n8n_ai_postgres psql -U n8n -d n8n   # база с хоста; пользователь и имя БД — из .env
```

Проверка без запуска (обе команды молчат при успехе):

```bash
docker compose config --quiet         # compose + интерполяция .env
bash -n init.sh backup.sh restore.sh  # синтаксис скриптов; shellcheck на машине нет
```

Откат восстановления — `./restore.sh backups/pre_restore_<метка_времени>.tar.gz`.
`.env` берётся из архива автоматически, только если текущего нет; при другом ключе шифрования `restore.sh`
останавливается — нужно явно добавить `--with-env`.

## Ключевые грабли

1. **`.env` — реальные секреты.** Не выводить его содержимое и не переносить значения в README, этот файл,
   коммиты и логи. В открытом виде секреты печатают `docker compose config` без `--quiet`, `docker inspect`
   и `docker compose exec n8n env`. Список ключей без значений: `sed -E 's/=.*//' .env`.
2. **`N8N_ENCRYPTION_KEY` неизменяем.** Им зашифрованы credentials в Postgres; при несовпадении с ключом
   в томе `n8n_data` n8n не стартует (`Mismatching encryption keys`). Поэтому `init.sh` запускается один раз:
   если `.env` уже есть, повторный запуск (он перегенерирует все ключи) — только по явной просьбе.
3. **Удаление томов — это потеря всего.** `docker compose down -v` и `docker volume rm`, а для
   остановленного стека ещё и `docker system prune --volumes` стирают workflows и credentials
   (`postgres_data`), `config` с ключом шифрования (`n8n_data`) и коллекции Qdrant (`qdrant_data`).
   Только по явной просьбе и после `./backup.sh`.
4. **`docker compose restart` не перечитывает `.env` и compose.** Окружение контейнера фиксируется при его
   создании. После правок — `docker compose up -d [сервис]`: Compose пересоздаст контейнеры с изменившимся
   конфигом. `restart litellm` после смены `DEFAULT_MODEL` или `PROVIDER_API_KEY` оставит старые значения.
5. **`litellm_config.yaml` читает окружение только как `os.environ/VAR`.** Compose не подставляет `${VAR}`
   внутри смонтированных файлов: LiteLLM получает буквальную `${DEFAULT_MODEL}` и падает с
   `LLM Provider NOT provided` (следом `No connected db`). Новая переменная для LiteLLM — сразу в трёх
   местах: `.env` и `.env.example`, явный список `environment:` сервиса в compose (`env_file` есть только
   у n8n) и сам конфиг. После правки конфига — `docker compose up -d --force-recreate litellm`.
6. **`localhost` внутри контейнера — это сам контейнер, а не хост.** В узлах n8n, обращающихся к сервисам
   стека, указывать имена сервисов (таблица выше).
7. **Имя сервиса ≠ имя контейнера.** Команды `docker compose` принимают имена сервисов (`postgres`, `n8n`),
   `docker exec` — имена контейнеров (`n8n_ai_postgres`, `n8n_ai_app`). `restore.sh` работает с сервисами
   compose `n8n`, `postgres` и `qdrant`, `backup.sh` ищет контейнер по `POSTGRES_CONTAINER_NAME` из `.env`,
   и оба обращаются к Qdrant по `http://localhost:6333` (порт публикации из compose): переименование в compose
   или смена порта тянут за собой правку `.env.example`, `.env` и скриптов.
8. **Плавающие теги образов.** `n8nio/n8n:latest`, `qdrant/qdrant:latest` и `ghcr.io/berriai/litellm:main-latest`
   не зафиксированы (пин только у `postgres:16-alpine`): после `docker compose pull` или запуска на другой
   машине версии меняются без единой правки в репозитории. Если «вчера работало» — первым делом сверить
   версию образа в контейнере.
9. **`.env` разбирают два парсера.** Compose — для интерполяции `${VAR}` и через `env_file`,
   `backup.sh` и `restore.sh` — через `source` под `set -euo pipefail`. Значения обязаны подходить обоим:
   без пробелов, кавычек и `$`.
10. **Бэкап покрывает всё, кроме `./shared`.** Базу, `.env`, community-ноды и коллекции Qdrant `restore.sh`
    заменяет содержимым архива; коллекции Qdrant, которых в архиве нет, не трогает и перечисляет. Если при
    бэкапе часть не снялась, архив выходит неполным (код 2, это записано в `manifest`); такой же неполной
    выходит и страховочная копия `pre_restore_*` — `restore.sh` в этом случае продолжает с предупреждением.
11. **API снимков Qdrant (проверено на 1.20.2).** Снимок создаётся `POST /collections/{имя}/snapshots?wait=true`,
    скачивается `GET …/snapshots/{имя_снимка}`, а восстанавливается **только** `POST …/snapshots/upload`
    с телом `multipart/form-data` и полем `snapshot` (`PUT` и сырое тело отклоняются). Снимок пишется
    в слой контейнера (`/qdrant/snapshots`, не в том) — на диске Docker нужен запас места размером
    с самую большую коллекцию. Qdrant подставляет имя
    коллекции в имя файла снимка, поэтому в URL кодируются и имя коллекции, и имя снимка. Загрузка заменяет
    коллекцию целиком и создаёт её, если той не было; копия загруженного снимка остаётся на сервере
    в `/qdrant/snapshots`, оба скрипта её удаляют. Каталог `/qdrant/snapshots/tmp/upload` должен существовать
    (он в образе, а не в томе) — без него загрузка падает с 500. Qdrant отклоняет имена коллекций с `"`, `\`,
    `/` и `?` (422), поэтому JSON его ответов читается без jq — регулярным выражением по `"name":"…"`.
12. **Community-ноды** лежат в `nodes/node_modules` тома `n8n_data` (даже маленький пакет с зависимостями —
    десятки МБ), список пакетов — в БД (`installed_packages`). Скрипты читают и пишут этот каталог одноразовым
    контейнером `docker compose run --rm --no-deps -T --entrypoint … n8n` от пользователя `node`, поэтому им
    не важно, запущен ли n8n.
13. **`DEFAULT_MODEL` без префикса `openai/` уводит запросы мимо OpenAI-совместимых агрегаторов** (RouterAI,
    VseGPT…). LiteLLM выводит провайдера из имени модели (`deepseek/...` → api.deepseek.com), и ключ агрегатора
    получает `401 Authentication Fails`. Для агрегаторов нужны `DEFAULT_MODEL=openai/<модель>` и
    `PROVIDER_API_BASE=https://…/v1`; маршрут проверяется по `GET /model/info` шлюза (`api_base` и префикс модели,
    ключи LiteLLM не показывает).

## Расхождения README с кодом

Сверено по коммиту `dc5255f`; раздел о бэкапе приведён в соответствие с кодом вместе с добавлением
`restore.sh`. При правке, затрагивающей строку таблицы, исправлять соответствующее место в README и
удалять строку отсюда; при любом изменении поведения (имена, команды, формат бэкапа) README обновлять
вместе с кодом.

| Что | В README | На самом деле |
|---|---|---|
| Контейнеры | `n8n_postgres`, `n8n_qdrant`, `n8n_litellm`, `n8n_main` | `n8n_ai_postgres`, `n8n_ai_qdrant`, `n8n_ai_litellm`, `n8n_ai_app` |
| Пользователь и БД в командах `psql` и `pg_isready` | `n8n_user`, `n8n_db` | `POSTGRES_USER` и `POSTGRES_DB` из `.env` (в шаблоне — `n8n` и `n8n`) |
| Что генерирует `init.sh` | `POSTGRES_PASSWORD`, `N8N_ENCRYPTION_KEY`, `N8N_BASIC_AUTH_PASSWORD`; `LITELLM_MASTER_KEY` вписать вручную | `POSTGRES_PASSWORD`, `QDRANT_API_KEY`, `LITELLM_MASTER_KEY`, `N8N_ENCRYPTION_KEY`; вручную — `PROVIDER_API_KEY` и `DEFAULT_MODEL` |

## Соглашения по правкам

- Стиль — как в окружении: документация, комментарии и вывод скриптов на русском; сообщения коммитов
  в истории короткие, на английском.
- Bash: `#!/usr/bin/env bash` и `set -euo pipefail`; `SCRIPT_DIR=…` первой рабочей строкей — скрипты
  запускаются из cron по абсолютному пути, путей относительно текущего каталога быть не должно;
  переменные в `"${var}"`; повторяющийся вывод — через функцию (`log()`); сообщения пользователю
  с префиксом-эмодзи (`✅` `⚠️` `❌`). Аргументы `curl` — в массив (`args=(-H "api-key: …")`): незакавыченный
  `${VAR:+-H "…"}` bash разбивает по пробелам вместе с кавычками.
- YAML: отступ 2 пробела, комментарии-заголовки на русском с нумерацией разделов.
- Новая переменная окружения — сквозная правка: `.env.example` → `init.sh` (если значение генерируется —
  новая ветка `case`) → `environment:` нужного сервиса в compose → `litellm_config.yaml` (если её читает LiteLLM).
- Перед сдачей: `docker compose config --quiet` и `bash -n init.sh backup.sh restore.sh`; изменения в
  compose, `.env.example` или конфиге LiteLLM — запуском `docker compose up -d` с просмотром логов, если
  стек уже развёрнут или пользователь об этом попросил.
- `backup.sh` и `restore.sh` проверяются только прогоном на стенде, а не на рабочем стеке. Стенд
  (`setup-stand.sh`, `e2e.sh`) лежит в `~/.cache/n8n-restore-test` — вне репозитория и не в `/tmp`, который
  чистят при перезагрузке: копия `docker-compose.yml` с override (свои `container_name`, настоящий Qdrant
  на `127.0.0.1:6333`, заглушка вместо LiteLLM) и тестовый `.env` с `COMPOSE_PROJECT_NAME=n8n-restore-test`.
  Реальный `.env` в стенде не участвует.
- Коммит и пуш — только по явной просьбе пользователя (ветка `main`, remote `origin` на GitHub).
