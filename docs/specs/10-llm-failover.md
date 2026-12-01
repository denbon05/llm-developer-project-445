# 10. LLM failover

An optional second OpenAI-compatible provider. With `LLM_SECONDARY_BASE_URL`
set, every model request goes through the pool in `app/llm_pool.py` and moves
to the secondary when the primary fails. Without it, nothing changes: one
client from `setup_model()`, as in [02](02-orchestrator.md#llm-boundary).

## Configuration

`core/config.py`, from `.env`:

- `LLM_BASE_URL`, `LLM_MODEL`, `LLM_API_KEY`, `LLM_PRICE_RUB_PER_1M` (60): the
  primary. `setup_model()` reads the same constants.
- `LLM_SECONDARY_BASE_URL`, `LLM_SECONDARY_MODEL`, `LLM_SECONDARY_API_KEY`,
  `LLM_SECONDARY_PRICE_RUB_PER_1M` (60). A URL without a model stops the api
  start (`SystemExit`).
- `LLM_FAILOVER_COOLDOWN_SEC` (60): how long a failed provider stays out.
- `LLM_TIMEOUT_SEC` (180, not in `.env`): every client's request timeout.
  A local model on a long prompt can need minutes, so a shorter limit would
  switch away from a slow primary that works.
- One price per 1M tokens per model, input and output together. Prices are in
  rubles (`# I18N:` markers: USD later).

Demo setup: the Gemini API free tier (no billing, key from AI Studio),
`https://generativelanguage.googleapis.com/v1beta/openai/`, model
`gemini-3.5-flash-lite`, price 30 (the paid tier's list price; the free tier
costs nothing). The pinned id, not `gemini-flash-lite-latest`: the alias would
change the model and its price unnoticed. A probe before the build: the real
planner returned a valid plan and a tool agent called its tool through that
endpoint; `gemma-4-26b-a4b-it` answered 503 and leaked `<thought>` text.
Free-tier limits are per project, about 15 requests per minute and 500 per
day for Flash-Lite (third-party readings, October 2026).

## Where the pool sits

- `run_agent` builds a `FailoverModel(pool)` for each run and passes
  `RunConfig(model=...)` to `Runner.run`. Agents are built once with
  `config.MODEL_NAME` and never rebuilt: the run config's model object
  replaces the agent's model for the run.
- Failover is per model request, not per run. A run that called
  `prepare_*` or `create_ticket` and then lost its provider goes on at the
  next one with the same history. Rerunning the whole run would call the tool
  again: a second card, a second `Prepare` counted by the session limit, a
  second ticket.
- Not `set_default_openai_client`: it is process-wide, and the SDK reads it
  after a few awaits, so a concurrent session's switch could send the
  secondary's model name to the primary.
- `FailoverModel.stream_response` raises `NotImplementedError`: agents run
  with `Runner.run`.
- `load_pool()` is cached and called in the api's lifespan, so a wrong setup
  stops the start. Log `llm_pool_ready` (`models`, `cooldown_sec`).

## Policy

`ProviderPool.call(fn)` tries the providers in order (primary, secondary),
each at most once, and returns `fn(provider)` of the first that answers.

- 429, any 5xx, `APITimeoutError`, `APIConnectionError` (a stopped server
  refuses the connection): the provider sits out its cooldown and the request
  goes to the next one. Warning `llm_provider_failed` (`provider`, `reason`:
  `http_<status>`, `timeout`, `connection`; `cooldown_sec`).
- Every other `APIError` (400, 401, 403, 404, 422, a malformed response) is
  raised at once, without a cooldown: the request or the setup is wrong, and
  switching would hide it. Warning `llm_request_rejected` (`provider`,
  `reason`). Exceptions that aren't `APIError` pass through untouched.
- A provider in its cooldown is skipped. When the cooldown ends, it is back in
  its place, so requests return to the primary by themselves.
- None left: `NoProviderAvailableError` (chained to the last error), the turn
  fails with the usual `turn_failed` and fixed reply.
- Pool clients have `max_retries=0`: the pool is the only retry layer.
  A client's own retries would keep a failing request on the same provider
  (after a 429 it first sleeps for the server's `Retry-After`).
- No jitter and no single trial request after a cooldown (a circuit breaker's
  half-open state): the pool never waits, so there is no retry wave to spread.
  The clock is `time.monotonic`, injected in tests.

## Accounting

- `llm_calls.provider` (`primary`/`secondary`) and `llm_calls.cost_rub`
  (`numeric(10, 4)`), added in `db/001_journal_columns.sql`. `record_llm_call` takes
  `provider` and `cost_rub` as keyword arguments.
- `model` and `provider` are those of the request that answered last; a run
  served by both providers records the secondary. `cost_rub` sums each
  answer's tokens at its own provider's price. Tokens stay the run's totals.
- Single provider: `primary`, the agent's model, cost at
  `LLM_PRICE_RUB_PER_1M`.
- `llm_run_completed` has `provider`; `make trace` prints it after the agent
  (rows from before have none and print without it).

## Tests

`tests/unit/test_llm_pool.py`, through `FailoverModel.get_response` with stub
models and a fake clock:

- a table: 429, 500, 503, timeout, network switch; 400, 401, 403, 404 raise
  and the secondary gets no request;
- a failed primary gets no request until its cooldown ends, then answers;
- both failed: requests during the cooldown ask nobody and raise;
- a run the primary began and the secondary ended: cost at each price, the
  secondary recorded.

The integration test of the audit trace writes `provider` and `cost_rub`; the
insert fails without the columns, so the trace misses its `llm_calls` row.

## Acceptance

Results with trace ids: [acceptance report](../reports/acceptance.md),
section 6.

- `lms server stop`; «какой у меня тариф?» is answered, its `llm_calls` rows
  say `secondary`, the api log has `llm_provider_failed reason=connection`.
- `make scenarios S="10 15"` passes with the primary down.
- `lms server start`; after the cooldown the rows say `primary` again.
- A 400 doesn't switch: `is_worth_switching` and the test table.

## Known issues

- Both providers out at once: the primary in its cooldown, the secondary at
  the free tier's 429. Turns fail until a cooldown ends, even when the primary
  is already back (seen live, see the report). A last try at the provider
  whose cooldown ends first would answer, but breaks the one-pass rule.
- Stopping LM Studio also stops the embedding model, so knowledge base search
  falls back to word matching. Not the pool's concern.
- A hung primary costs `LLM_TIMEOUT_SEC` once per cooldown.
- One blended price per model: Gemini's output tokens cost six times its
  input tokens.
- `BUDGET_RUB` is read but not applied; `cost_rub` now makes a per-session cap
  possible.
- The cooldowns live in the api's memory; a restart forgets them.
