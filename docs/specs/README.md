# Specs

Specs are written for AI agents, the README is written for people. Don't
repeat the README here. The specs will be shortened to a more standard form
later.

| Step | Spec | Smoke | Status |
| --- | --- | --- | --- |
| 1 | [Stand and logging](01-stand.md) | G=0 | done |
| 2 | [Orchestrator](02-orchestrator.md) | G=1 | done |
| 3 | [Action contracts](03-action-contracts.md) | G=2 | done |
| 4 | [Audit and telemetry](04-audit.md) | G=3 | done |
| 5 | [Permissions](05-permissions.md) | G=4 | done |
| 6 | [Policies](06-policies.md) | G=3, G=4 | done |
| 7 | [Guardrail](07-guardrail.md) | G=5 | done |
| 8 | [Scenarios](08-scenarios.md) | — (`make scenarios`, live model) | done |
| 9 | [Acceptance](09-acceptance.md) | all, plus `make scenarios` | done |
| 10 | [LLM failover](10-llm-failover.md) | — (live model) | done |
| 11 | Review: no spec, the evidence is the [acceptance report](../reports/acceptance.md) | all | done |
