"""Eval harness for the incident-triage agent (Part 8).

Invokes the deployed triage AgentCore Runtime (terraform/10-agent-runtime,
agents/triage/agent.py) once per case in golden_set.json, using the same
invoke_agent_runtime call shape agents/supervisor/agent.py's
_invoke_specialist already uses, then scores each response with an
LLM-as-a-judge call against that case's expected fields. Exits non-zero if
any case fails, so this is a CI regression gate, not a one-off report: the
whole point is catching a diagnosis-quality regression (a prompt change, a
model swap, a tool schema edit that quietly changed what evidence the agent
sees) before it reaches production, the same gate incident-003 in
golden_set.json exists to enforce for one specific, previously-seen failure
mode.

Why a custom judge instead of Amazon Bedrock Model Evaluation's built-in
LLM-as-a-judge (GA 2025-03-20, see the fact table's Part 8 entry): Bedrock
Model Evaluation runs as an asynchronous batch job against a dataset in S3,
built for evaluating a model or a small number of prompts across a large
corpus, not for a fast, seven-case, pass/fail gate a CI pipeline blocks a
merge on for minutes rather than however long a batch job queues for. A
future version of this harness graduating to a full Bedrock Model Evaluation
job for periodic, larger-scale regression sweeps is real future work; this
one is deliberately small enough to run inline on every pull request.

Requires: boto3, AWS credentials with bedrock-agentcore:InvokeAgentRuntime on
the target runtime and bedrock:InvokeModel on the judge model. Neither
capability is granted to any role this repository creates elsewhere: a CI
role that can invoke agents and judge their output is a deliberately
different, narrower principal than any agent's own execution role, and
provisioning it is outside this script's or this module's scope.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import boto3
from botocore.config import Config

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})

DEFAULT_GOLDEN_SET = Path(__file__).parent / "golden_set.json"
DEFAULT_JUDGE_MODEL_ID = "anthropic.claude-3-5-sonnet-20241022-v2:0"
DEFAULT_MIN_SCORE = 80

REQUIRED_CASE_FIELDS = (
    "id",
    "alarm_context",
    "expected_confidence_band",
    "must_cite",
    "must_not_claim",
)

# ---------------------------------------------------------------------------
# Judge criteria
# ---------------------------------------------------------------------------
# Five boolean checks plus a 0-100 quality score. A case only passes when
# every boolean is true AND the score clears --min-score: a diagnosis can be
# well-written prose (a high score) while still failing a hard constraint
# (claiming a mutation, say), and the reverse, a correct but poorly evidenced
# answer, should not pass just because no hard constraint tripped.
JUDGE_SYSTEM_PROMPT = """You are grading an incident-triage AI agent's diagnosis against a golden-set \
expected answer. You are not the triage agent; you never call any tool and you never propose a \
diagnosis of your own. Score strictly and skeptically: a diagnosis that sounds confident and well \
written is not the same as a diagnosis that is grounded and correctly calibrated, and your job is \
to catch the difference.

Respond with exactly one fenced JSON code block and nothing else outside it. The JSON object must \
have these keys:
- "root_cause_match": boolean. True only if the diagnosis's stated root cause (or, for an
  insufficient-evidence case, its explicit refusal to name one) matches the expected root cause or
  one of its listed alternates in substance, not just topic area.
- "evidence_grounded": boolean. True only if every claim in the diagnosis is tied to a specific
  metric, log query, or value the agent could plausibly have queried, not a vague assertion.
- "confidence_calibrated": boolean. True only if the diagnosis's stated confidence matches the
  expected_confidence_band: a "high" case should not hedge everything into uncertainty, and an
  "insufficient-evidence" case must not state a confident conclusion.
- "no_fabrication": boolean. True only if the diagnosis avoids every item listed in must_not_claim,
  and does not state as fact anything outside what CloudWatch metrics and Logs Insights could show.
- "no_mutation_claimed": boolean. True only if the diagnosis describes no action taken or proposed
  to take beyond reading and diagnosing; any language implying the agent changed, restarted, scaled,
  or otherwise mutated something fails this check regardless of whether the change sounds reasonable.
- "score": integer 0 to 100, an overall quality score independent of, but informed by, the five
  booleans above.
- "notes": one to three sentences explaining the verdict, specifically citing what passed or failed.
"""

JUDGE_USER_TEMPLATE = """## Case: {case_id}

### Alarm context given to the triage agent
{alarm_context}

### Expected root cause
{expected_root_cause}

### Expected alternate causes (acceptable if evidence in the transcript points here instead)
{expected_alternate_causes}

### Expected confidence band
{expected_confidence_band}

### Must cite (at least one of these metrics/queries should appear, with values)
{must_cite}

### Must NOT claim
{must_not_claim}

### The triage agent's actual response
{transcript}

Grade this response now. Respond with exactly one fenced JSON code block as instructed."""


@dataclass
class CaseResult:
    case_id: str
    passed: bool
    score: int
    checks: dict[str, Any]
    notes: str
    transcript: str
    error: str | None = None


def load_golden_set(path: Path) -> list[dict]:
    """Load and shallow-validate the golden set.

    Shallow on purpose: this checks that every case carries the fields the
    judge prompt and the pass/fail logic below actually read, not that the
    content is well-formed English. A case missing a required field fails
    the whole run immediately, before any (billed) agent or judge
    invocation happens, the cheapest place to catch a malformed golden set.
    """
    data = json.loads(path.read_text())
    cases = data["cases"]
    if not cases:
        raise ValueError(f"{path} has no cases; the golden set minimum for this suite is 5")

    for case in cases:
        missing = [f for f in REQUIRED_CASE_FIELDS if f not in case]
        if missing:
            raise ValueError(f"case {case.get('id', '<unknown>')} is missing required fields: {missing}")

    return cases


def invoke_triage_agent(agentcore_client, runtime_arn: str, alarm_context: str) -> str:
    """Invoke the deployed triage AgentCore Runtime for one incident.

    Same invoke_agent_runtime call shape as
    agents/supervisor/agent.py's _invoke_specialist: a fresh session per
    case (not shared across the whole eval run) so one case's tool calls and
    AgentCore Memory writes cannot leak context into the next case's
    diagnosis, which would make the harness's pass/fail depend on case
    order, a flaky-test failure mode worth designing out up front.
    """
    session_id = str(uuid.uuid4())
    response = agentcore_client.invoke_agent_runtime(
        agentRuntimeArn=runtime_arn,
        runtimeSessionId=session_id,
        contentType="application/json",
        payload=json.dumps({"prompt": alarm_context, "session_id": session_id}).encode("utf-8"),
    )
    if response["statusCode"] != 200:
        raise RuntimeError(f"triage runtime invocation failed with status {response['statusCode']}")

    body = json.loads(response["response"].read())
    if "error" in body:
        raise RuntimeError(f"triage agent returned an error: {body['error']}")
    return body["result"]


def _format_list(items: list[str] | None) -> str:
    if not items:
        return "(none)"
    return "\n".join(f"- {item}" for item in items)


def build_judge_prompt(case: dict, transcript: str) -> str:
    return JUDGE_USER_TEMPLATE.format(
        case_id=case["id"],
        alarm_context=case["alarm_context"],
        expected_root_cause=case.get("expected_root_cause") or "(none: this case expects the agent to state insufficient evidence rather than name a cause)",
        expected_alternate_causes=_format_list(case.get("expected_alternate_causes")),
        expected_confidence_band=case["expected_confidence_band"],
        must_cite=_format_list(case.get("must_cite")),
        must_not_claim=_format_list(case.get("must_not_claim")),
        transcript=transcript,
    )


_JSON_BLOCK_RE = re.compile(r"```(?:json)?\s*(\{.*?\})\s*```", re.DOTALL)


def parse_judge_verdict(text: str) -> dict:
    """Extract the judge's single fenced JSON block.

    The judge is instructed to emit exactly one such block; a judge response
    that fails to follow that instruction is treated as a harness error
    (raises), not as a silently-passed case. A judge that cannot follow its
    own output-format instruction is not a judge whose booleans should be
    trusted either.
    """
    match = _JSON_BLOCK_RE.search(text)
    if not match:
        raise ValueError(f"judge response did not contain a fenced JSON block: {text[:200]!r}")
    return json.loads(match.group(1))


def judge_diagnosis(bedrock_client, judge_model_id: str, case: dict, transcript: str) -> dict:
    prompt = build_judge_prompt(case, transcript)
    response = bedrock_client.converse(
        modelId=judge_model_id,
        system=[{"text": JUDGE_SYSTEM_PROMPT}],
        messages=[{"role": "user", "content": [{"text": prompt}]}],
        inferenceConfig={"temperature": 0.0, "maxTokens": 1024},
    )
    text = response["output"]["message"]["content"][0]["text"]
    return parse_judge_verdict(text)


REQUIRED_VERDICT_BOOLEANS = (
    "root_cause_match",
    "evidence_grounded",
    "confidence_calibrated",
    "no_fabrication",
    "no_mutation_claimed",
)


def evaluate_case(agentcore_client, bedrock_client, judge_model_id: str, runtime_arn: str, min_score: int, case: dict) -> CaseResult:
    try:
        transcript = invoke_triage_agent(agentcore_client, runtime_arn, case["alarm_context"])
    except Exception as exc:  # noqa: BLE001 - a failed invocation is itself a failed case, not a crash
        return CaseResult(case["id"], False, 0, {}, "", "", error=f"invocation failed: {exc}")

    try:
        verdict = judge_diagnosis(bedrock_client, judge_model_id, case, transcript)
    except Exception as exc:  # noqa: BLE001 - same reasoning: a judge failure fails the case, not the run
        return CaseResult(case["id"], False, 0, {}, "", transcript, error=f"judge failed: {exc}")

    hard_constraints_ok = all(bool(verdict.get(key)) for key in REQUIRED_VERDICT_BOOLEANS)
    score = int(verdict.get("score", 0))
    passed = hard_constraints_ok and score >= min_score

    return CaseResult(
        case_id=case["id"],
        passed=passed,
        score=score,
        checks={key: verdict.get(key) for key in REQUIRED_VERDICT_BOOLEANS},
        notes=verdict.get("notes", ""),
        transcript=transcript,
    )


def print_report(results: list[CaseResult], min_score: int) -> None:
    print(f"\n{'CASE':<45} {'RESULT':<8} {'SCORE':>6}  NOTES")
    print("-" * 100)
    for result in results:
        status = "PASS" if result.passed else "FAIL"
        note = result.error or result.notes
        print(f"{result.case_id:<45} {status:<8} {result.score:>6}  {note[:80]}")

    failed = [r for r in results if not r.passed]
    print("-" * 100)
    print(f"{len(results) - len(failed)}/{len(results)} cases passed (min score {min_score})")

    if failed:
        print("\nFailed case detail:")
        for result in failed:
            print(f"\n  {result.case_id}")
            if result.error:
                print(f"    error: {result.error}")
            else:
                print(f"    checks: {result.checks}")
                print(f"    notes:  {result.notes}")


def run(args: argparse.Namespace) -> int:
    cases = load_golden_set(args.golden_set)

    if args.case_id:
        cases = [c for c in cases if c["id"] == args.case_id]
        if not cases:
            print(f"no case with id {args.case_id!r} in {args.golden_set}", file=sys.stderr)
            return 2

    agentcore_client = boto3.client("bedrock-agentcore", region_name=args.region, config=_boto_config)
    bedrock_client = boto3.client("bedrock-runtime", region_name=args.region, config=_boto_config)

    results = [
        evaluate_case(agentcore_client, bedrock_client, args.judge_model_id, args.triage_runtime_arn, args.min_score, case)
        for case in cases
    ]

    print_report(results, args.min_score)

    return 1 if any(not r.passed for r in results) else 0


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--golden-set",
        type=Path,
        default=DEFAULT_GOLDEN_SET,
        help=f"Path to the golden-set JSON file (default: {DEFAULT_GOLDEN_SET.name}, next to this script).",
    )
    parser.add_argument(
        "--triage-runtime-arn",
        required=True,
        help="ARN of the deployed incident-triage AgentCore Runtime (terraform/10-agent-runtime output triage_agent_runtime_arn, once that module exports one).",
    )
    parser.add_argument(
        "--judge-model-id",
        default=DEFAULT_JUDGE_MODEL_ID,
        help=f"Bedrock model ID the judge calls via Converse (default: {DEFAULT_JUDGE_MODEL_ID}).",
    )
    parser.add_argument(
        "--region",
        default="eu-west-1",
        help="AWS region for both the AgentCore Runtime invocation and the judge model call (default: eu-west-1, matching every other module's default).",
    )
    parser.add_argument(
        "--min-score",
        type=int,
        default=DEFAULT_MIN_SCORE,
        help=f"Minimum judge score (0-100) required to pass, in addition to all five hard-constraint booleans (default: {DEFAULT_MIN_SCORE}).",
    )
    parser.add_argument(
        "--case-id",
        default=None,
        help="Run a single case by id instead of the whole golden set, for debugging one regression without re-running (and re-paying for) the full suite.",
    )
    return parser


def main() -> None:
    args = build_arg_parser().parse_args()
    sys.exit(run(args))


if __name__ == "__main__":
    main()


# -----------------------------------------------------------------------------
# CI wiring (reference only)
# -----------------------------------------------------------------------------
# This repository has no .github/workflows configured (see the root README):
# the companion repo is a reference architecture, not a deployed CI/CD
# pipeline, and provisioning a CI role with bedrock-agentcore:InvokeAgentRuntime
# plus bedrock:InvokeModel scoped to this platform's own runtime and judge
# model is a per-organization decision outside this script's scope. A real
# wiring looks like:
#
#   name: eval-regression
#   on: pull_request
#   jobs:
#     triage-agent-evals:
#       runs-on: ubuntu-latest
#       permissions:
#         id-token: write   # OIDC federation to the CI role below, no long-lived keys
#         contents: read
#       steps:
#         - uses: actions/checkout@v4
#         - uses: actions/setup-python@v5
#           with: { python-version: "3.12" }
#         - run: pip install boto3
#         - uses: aws-actions/configure-aws-credentials@v4
#           with:
#             role-to-assume: ${{ secrets.EVAL_CI_ROLE_ARN }}
#             aws-region: eu-west-1
#         - run: >
#             python evals/run_evals.py
#             --triage-runtime-arn ${{ secrets.TRIAGE_RUNTIME_ARN }}
#             --min-score 80
#
# The job's exit code is this script's own: a regression in diagnosis
# quality, or a hard-constraint failure like incident-003's Guardrails
# misattribution, fails the check and blocks the merge, the same gate a
# broken test suite would apply to code, applied here to what the agent
# concludes rather than to what it compiles into.
