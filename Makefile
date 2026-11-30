.PHONY: actions pdp guardrail up down

# Группа smoke-проверок: make smoke G=0. Без G прогоняются все группы.
G ?=

# Locally everything runs through uv. Hexlet's checker image has no uv: it
# installs requirements.txt with pip and calls these targets with plain python.
UV := $(shell command -v uv 2>/dev/null)
RUN := $(if $(UV),uv run,)
# DEBUG: shows model texts and tool outputs,
# personal data included, so it is for development only.
LOG_LEVEL ?= DEBUG


help:
	@echo "make install    - зависимости (uv sync) и requirements.txt"
	@echo "make setup      - зависимости, схема и демо-данные (база должна быть поднята)"
	@echo "make infra      - postgres+pgvector (docker compose)"
	@echo "make migrate    - применить db/*.sql"
	@echo "make seed       - демо-данные + база знаний в Postgres"
	@echo "make up         - всё одной командой: infra и пять сервисов в tmux (сессия telco)"
	@echo "make down       - остановить пять сервисов и контейнеры"
	@echo "make stand      - стенд готового: issuer + read-MCP + моки + веб-чат (:8100)"
	@echo "make api        - backend + оркестратор (:8000)         [агенты]"
	@echo "make actions    - action-MCP (:8220)                    [контракты]"
	@echo "make pdp        - PDP с политиками Dogwood (:9100)      [права]"
	@echo "make guardrail  - guardrail-сервис (:8300)              [guardrail]"
	@echo "make snapshot   - пересчитать векторы базы знаний (нужна LM Studio)"
	@echo "make test       - модульные тесты (pytest)"
	@echo "make test-integration - тесты на настоящем Postgres (нужен Docker)"
	@echo "make smoke      - проверки по шагам, группа: make smoke G=0"
	@echo "make scenarios  - диалоговые сценарии на живой LLM      [сценарии]"
	@echo "                  S=\"65 70\" — только эти; полный прогон пишет docs/reports"
	@echo "make compare-guardrail - правила и модель guardrail на одних текстах, отчёт в docs/reports"
	@echo "make trace      - журналы одного хода, T=<trace_id>, без T — последний"
	@echo "make reset      - вернуть демо-данные моков в исходное"
	@echo "make lint       - ruff + pylint (короткие имена), F=<файлы>"
	@echo "make typecheck  - basedpyright по всему коду"
	@echo "make format     - ruff: автоисправления и форматирование, F=<файлы>"
	@echo "make inspect-mcp - все MCP-серверы в MCP Inspector, LOGIN=<пользователь>"

# requirements.txt follows uv.lock because Hexlet's checker installs from it.
# Only the [project] dependencies: --no-default-groups leaves out every group
# uv sync installs (dev tools, the guardrail's model).
install:
ifdef UV
	uv sync
	uv export --quiet --frozen --no-default-groups --no-hashes --no-emit-project --format requirements-txt -o requirements.txt
else
	python -m pip install -r requirements.txt
endif

setup: install migrate seed

test:
	uv run pytest tests/unit

# Needs Docker: Testcontainers starts a throwaway Postgres.
# POST-QA: run both folders from `make test`. Until then Hexlet's checker,
# which may have no Docker, runs only the unit tests.
test-integration:
	uv run pytest tests/integration

F ?= .
lint:
	uv run ruff check $(F)
	uv run ruff format --check $(F)
	uv run pylint $(F)

typecheck:
	uv run basedpyright app actions core services pdp guardrail \
		kb scripts stand.py tests/unit tests/integration tests/smoke.py

format:
	uv run ruff check --fix-only $(F)
	uv run ruff format $(F)

infra:
	docker compose -p operator-chat-ai up -d

# Stops the containers and keeps them and their data; `make infra` starts them again.
infra-stop:
	docker compose -p operator-chat-ai stop

migrate:
	$(RUN) python -m core.db migrate

seed:
	$(RUN) python -m core.seed

# Postgres, then the five services below in one tmux session, a pane each:
# GUARDRAIL_MODEL=1 make up passes the variable on to them.
up: infra
	./scripts/up.sh

# Stops the five services and the containers; the data stays.
down:
	./scripts/down.sh
	$(MAKE) infra-stop

# Each service gets two log levels: LOG_LEVEL for our own lines (structlog,
# core/logging.py), --log-level for uvicorn's; warning hides its line per
# HTTP request.
stand:
	LOG_LEVEL=$(LOG_LEVEL) $(RUN) uvicorn --factory stand:build_app --host 127.0.0.1 --port 8100 --log-level warning

api:
	LOG_LEVEL=$(LOG_LEVEL) $(RUN) uvicorn app.main:app --host 127.0.0.1 --port 8000 --log-level warning

actions:
	LOG_LEVEL=$(LOG_LEVEL) $(RUN) uvicorn --factory actions.server:build_app --host 127.0.0.1 --port 8220 --log-level warning

pdp:
	LOG_LEVEL=$(LOG_LEVEL) $(RUN) uvicorn --factory pdp.service:build_app --host 127.0.0.1 --port 9100 --log-level warning

guardrail:
	LOG_LEVEL=$(LOG_LEVEL) $(RUN) uvicorn --factory guardrail.service:build_app --host 127.0.0.1 --port 8300 --log-level warning

snapshot:
	$(RUN) python -m kb.build_snapshot

smoke:
	$(RUN) python -m tests.smoke $(G)

# The scenarios to run, by name prefix: make scenarios S="65 70". Without S,
# all of them, and only then the report is rewritten.
S ?=
scenarios:
	$(RUN) python -m scripts.run_scenarios $(S)

# Needs the guardrail-model group (make install); downloads the weights once.
compare-guardrail:
	$(RUN) python -m scripts.compare_guardrail_engines

# The trace to print: make trace T=tr_1a2b3c4d5e6f. Without T, the newest one.
T ?=
trace:
	$(RUN) python -m app.audit $(T)

reset:
	curl -s -X POST http://127.0.0.1:8100/mock/admin/reset

LOGIN ?= anna
INSPECTOR_CATALOG := .mcp-inspector.json

inspect-mcp:
	$(RUN) python -m scripts.write_inspector_catalog $(LOGIN) $(INSPECTOR_CATALOG)
	npx @modelcontextprotocol/inspector@2.13.0 --catalog $(INSPECTOR_CATALOG)
