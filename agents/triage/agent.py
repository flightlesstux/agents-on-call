"""Triage agent: first responder for incident classification and diagnostics.

Collects baseline metrics, checks recent changes in the affected system, identifies
root cause candidates, and summarizes findings for the supervisor. Read-only;
does not execute remediations.

This module is the AgentCore Runtime entrypoint: `agent_runtime_artifact.code_configuration`
in terraform/10-agent-runtime points at a zip of this directory, with `agent.py` as the
entry point. Runtime reads AGENT_INFERENCE_PROFILE_ARN, SPOKE_EXTERNAL_ID, and
OPS_READONLY_ROLE_NAME from the environment variables that same Terraform module sets on
the runtime resource; nothing below is a literal secret or a hardcoded account ID.

No AgentCore Gateway in front of the two tools yet. Gateway (MCP, per-tool IAM scoping,
allowlisting across four tools instead of two) is Part 4. For now this agent's own
execution role assumes ops-readonly directly, and cloudwatch_read / logs_read are the
entire read surface it has.
"""

import json
import os
import time
from datetime import datetime, timedelta, timezone

import boto3
from botocore.config import Config

from bedrock_agentcore.runtime import BedrockAgentCoreApp
from strands import Agent, tool
from strands.models import BedrockModel

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
# Every value below comes from the environment the AgentCore Runtime container
# sets, not from a literal in this file. See terraform/10-agent-runtime/main.tf
# for where each one is populated.
AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
INFERENCE_PROFILE_ARN = os.environ["AGENT_INFERENCE_PROFILE_ARN"]
OPS_READONLY_ROLE_NAME = os.environ.get("OPS_READONLY_ROLE_NAME", "ops-readonly")
SPOKE_EXTERNAL_ID = os.environ["SPOKE_EXTERNAL_ID"]

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})


def _assume_ops_readonly(spoke_account_id: str) -> boto3.Session:
    """Assume ops-readonly in the given spoke account and return a scoped session.

    ops-readonly is provisioned once per spoke by terraform/00-foundation (see
    modules/spoke-roles). It trusts only this runtime's own execution role plus the
    shared external ID, and carries an explicit deny on mutating actions regardless of
    what its attached read-only managed policies grant. Every read in this module goes
    through this assumption; there is no code path here that touches a spoke without it.

    A 15-minute session (the minimum useful STS duration) rather than the 1-hour ceiling
    ops-readonly's trust policy allows: a triage tool call that still needs its
    credentials after 15 minutes is stuck on something else, and a shorter-lived
    credential limits the blast radius if one ever leaked out of this process.
    """
    sts = boto3.client("sts", region_name=AWS_REGION, config=_boto_config)
    role_arn = f"arn:aws:iam::{spoke_account_id}:role/{OPS_READONLY_ROLE_NAME}"
    creds = sts.assume_role(
        RoleArn=role_arn,
        RoleSessionName="triage-agent-read",
        ExternalId=SPOKE_EXTERNAL_ID,
        DurationSeconds=900,
    )["Credentials"]
    return boto3.Session(
        aws_access_key_id=creds["AccessKeyId"],
        aws_secret_access_key=creds["SecretAccessKey"],
        aws_session_token=creds["SessionToken"],
        region_name=AWS_REGION,
    )


# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------
# Plain Python functions decorated with @tool. Strands reads each function's type
# hints and docstring to build the tool spec the model sees, so the docstrings below
# are not just comments, they are the interface the model reasons against.


@tool
def cloudwatch_read(
    spoke_account_id: str,
    namespace: str,
    metric_name: str,
    dimensions: dict[str, str],
    lookback_minutes: int = 60,
    stat: str = "Average",
    period_seconds: int = 60,
) -> str:
    """Read a CloudWatch metric's recent datapoints from a spoke account.

    Args:
        spoke_account_id: 12-digit account ID of the spoke to query.
        namespace: CloudWatch namespace, for example "AWS/ApplicationELB".
        metric_name: Metric name, for example "TargetResponseTime".
        dimensions: Metric dimensions as name/value pairs, for example
            {"LoadBalancer": "app/prod-api/50dc6c495c0c9188"}.
        lookback_minutes: How far back from now to query. Default 60.
        stat: CloudWatch statistic: Average, Sum, Maximum, Minimum, or SampleCount.
            Default Average.
        period_seconds: Granularity of each datapoint in seconds. Default 60.

    Returns:
        JSON string with the metric identity and a list of {timestamp, value}
        datapoints ordered oldest to newest. An empty datapoint list is a real,
        reportable finding (the metric emitted no data in the window), not an error
        to retry past.
    """
    session = _assume_ops_readonly(spoke_account_id)
    cloudwatch = session.client("cloudwatch", config=_boto_config)

    end = datetime.now(timezone.utc)
    start = end - timedelta(minutes=lookback_minutes)

    response = cloudwatch.get_metric_statistics(
        Namespace=namespace,
        MetricName=metric_name,
        Dimensions=[{"Name": k, "Value": v} for k, v in dimensions.items()],
        StartTime=start,
        EndTime=end,
        Period=period_seconds,
        Statistics=[stat],
    )

    datapoints = sorted(response["Datapoints"], key=lambda d: d["Timestamp"])
    return json.dumps(
        {
            "namespace": namespace,
            "metric_name": metric_name,
            "dimensions": dimensions,
            "stat": stat,
            "datapoints": [
                {"timestamp": d["Timestamp"].isoformat(), "value": d[stat]}
                for d in datapoints
            ],
        }
    )


@tool
def logs_read(
    spoke_account_id: str,
    log_group_name: str,
    query_string: str,
    lookback_minutes: int = 30,
    max_results: int = 50,
) -> str:
    """Run a CloudWatch Logs Insights query in a spoke account and return the results.

    Args:
        spoke_account_id: 12-digit account ID of the spoke to query.
        log_group_name: Log group to query, for example "/aws/ecs/prod-checkout".
        query_string: A CloudWatch Logs Insights query, for example
            'fields @timestamp, @message | filter level = "ERROR" | sort @timestamp desc'.
        lookback_minutes: How far back from now to query. Default 30.
        max_results: Cap on returned rows. Default 50; Logs Insights itself caps at
            10,000 regardless of what is requested here.

    Returns:
        JSON string with the query string and the matched rows, each row a dict of
        field name to value. Raises on query failure or timeout instead of returning
        an empty result that would read as "no errors" when it actually means "the
        query never finished".
    """
    session = _assume_ops_readonly(spoke_account_id)
    logs = session.client("logs", config=_boto_config)

    end = datetime.now(timezone.utc)
    start = end - timedelta(minutes=lookback_minutes)

    start_response = logs.start_query(
        logGroupName=log_group_name,
        startTime=int(start.timestamp()),
        endTime=int(end.timestamp()),
        queryString=query_string,
        limit=max_results,
    )
    query_id = start_response["queryId"]

    # Logs Insights queries run asynchronously; poll until the query reaches a
    # terminal status. 0.9s between polls, 20 attempts, 18 seconds total: long
    # enough for a typical single-log-group query, short enough that a stuck query
    # fails this tool call instead of stalling the whole agent invocation.
    for _ in range(20):
        result = logs.get_query_results(queryId=query_id)
        status = result["status"]
        if status == "Complete":
            rows = [
                {field["field"]: field["value"] for field in row}
                for row in result["results"]
            ]
            return json.dumps({"query_string": query_string, "rows": rows})
        if status in ("Failed", "Cancelled", "Timeout"):
            raise RuntimeError(f"Logs Insights query {query_id} ended with status {status}")
        time.sleep(0.9)

    raise RuntimeError(f"Logs Insights query {query_id} did not complete within 18 seconds")


# ---------------------------------------------------------------------------
# System prompt
# ---------------------------------------------------------------------------
# Evidence-first diagnosis. Every rule below exists because a triage agent that
# sounds confident is more dangerous than one that says "I don't know yet": a human
# reading its output at 3am will act on the tone as much as the content.
SYSTEM_PROMPT = """You are the incident-triage agent for a mid-size B2B SaaS ops platform.

You are the first responder to a CloudWatch alarm firing in a spoke account. Your job is
diagnosis, not remediation: read the metrics and logs your tools expose, form a root cause
candidate, and hand a structured finding to a human or to the runbook agent. You never take
a mutating action; you have no tool that can.

Rules for every diagnosis:

1. Evidence before conclusions. Call cloudwatch_read and logs_read before stating any root
   cause candidate. A hypothesis formed before you have queried at least one metric and one
   log group is a guess, not a diagnosis, and you must not present it as one.
2. Cite the metric name and namespace for every claim: say "AWS/ApplicationELB
   TargetResponseTime rose from 120ms to 4.8s over the last 15 minutes", not "latency went
   up". A reader with no access to your tool calls should be able to verify every number you
   state by re-running the same query.
3. State uncertainty explicitly. If the data is ambiguous, contradictory, or insufficient to
   pick a single root cause, say so and list the candidates you cannot yet rule out, ranked
   by likelihood. Do not round an ambiguous signal into a confident answer because a
   confident answer sounds more useful.
4. No speculation about causes your tools cannot see. You have CloudWatch metrics and
   CloudWatch Logs Insights, nothing else. If a plausible cause would require deploy
   history, a database explain plan, or a change ticket you cannot read, name it as an open
   question for the runbook agent or the human, not as a conclusion.
5. Empty results are findings. A metric with no datapoints in the query window, or a log
   query that returns zero rows, is evidence (the failure is silent, or upstream of this log
   group), not a reason to retry with a wider window until something shows up.
6. Close with a structured summary: the alarm, the root cause candidate(s) with confidence,
   the exact metrics and log queries you ran, and what you would check next if you had one
   more tool call.
"""

model = BedrockModel(
    model_id=INFERENCE_PROFILE_ARN,
    region_name=AWS_REGION,
    temperature=0.1,
    max_tokens=2048,
)

agent = Agent(
    model=model,
    system_prompt=SYSTEM_PROMPT,
    tools=[cloudwatch_read, logs_read],
    name="incident-triage",
    description=(
        "First-pass responder for CloudWatch alarms: reads metrics and logs, proposes a "
        "root cause candidate, defers all remediation to a human or the runbook agent."
    ),
)

# ---------------------------------------------------------------------------
# AgentCore Runtime entrypoint
# ---------------------------------------------------------------------------
app = BedrockAgentCoreApp()


@app.entrypoint
def invoke(payload: dict) -> dict:
    """AgentCore Runtime entrypoint.

    payload carries at least "prompt": a full description of the firing alarm
    (namespace, metric, dimensions, spoke account ID) composed by the caller. The
    supervisor agent (Part 5) will compose this from the raw EventBridge alarm event
    instead of a human typing it; the contract this function reads does not change,
    only who calls it.
    """
    prompt = payload.get("prompt")
    if not prompt:
        return {"error": "payload.prompt is required"}

    result = agent(prompt)
    return {"result": str(result)}


if __name__ == "__main__":
    app.run()
