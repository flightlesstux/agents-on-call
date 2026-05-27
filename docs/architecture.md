# Agents on Call: Architecture Overview

Filled in by [Part 1: The Scenario: Why an Ops Team Hires Agents](https://ercan.ai/agents-on-call-part-1-the-scenario/).

The platform is multi-account, hub-and-spoke, and deliberately additive: it never sits in the
critical alerting path, so its failure degrades to the status quo (humans get paged as before).
Read-only is the default posture for every agent and every tool; the only path to a mutating
action passes through an explicit human approval gate.

## Account layout (AWS Organizations)

| Account | Role |
|---|---|
| management | Org root, SCPs, no workloads |
| security | Org CloudTrail, GuardDuty and Security Hub delegated admin |
| ops-tooling | The entire agent platform (see below) |
| workload x N (~30) | Spokes. Expose two roles to ops-tooling: `ops-readonly` (assumable by tool Lambdas, built from read-only managed policies plus explicit denies) and `ops-mutate` (assumable only by the post-approval executor Lambda, scoped to specific SSM Automation documents) |

```mermaid
graph TD
  MGMT["management account<br/>org root, SCPs, no workloads"]
  SEC["security account<br/>org CloudTrail, GuardDuty,<br/>Security Hub delegated admin"]
  OPS["ops-tooling account<br/>the agent platform"]
  W1["workload account 1"]
  W2["workload account 2"]
  WN["workload account N<br/>~30 total"]

  MGMT -. SCPs .-> SEC
  MGMT -. SCPs .-> OPS
  MGMT -. SCPs .-> W1
  MGMT -. SCPs .-> W2
  MGMT -. SCPs .-> WN

  W1 -- alarm events --> OPS
  W2 -- alarm events --> OPS
  WN -- alarm events --> OPS

  OPS -- "assume ops-readonly, read-only tools" --> W1
  OPS -- "assume ops-readonly, read-only tools" --> W2
  OPS -- "assume ops-readonly, read-only tools" --> WN
  OPS -. "assume ops-mutate, approved executor only" .-> W1
```

No agent, no tool Lambda, and no code path other than the single post-approval executor Lambda
can ever assume `ops-mutate`. That separation is enforced by IAM, not by a prompt instruction.

## ops-tooling internals

- **Entry**: EventBridge bus receiving cross-account alarm events from spokes; Slack app
  (API Gateway + verifier Lambda) for human-initiated asks; EventBridge Scheduler for the
  cost agent's daily sweep.
- **Agent layer**: AgentCore Runtime hosting four Strands agents: supervisor, incident-triage,
  runbook, cost. AgentCore Memory for session and long-term state, AgentCore Identity for
  outbound credentials (no long-lived secrets in agent code).
- **Model layer**: Bedrock via cross-region inference profiles (reliability and burst headroom).
  Bedrock Guardrails attached to every invocation (PII masking, denied topics, prompt-attack
  filters). Bedrock Knowledge Base over the runbook corpus (S3 source, vector store) for the
  triage and runbook agents.
- **Tool layer**: AgentCore Gateway exposing MCP tools backed by least-privilege Lambdas:
  `cloudwatch-read`, `logs-read`, `cost-read`, `ssm-execute`. Read tools assume `ops-readonly`
  in spokes. `ssm-execute` is the only mutating tool and cannot reach a spoke directly.
- **Approval gate**: Step Functions with `waitForTaskToken`. Mutating proposals pause, post to
  Slack with full context (diagnosis, blast radius, exact SSM document and parameters), and
  resume only on human approval. Only the post-approval executor Lambda can assume
  `ops-mutate`.
- **Observability**: OTEL traces into CloudWatch generative AI observability, Bedrock
  invocation logging to S3, per-agent dashboards, AWS Budgets and Cost Anomaly Detection with
  per-agent cost allocation tags, DLQs on every async hop.

```mermaid
graph LR
  subgraph entry["Entry"]
    EB["EventBridge bus<br/>cross-account alarms"]
    SLACK["Slack app<br/>API Gateway + verifier Lambda"]
    SCHED["EventBridge Scheduler<br/>daily cost sweep"]
  end
  subgraph agents["Agent layer"]
    SUP["supervisor"]
    TRI["incident-triage"]
    RUN["runbook"]
    COST["cost"]
    MEM["AgentCore Memory"]
    ID["AgentCore Identity"]
  end
  subgraph models["Model layer"]
    BR["Bedrock, cross-region<br/>inference profiles"]
    GR["Bedrock Guardrails"]
    KB["Knowledge Base<br/>runbook corpus"]
  end
  subgraph tools["Tool layer"]
    GW["AgentCore Gateway"]
    T1["cloudwatch-read"]
    T2["logs-read"]
    T3["cost-read"]
    T4["ssm-execute"]
  end
  subgraph gate["Approval gate"]
    SF["Step Functions<br/>waitForTaskToken"]
    EXEC["post-approval executor"]
  end
  subgraph obs["Observability"]
    OTEL["OTEL traces to CloudWatch<br/>GenAI observability"]
    LOG["invocation logs to S3"]
    BUD["Budgets + Cost<br/>Anomaly Detection"]
  end

  EB --> SUP
  SLACK --> SUP
  SCHED --> COST
  SUP --> TRI
  SUP --> RUN
  SUP --> COST
  TRI --> MEM
  RUN --> MEM
  COST --> MEM
  SUP --> ID
  TRI --> BR
  RUN --> BR
  COST --> BR
  BR --> GR
  TRI --> KB
  RUN --> KB
  SUP --> GW
  GW --> T1
  GW --> T2
  GW --> T3
  GW --> T4
  T4 --> SF
  SF -- "context + Slack approval" --> SLACK
  SF -- approved --> EXEC
  BR --> OTEL
  GW --> LOG
  COST --> BUD
```

## Well-Architected mapping (including the Generative AI Lens)

| Pillar | Design decisions |
|---|---|
| Operational excellence | Everything Terraform. Runbooks as SSM Automation documents (code-reviewed). Every tool call CloudTrail-audited. Eval harness runs in CI; the agent itself gets incident reviews. |
| Security | Read-only default. Per-agent IAM roles, least privilege. Mutation path: separate role, separate Lambda, human approval, SCP-enforced action allowlist. Guardrails on every invocation. KMS CMKs, Secrets Manager, AgentCore Identity instead of static keys. |
| Reliability | Cross-region inference profiles. Quota monitoring with alarms before throttling bites. Backoff and DLQ on all async paths. Platform out of the critical alerting path: worst case equals today. |
| Performance efficiency | Model right-sizing per agent (small model for classification, larger for diagnosis). Prompt caching. Knowledge Base chunking tuned against retrieval evals. |
| Cost optimization | On-demand first; provisioned throughput only after a measured baseline. Token budgets per invocation. Cost allocation tags per agent. Budgets and anomaly detection watch the watchers. |
| Sustainability | Serverless throughout (no idle compute), smallest model that passes evals, cache reuse. |
