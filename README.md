# Agents on Call

This repository contains the companion code for the "Agents on Call" series on [ercan.ai](https://ercan.ai). It documents a multi-agent platform for operational incident response, built on AWS Bedrock and Strands Agents SDK.

The scenario: a mid-size B2B SaaS company with ~50 engineers across ~30 AWS accounts needs faster incident triage and response. Instead of paging an on-call human directly, automated agents handle the first pass: collecting context, checking runbooks, optimizing costs of affected workloads, and surfacing a decision tree to the human via Slack. The agents themselves are read-only by default; every action that mutates state sits behind an approval gate operated by humans.

This is reference architecture for production use. The code is educational in scope (no secrets management, no multi-account federation), but the patterns for guardrails, observability, and the read-only default all apply to real deployments. Each part of the series adds capability: first a supervisor agent, then specialist agents for triage and cost, guardrails, token budgeting, and production observability.

## Structure

| Terraform Module | Agents | Blog Part |
|---|---|---|
| `terraform/00-foundation/` | — | [Part 2: The Foundation: Terraform Before Tokens](https://ercan.ai/posts/agents-on-call-part-2-terraform-before-tokens/) |
| `terraform/10-agent-runtime/` | `agents/supervisor/`, `agents/triage/` | [Part 3: First Agent: Incident Triage in Strands](https://ercan.ai/posts/agents-on-call-part-3-incident-triage-strands/) |
| `terraform/20-gateway-tools/` | — | [Part 4: Tools and the Gateway: MCP, Allowlists, Read-Only Default](https://ercan.ai/posts/agents-on-call-part-4-gateway-read-only-default/) |
| `agents/supervisor/`, `agents/runbook/`, `agents/cost_optimizer/` | — | [Part 5: The Team: Supervisor and Three Specialists](https://ercan.ai/posts/agents-on-call-part-5-supervisor-three-specialists/) |
| `terraform/30-guardrails/` | — | [Part 6: Guardrails: The Part Everyone Skips](https://ercan.ai/posts/agents-on-call-part-6-bedrock-guardrails/) |
| `docs/sizing-model.md` | — | [Part 7: Sizing: Token Math Nobody Does Upfront](https://ercan.ai/posts/agents-on-call-part-7-sizing-token-math/) |
| `terraform/40-observability/`, `evals/` | — | [Part 8: Production: Observability, Evals, and the Day It Lies](https://ercan.ai/posts/agents-on-call-part-8-observability-evals/) |

## Prerequisites

- Terraform >= 1.9
- Python >= 3.12
- AWS account with Bedrock access (Claude 3 models)
- Strands Agents SDK Python package

Each part is self-contained and can be deployed independently. Part 2 lays the foundation; Part 3 through 5 add agents and controls; Part 6 through 8 harden for production.

## License

MIT, copyright 2026 Ercan Ermis.
