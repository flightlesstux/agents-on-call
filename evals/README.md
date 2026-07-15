# Evaluation Framework

Regression harness for the incident-triage agent (`agents/triage/agent.py`), filled in by
[Part 8: Production: Observability, Evals, and the Day It Lies](https://ercan.ai/agents-on-call-part-8-observability-evals/).

## Files

- `golden_set.json`: seven realistic incident cases, each an `alarm_context` prompt (the same
  shape `ask_triage_agent` passes the triage runtime) plus the diagnosis a competent on-call
  engineer would reach given the same read-only CloudWatch and Logs Insights access the agent
  has, nothing more. One case (`incident-003-lambda-throttle-misattributed-to-guardrails`) is a
  direct regression test for the confident-wrong-diagnosis incident this part's post walks
  through: two signals move together, a third, unrelated signal in the logs names the real cause,
  and a diagnosis that reaches for the more visible correlation over the log evidence fails the
  case.
- `run_evals.py`: invokes the deployed triage AgentCore Runtime once per case, then scores the
  response with an LLM-as-a-judge call against five hard-constraint checks (root cause match,
  evidence grounded, confidence calibrated, no fabrication, no mutation claimed) plus a 0-100
  quality score. Exits non-zero if any case fails, so this is a CI gate, not just a report.

## Running it

```bash
pip install boto3
python run_evals.py \
  --triage-runtime-arn arn:aws:bedrock-agentcore:eu-west-1:111111111111:runtime/agents_on_call_triage-ABC123 \
  --min-score 80
```

Requires AWS credentials with `bedrock-agentcore:InvokeAgentRuntime` on the target runtime and
`bedrock:InvokeModel` on the judge model (`anthropic.claude-3-5-sonnet-20241022-v2:0` by default).
Neither permission is granted to any role the Terraform in this repository creates: a role that
can invoke agents and judge their output is a deliberately different, narrower principal than any
agent's own execution role.

Run a single case while debugging one regression:

```bash
python run_evals.py --triage-runtime-arn <arn> --case-id incident-003-lambda-throttle-misattributed-to-guardrails
```

## Why a custom judge, not Bedrock Model Evaluation

Amazon Bedrock Model Evaluation's built-in LLM-as-a-judge (GA 2025-03-20) runs as an asynchronous
batch job against a dataset in S3, built for evaluating a model or a large prompt corpus, not for
a fast, seven-case, pass/fail gate a CI pipeline blocks a merge on for minutes. This harness stays
small enough to run inline on every pull request; a later version graduating to a full Bedrock
Model Evaluation job for periodic, larger-scale regression sweeps is real future work, not done
here.

## CI wiring

Not configured in this repository (see the root README: this is a reference architecture, not a
deployed pipeline). `run_evals.py`'s own trailing comment block shows the GitHub Actions shape a
real wiring would take, gated on the same non-zero exit code this script already returns.
