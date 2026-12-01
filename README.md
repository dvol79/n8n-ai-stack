Оптимизированный стек для локальной автоматизации с ИИ на базе **n8n**, **PostgreSQL**, **Qdrant** и **LiteLLM**.

Архитектура специально спроектирована для эффективной работы на оборудовании с ограниченными ресурсами (например, Intel Core i5-3470S, 16 ГБ RAM), перенося тяжелые вычисления ИИ на внешний API через универсальный прокси-шлюз, что исключает vendor lock-in и позволяет мгновенно менять провайдера LLM без перенастройки workflows.

---

## 📑 Содержание

- [Архитектура стека](#архитектура-стека)
- [Предварительные требования](#-предварительные-требования)
- [Структура файлов](#-структура-файлов)
- [Быстрый старт](#-быстрый-старт)
- [Настройка n8n с LiteLLM](#n8n-litellm)
- [Бэкап и восстановление](#-бэкап-и-восстановление)
- [Смена провайдера ИИ](#-смена-провайдера-ии-без-перенастройки-n8n)
- [Устранение неполадок](#-устранение-неполадок-troubleshooting)
- [Полезные команды](#-полезные-команды)
- [Документация: RAG-помощник](docs/rag-assistant.md)

---

## Архитектура стека

| Сервис | Контейнер | Назначение | Потребление RAM (примерно) |
|--------|-----------|------------|----------------------------|
| **PostgreSQL** | `n8n_postgres` | Надежное хранение данных n8n (workflow, executions) | ~150 МБ |
| **Qdrant** | `n8n_qdrant` | Локальная векторная база данных для RAG-сценариев | ~200–500 МБ |
| **LiteLLM** | `n8n_litellm` | Универсальный OpenAI-совместимый API-шлюз | ~100–200 МБ |
| **n8n** | `n8n_main` | Движок автоматизации и оркестрации | ~1–1.5 ГБ |

> **Итоговая нагрузка:** ~2–3 ГБ RAM, минимальная нагрузка на CPU.

---

## 📋 Предварительные требования

1. Установленные **Docker** и **Docker Compose**.
2. Утилита `openssl` (для генерации криптографически стойких ключей в `init.sh`).
3. Утилита `curl` (снимки Qdrant в `backup.sh`; загрузка снимков и проверка готовности n8n в `restore.sh`).
4. API-ключ от любого LLM-провайдера:
   - [RouterAI](https://routerai.ru/) — российский агрегатор моделей (платежи в рублях)
   - [OpenRouter](https://openrouter.ai/) — агрегатор с сотнями моделей
  - [DeepSeek](https://platform.deepseek.com/) — дешевый и мощный
  - [OpenAI](https://platform.openai.com/) — оригинал
  - Любой другой OpenAI-совместимый API

---

## 📁 Структура файлов

В директории проекта должны находиться следующие файлы:

```
n8n-ai-stack/
├── docker-compose.yml       # Оркестрация контейнеров
├── litellm_config.yaml      # Конфигурация маршрутизации LiteLLM
├── .env.example             # Шаблон переменных окружения
├── init.sh                  # Скрипт генерации секретов
├── backup.sh                # Бэкап (база n8n + .env + community-ноды + Qdrant)
├── restore.sh               # Восстановление из архива backup.sh
├── docs/                    # Документация
│   ├── rag-assistant.md     # RAG-помощник: загрузка документов и чат по базе знаний
│   └── workflows/           # Готовые workflow для импорта в n8n
└── README.md                # Этот файл
```

---

## 🚀 Быстрый старт

### Шаг 1: Подготовка файлов

Сделайте bash-скрипты исполняемыми:
```bash
chmod +x init.sh backup.sh restore.sh
```

### Шаг 2: Генерация секретов

Запустите скрипт инициализации. Он создаст файл `.env` со случайными надежными паролями и ключами:
```bash
./init.sh
```

Скрипт сгенерирует:
- `POSTGRES_PASSWORD` — пароль для базы данных
- `N8N_ENCRYPTION_KEY` — ключ шифрования n8n (критически важен!)
- `N8N_BASIC_AUTH_PASSWORD` — пароль для базовой аутентификации

> ⚠️ **ВАЖНО:** Сохраните выведенные в консоль ключи (особенно `N8N_ENCRYPTION_KEY`). После первого запуска n8n изменение этого ключа приведет к безвозвратной потере доступа ко всем сохраненным credentials.

### Шаг 3: Добавление недостающих ключей

Откройте созданный файл `.env` и вручную добавьте ключ и модель для LiteLLM (они не генерируются автоматически):

```env
# --- LiteLLM (Универсальный шлюз) ---
LITELLM_MASTER_KEY=sk-придумайте_любую_длинную_строку_для_шлюза

# --- Провайдер ИИ (ОБЯЗАТЕЛЬНО!) ---
PROVIDER_API_KEY=sk-or-v1-ваш_реальный_ключ_от_openrouter_или_другого_провайдера
DEFAULT_MODEL=openrouter/deepseek/deepseek-chat
# Только для OpenAI-совместимых агрегаторов (RouterAI и т.п.), иначе оставьте пустым
PROVIDER_API_BASE=
```

`DEFAULT_MODEL` всегда начинается с префикса провайдера LiteLLM. Для агрегаторов с OpenAI-совместимым API (RouterAI, VseGPT и т.п.) префикс — `openai/`, а адрес API задаётся в `PROVIDER_API_BASE`; без этого LiteLLM пойдёт напрямую к нативному провайдеру (например, в DeepSeek) и отклонит ключ агрегатора. Готовые комбинации — в разделе [Смена провайдера ИИ](#смена-провайдера-ии-без-перенастройки-n8n).

### Шаг 4: Запуск стека

```bash
docker compose up -d
```

Проверьте статус контейнеров (все должны быть в состоянии `Up`):
```bash
docker compose ps
```

Проверьте логи на наличие ошибок:
```bash
# Логи n8n
docker compose logs -f n8n

# Логи LiteLLM
docker compose logs -f litellm

# Логи PostgreSQL
docker compose logs -f postgres

# Логи всех сервисов
docker compose logs -f
```

### Шаг 5: Первоначальная настройка n8n

1. Откройте в браузере: [http://localhost:5678](http://localhost:5678)
2. Создайте аккаунт администратора.
3. Перейдите к [настройке LiteLLM](#n8n-litellm).

---

<a id="n8n-litellm"></a>
## ⚙️ Настройка n8n с LiteLLM

LiteLLM предоставляет **OpenAI-совместимый API**, поэтому n8n "думает", что общается с OpenAI, но запросы маршрутизируются к вашему провайдеру.

### Создание Credentials

1. Перейдите по прямой ссылке: [http://localhost:5678/credentials](http://localhost:5678/credentials)
2. Нажмите **+ Add** (или Create new credential).
3. В поиске выберите **OpenAI API**.
4. Заполните поля:
   - **API Key**: `={{ $env.LITELLM_MASTER_KEY }}`
     *(Если n8n выдает ошибку при использовании выражения, просто скопируйте значение `LITELLM_MASTER_KEY` из файла `.env` и вставьте его сюда как обычный текст).*
   - **Base URL**: `http://litellm:4000` *(имя сервиса в Docker-сети; `localhost` внутри контейнера n8n — это сам контейнер, а не шлюз)*
5. Нажмите **Save**.

### Использование в workflows

В любом AI-узле (например, **OpenAI**, **AI Agent** или **Chat Model**):
1. Выберите созданные credentials.
2. В поле **Model** укажите: `universal-ai` (это имя задано в `litellm_config.yaml`).
3. Готово! Запрос уйдет через LiteLLM к вашему провайдеру.

---

## 💾 Бэкап и восстановление

Скрипт `backup.sh` складывает в один архив всё, без чего n8n нельзя вернуть в рабочее состояние:

| Что | Где хранится | Как попадает в архив |
|-----|--------------|----------------------|
| Workflows, credentials, пользователи, executions, настройки n8n | PostgreSQL (том `postgres_data`) | дамп базы `dump.sql` |
| Ключ шифрования credentials (`N8N_ENCRYPTION_KEY`) и остальные секреты | `.env` | копия файла `.env` |
| Community-ноды, установленные через *Settings → Community nodes* | том `n8n_data`, каталог `/home/node/.n8n/nodes` | `nodes.tar.gz` |
| Коллекции Qdrant: векторы, payload, настройки и индексы | том `qdrant_data` | по снимку на коллекцию: `qdrant/<имя_коллекции>.snapshot` |
| Перечень того, что вошло в архив | — | файл `manifest` |

> ⚠️ **Критически важно:** credentials лежат в базе в зашифрованном виде и расшифровываются только тем ключом `N8N_ENCRYPTION_KEY`, которым были зашифрованы. Дамп без `.env` с этим же ключом бесполезен. Поэтому `backup.sh` хранит их вместе, а `restore.sh` восстанавливает базу и `.env` из одного архива и сверяет ключ перед началом.

**В бэкап не входит** только содержимое `./shared` — это каталог для обмена файлами, а не настройки стека.

Для снимков Qdrant нужен запущенный Qdrant и утилита `curl`. На время снимка Qdrant кладёт его копию на диск Docker (вне тома `qdrant_data`), поэтому свободного места должно быть не меньше самой большой коллекции; после скачивания копия удаляется. Если Qdrant недоступен или не читается каталог community-нод, архив всё равно создаётся, но помечается неполным: `backup.sh` завершается с кодом `2`, а чего именно не хватает, записано в `manifest` и в журнале.

### Ручной запуск бэкапа

```bash
./backup.sh
```

Архив сохраняется в папку `./backups` с именем `n8n_backup_ГГГГММДД_ЧЧММСС.tar.gz`; внутри — `manifest`, `dump.sql`, `.env`, `nodes.tar.gz` и снимки Qdrant. Права на архив — `600`: внутри лежат все секреты, читать его может только владелец.

Размер архива растёт вместе с community-нодами и коллекциями Qdrant: и те и другие каждый раз сохраняются целиком.

Журнал — `./backups/backup.log`, в нём же записывается, сколько workflows и credentials было в базе на момент бэкапа. Окончательное имя получает только архив, прошедший проверку: если запись оборвалась (например, закончилось место), останется файл с суффиксом `.part`, и `restore.sh` его не увидит.

### Настройка автоматического бэкапа (Cron)

Откройте crontab:
```bash
crontab -e
```

Добавьте задачу для ежедневного бэкапа в 3:00 ночи:
```cron
0 3 * * * /абсолютный/путь/к/вашей/папке/backup.sh >> /абсолютный/путь/к/вашей/папке/backups/cron.log 2>&1
```

> **Важно:** используйте **абсолютные пути**, иначе cron не найдет файлы при запуске.

Скрипт сам ведёт журнал в `backups/backup.log`; перенаправление в `cron.log` нужно, чтобы не потерять сообщения, выданные до его открытия (например, ошибку про отсутствующий `.env`).

### Восстановление из бэкапа

```bash
./restore.sh                                             # самый свежий архив из ./backups
./restore.sh backups/n8n_backup_20261126_030000.tar.gz   # конкретный архив
```

`restore.sh` делает всё сам:

1. Проверяет архив и сверяет `N8N_ENCRYPTION_KEY` в нём с ключом в текущем `.env`.
2. Останавливает n8n (единственный, кто пишет в базу) и запускает PostgreSQL.
3. Снимает страховочную копию текущего состояния, если в базе уже есть данные n8n, — `backups/pre_restore_ГГГГММДД_ЧЧММСС.tar.gz`.
4. Загружает дамп во временную базу и, только если он загрузился без ошибок, заменяет ею основную.
5. Возвращает community-ноды в том `n8n_data` — до первого запуска n8n, чтобы он сразу их загрузил.
6. Запускает Qdrant и загружает снимки. Коллекция из архива заменяется целиком; коллекции, которых в архиве нет, остаются без изменений.
7. Запускает стек и ждёт, пока n8n подключится к базе и применит миграции.

Если дамп не загрузился или страховочная копия не снялась, восстановление прерывается: текущая база остаётся нетронутой, а n8n запускается обратно. Если не получилось с community-нодами или Qdrant, база и `.env` всё равно восстановлены: скрипт запускает n8n, перечисляет, что именно не вышло, и завершается с кодом `1` — после устранения причины его можно запустить повторно. Откатиться на состояние до восстановления можно тем же скриптом: `./restore.sh backups/pre_restore_<метка_времени>.tar.gz`. Журнал восстановлений — `./backups/restore.log`.

**Неполные и старые архивы.** Если выбран неполный архив, скрипт предупреждает об этом до начала работы и восстанавливает то, что в нём есть. Бэкапы, сделанные до того, как в архив добавились community-ноды и Qdrant, тоже восстанавливаются — в них только база и `.env`.

| Параметр | Назначение |
|----------|------------|
| `-y`, `--yes` | не спрашивать подтверждение; обязательно при запуске без терминала |
| `--with-env` | заменить текущий `.env` файлом из архива (старый сохраняется рядом как `.env.bak.<метка_времени>`) |
| `--force` | продолжить, даже если страховочная копия текущей базы не создалась |
| `-h`, `--help` | справка |

**Ключ шифрования.** Если текущего `.env` нет (новая машина), скрипт восстановит его из архива. Если он есть и ключ в нём совпадает с архивным, файл останется без изменений. Если ключ отличается, скрипт остановится: с другим ключом восстановленные credentials не расшифруются. Так бывает, когда `.env` потерян или перегенерирован через `init.sh`, — тогда добавьте `--with-env`, чтобы взять `.env` из архива.

---

## 🔄 Смена провайдера ИИ без перенастройки n8n

Благодаря LiteLLM, n8n "думает", что всегда общается с OpenAI. Чтобы сменить провайдера:

1. Откройте `.env`.
2. Измените `PROVIDER_API_KEY`, `DEFAULT_MODEL` и (для OpenAI-совместимых агрегаторов) `PROVIDER_API_BASE`.

**Примеры конфигураций:**

**RouterAI (агрегатор моделей, OpenAI-совместимый API):**
```env
PROVIDER_API_KEY=ваш_ключ_routerai
DEFAULT_MODEL=openai/deepseek/deepseek-v3.2
PROVIDER_API_BASE=https://routerai.ru/api/v1
```
Префикс `openai/` обязателен: без него LiteLLM отправит запрос в DeepSeek, а не в RouterAI, и получит `401 Authentication Fails`. Имена моделей — в [каталоге RouterAI](https://routerai.ru/models), тот же список отдаёт `GET https://routerai.ru/api/v1/models`.

**OpenRouter (агрегатор моделей):**
```env
PROVIDER_API_KEY=sk-or-v1-ваш_ключ
DEFAULT_MODEL=openrouter/deepseek/deepseek-chat
PROVIDER_API_BASE=
```

**DeepSeek напрямую:**
```env
PROVIDER_API_KEY=sk-ваш_ключ_от_deepseek
DEFAULT_MODEL=deepseek/deepseek-chat
PROVIDER_API_BASE=
```

**Локальный Ollama (если установлен на хосте):**
```env
PROVIDER_API_KEY=dummy-key
DEFAULT_MODEL=ollama/qwen2:0.5b
PROVIDER_API_BASE=
```

3. Пересоздайте контейнер LiteLLM, чтобы он подхватил новые переменные окружения (`docker compose restart` их не перечитывает):
```bash
docker compose up -d litellm
```

4. Проверьте маршрут — в ответе должен быть нужный адрес и префикс провайдера (ключи LiteLLM не выводит):
```bash
set -a; . ./.env; set +a
curl -s -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" http://localhost:4000/model/info
```

**Никакие workflow или credentials в n8n изменять не нужно!**

---

## 🛠️ Устранение неполадок (Troubleshooting)

### ❌ Ошибка: `Mismatching encryption keys` в логах n8n

**Симптом:** n8n не запускается, в логах повторяется ошибка:
```
Error: Mismatching encryption keys. The encryption key in the settings file 
/home/node/.n8n/config does not match the N8N_ENCRYPTION_KEY env var.
```

**Причина:** n8n был запущен *до* выполнения `init.sh`, или вы изменили/перегенерировали `.env` после первого запуска. n8n зашифровал данные старым ключом и отказывается работать с новым.

**Решение А (если данных еще нет — рекомендуется):**
```bash
docker compose down
docker volume ls | grep n8n_data
docker volume rm <имя_тома_n8n_data>
docker compose up -d
```

**Решение Б (если нужно сохранить данные):**
```bash
docker compose down
docker run --rm -v <имя_тома_n8n_data>:/data alpine cat /data/config
# Скопируйте значение "encryptionKey" из вывода
# Вставьте его в .env как N8N_ENCRYPTION_KEY
docker compose up -d
```

---

### ❌ Ошибка LiteLLM: `LLM Provider NOT provided. You passed model=${DEFAULT_MODEL}`

**Симптом:** в логах LiteLLM:
```
litellm.BadRequestError: LLM Provider NOT provided. 
Pass in the LLM provider you are trying to call. You passed model=\${DEFAULT_MODEL}
```

**Причина:** Docker Compose **не подставляет** переменные окружения внутрь файлов, смонтированных через `volumes`. LiteLLM видит буквальную строку `${DEFAULT_MODEL}`.

**Решение:** Убедитесь, что в файле `litellm_config.yaml` используется специальный синтаксис LiteLLM для чтения переменных:

```yaml
model_list:
  - model_name: "universal-ai"
    litellm_params:
      model: os.environ/DEFAULT_MODEL
      api_base: os.environ/PROVIDER_API_BASE
      api_key: os.environ/PROVIDER_API_KEY

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
```

После исправления:
```bash
docker compose up -d --force-recreate litellm
```

---

### ❌ Ошибка LiteLLM: `AuthenticationError ... Your api key ... is invalid`

**Симптом:** запрос к `universal-ai` возвращает 401 от нативного провайдера (например, `DeepseekException - Authentication Fails`), хотя ключ агрегатора (RouterAI, VseGPT...) верный.

**Причина:** в `DEFAULT_MODEL` нет префикса `openai/` — LiteLLM идёт напрямую к провайдеру из имени модели (`deepseek/...` → api.deepseek.com), минуя агрегатор.

**Решение:** в `.env` задайте `DEFAULT_MODEL=openai/<модель>` и `PROVIDER_API_BASE=https://<адрес API агрегатора>/v1`, затем `docker compose up -d litellm`.

---

### ❌ Ошибка LiteLLM: `No connected db`

**Симптом:** в логах LiteLLM:
```
litellm.proxy.proxy_server.user_api_key_auth(): Exception occured - No connected db.
```

**Причина:** Каскадная ошибка из-за невалидной конфигурации (см. предыдущий пункт). Как только вы исправите `litellm_config.yaml`, эта ошибка исчезнет.

---

### ❌ Ошибка `backup.sh`: `файл .env не найден`

**Симптом:** при запуске `./backup.sh`:
```
Ошибка: файл .env не найден в 
```

**Причина:** В старых версиях скрипта переменная `SCRIPT_DIR` использовалась **до** своего объявления.

**Решение:** Убедитесь, что вы используете актуальную версию `backup.sh`, где объявление `SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE}")" && pwd)"` находится **в самом начале скрипта**, до любой проверки файлов.

---

### ❌ Не могу найти раздел "Credentials" в интерфейсе n8n

**Решение:**
1. Используйте прямую ссылку: [http://localhost:5678/credentials](http://localhost:5678/credentials)
2. Или создайте credential прямо из узла: добавьте на канвас узел **OpenAI** → нажмите на поле Credential → **Create New**.

---

### ❌ n8n не видит переменные окружения из `.env`

**Симптом:** выражение `={{ $env.LITELLM_MASTER_KEY }}` возвращает пустое значение.

**Решение:**
1. Убедитесь, что переменная действительно есть в `.env` и контейнер был перезапущен после её добавления:
   ```bash
   docker compose down
   docker compose up -d
   ```
2. Если выражения в credentials не работают, вставьте значение напрямую из `.env` как обычный текст.

---

## 💡 Полезные команды

### Управление стеком

```bash
# Запуск всех сервисов в фоне
docker compose up -d

# Остановка всех сервисов
docker compose down

# Перезапуск конкретного сервиса
docker compose restart litellm
docker compose restart n8n

# Полная очистка стека ⚠️ ВНИМАНИЕ: удалит все данные!
docker compose down -v
```

### Просмотр логов

```bash
# Логи n8n
docker compose logs -f n8n

# Логи LiteLLM
docker compose logs -f litellm

# Логи PostgreSQL
docker compose logs -f postgres

# Логи всех сервисов
docker compose logs -f
```

### Диагностика

```bash
# Статус всех контейнеров
docker compose ps

# Проверка здоровья PostgreSQL
docker exec n8n_postgres pg_isready -U n8n_user -d n8n_db

# Проверка доступности LiteLLM
curl http://localhost:4000/health
```

### Доступ к Web UI

- **n8n**: [http://localhost:5678](http://localhost:5678)
- **Qdrant Dashboard**: [http://localhost:6333/dashboard](http://localhost:6333/dashboard)
  *(Введите `QDRANT_API_KEY` из вашего `.env` для входа)*
- **LiteLLM**: [http://localhost:4000](http://localhost:4000)

---

## 📚 Дополнительные ресурсы

- [Документация n8n](https://docs.n8n.io/)
- [Документация LiteLLM](https://docs.litellm.ai/)
- [Документация Qdrant](https://qdrant.tech/documentation/)
- [OpenRouter Models](https://openrouter.ai/models)

---

## 📄 Лицензия

Этот проект использует компоненты со следующими лицензиями:
- **n8n**: Sustainable Use License / n8n Enterprise License
- **PostgreSQL**: PostgreSQL License
- **Qdrant**: Apache 2.0
- **LiteLLM**: MIT