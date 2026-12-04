# RAG-помощник на своём стеке: загрузка документов и чат по базе знаний

Два workflow для n8n 2.49.7 лежат рядом в [workflows/](workflows/) (проверены прогоном на стенде:
загрузка `.txt` / `.docx` / `.pdf` с текстовым слоем, отклонение сканов и `.doc`, повторная загрузка
без дублей, ответы по трём документам и честное «нет информации» вне базы):

| Файл | Что делает |
|---|---|
| [RAG 1 — Загрузка документа в базу знаний (Qdrant + RouterAI).json](workflows/RAG%201%20%E2%80%94%20%D0%97%D0%B0%D0%B3%D1%80%D1%83%D0%B7%D0%BA%D0%B0%20%D0%B4%D0%BE%D0%BA%D1%83%D0%BC%D0%B5%D0%BD%D1%82%D0%B0%20%D0%B2%20%D0%B1%D0%B0%D0%B7%D1%83%20%D0%B7%D0%BD%D0%B0%D0%BD%D0%B8%D0%B9%20%28Qdrant%20%2B%20RouterAI%29.json) | Форма: файл → текст → фрагменты → embeddings (RouterAI) → коллекция Qdrant |
| [RAG 2 — Помощник по базе знаний (LiteLLM + RouterAI + Qdrant).json](workflows/RAG%202%20%E2%80%94%20%D0%9F%D0%BE%D0%BC%D0%BE%D1%89%D0%BD%D0%B8%D0%BA%20%D0%BF%D0%BE%20%D0%B1%D0%B0%D0%B7%D0%B5%20%D0%B7%D0%BD%D0%B0%D0%BD%D0%B8%D0%B9%20%28LiteLLM%20%2B%20RouterAI%20%2B%20Qdrant%29.json) | Чат и API: вопрос → embeddings → поиск в Qdrant → ответ LLM только по найденному, иначе «нет информации» |

Это переработанные версии примеров «Загрузка документов и чат по базе» и «Агент с RAG»: без
GigaChat-токенов, с порогом релевантности и с загрузкой файлов формы вместо вставки текста руками.

---

## 0. Что уже готово в стеке

- **LiteLLM → RouterAI** уже настроено: в `.env` — `DEFAULT_MODEL=openai/deepseek/deepseek-v3.2`
  и `PROVIDER_API_BASE=https://routerai.ru/api/v1` (ключ RouterAI стоит в `PROVIDER_API_KEY`).
  Проверка: `curl -s -H "Authorization: Bearer $(grep ^LITELLM_MASTER_KEY= .env | cut -d= -f2-)" http://localhost:4000/model/info`.
- **Qdrant** работает: `http://localhost:6333/dashboard`, ключ — `QDRANT_API_KEY` из `.env`.
  Коллекции создаются самим workflow — вручную создавать ничего не нужно.

## 1. Создать три credential в n8n (Credentials → + Add)

Выражения `$env.*` внутри нод в n8n 2.49.7 **заблокированы**, поэтому ключи — только через credentials:

1. **`LiteLLM (n8n stack)`** — тип **OpenAI** (в диалоге *Create credential* ищется как приложение
   «OpenAI»; внутри n8n это credential-тип OpenAI API):
   - API Key: значение `LITELLM_MASTER_KEY` из `.env` как обычный текст (выражения запрещены — см. выше);
   - Base URL: `http://litellm:4000` — замените предзаполненный `https://api.openai.com/v1`
     (не `localhost` — внутри сети Docker это другой хост);
   - в модели чата потом выбирается `universal-ai`.
2. **`RouterAI API (Bearer)`** — тип **Header Auth**:
   - Name: `Authorization`
   - Value: `Bearer <PROVIDER_API_KEY из .env>` (слово Bearer обязательно, пробел после него)
3. **`Qdrant API (api-key)`** — тип **Header Auth**:
   - Name: `api-key`
   - Value: `QDRANT_API_KEY` из `.env`

## 2. Импортировать и настроить workflow

**Workflow → ⋯ → Import from file** по очереди для обоих JSON из [workflows/](workflows/).

После импорта n8n пометит credential'ы как «не найдены» — в каждой такой ноде выберите свои
созданные из п.1 (подсвечиваются при открытии workflow):

- RAG 1: нода «Embeddings (RouterAI)» → *RouterAI API (Bearer)*; ноды «Создать коллекцию»,
  «Удалить старую версию», «Записать точки» → *Qdrant API (api-key)*.
- RAG 2: «Embeddings запроса» → *RouterAI API (Bearer)*; «Qdrant: поиск» → *Qdrant API (api-key)*;
  «LiteLLM (OpenAI Chat Model)» → *LiteLLM (n8n stack)*, модель — `universal-ai` (From ID).

Параметры (нода «Настройки» в каждом workflow) должны совпадать в обоих:

| Поле | По умолчанию | Смысл |
|---|---|---|
| `collection` | `kb_docs` | имя коллекции Qdrant (латиница/цифры/подчёркивания) |
| `embedding_model` | `qwen/qwen3-embedding-8b` | модель embeddings RouterAI (каталог: routerai.ru/models) |
| `dimensions` | `0` | 0 = размерность модели (у qwen3-8b — 4096); нельзя менять после создания коллекции |
| `chunk_size` / `chunk_overlap` | 1200 / 150 | размер фрагмента и перекрытие (только RAG 1) |
| `limit` / `score_threshold` | 6 / 0.45 | сколько фрагментов давать LLM и минимальная релевантность 0…1 (только RAG 2) |

Косинусная близость: если помощник говорит «нет информации» по темам из базы — снизьте
порог (0.35–0.4); если отвечает по посторонним темам — поднимите (0.55–0.6).

**Activate** на обоих. Если позже будете править уже активный workflow — после сохранения
активируйте его заново: в n8n 2.49.7 вебхуки исполняют опубликованную версию, а не черновик.

## 3. Как пользоваться

**Загрузка документа (RAG 1):** откройте workflow и вкладку **Form** у ноды «Форма загрузки»
(кнопка "Open form" в панели вкладок) — там адрес вида `http://localhost:5678/form/<webhookId>`.
Выберите файл (PDF с текстовым слоем, `.docx`, `.txt`, `.md`; до пары МБ) и нажмите кнопку —
через несколько секунд форма покажет итог: сколько фрагментов записано. Повторная загрузка
файла с тем же именем заменяет его старую версию. Сканы без OCR не поддерживаются (придёт
«не найден текст»), старый `.doc` пересохраните как `.docx`.

**Помощник (RAG 2):** вкладка **Chat** у ноды «Чат: вопрос» — тот же адрес после Activate:
`http://localhost:5678/webhook/<webhookId>/chat` (кнопка "Open chat" на вкладке).

**API (RAG 2):**

```bash
curl -s -X POST http://localhost:5678/webhook/ask \
  -H 'Content-Type: application/json' \
  -d '{"question": "Какая гарантия на работы?"}'
```

Ответ — обычный текст. Помощник отвечает только по содержимому базы; если релевантных
фрагментов нет (ниже порога), сразу возвращает «В базе знаний нет информации по этому вопросу…»
без вызова LLM.

## 4. Обслуживание

- Посмотреть, что в базе: `http://localhost:6333/dashboard` → коллекция `kb_docs` (количество точек).
- Очистить базу целиком: `DELETE http://localhost:6333/collections/kb_docs` (curl с заголовком
  `api-key: <QDRANT_API_KEY>`), затем заново загрузить документы (коллекция пересоздастся
  с нужной размерностью).
- Бэкап стека `./backup.sh` снимает и коллекции Qdrant; восстановление — `./restore.sh`.
- Chat-LLM и его модель меняются в `.env` (`DEFAULT_MODEL`, `PROVIDER_API_KEY`, `PROVIDER_API_BASE`)
  с последующим `docker compose up -d litellm`; chat-workflow и его credential не трогаются.
  Embeddings — исключение: они ходят в RouterAI напрямую, минуя LiteLLM. При смене ключа RouterAI
  обновите credential «RouterAI API (Bearer)», при смене embeddings-модели — параметр `embedding_model`
  в обоих workflow и пересоздайте коллекцию (изменится размерность векторов).
