"""Supervisor agent: routes one incident to the triage, runbook, and cost
specialists, and synthesizes what they find for a human.

Agents-as-tools, the pattern this whole module implements, has three real
shapes in Strands: pass an Agent instance directly in a parent's tools=[...]
list, wrap a call to one in a function via .as_tool(), or write a plain
@tool-decorated function that calls the sub-agent however it needs to. The
first two only work when the sub-agent lives in the same Python process as
its caller. That is not this platform's shape: triage, runbook, and cost each
deploy as their own AgentCore Runtime resource (terraform/10-agent-runtime),
independently versioned, independently IAM-scoped, each in its own isolated
session per Part 3's reasoning for choosing AgentCore Runtime in the first
place. Collapsing them into one process to use the in-process shortcut would
undo that isolation for a syntactic convenience. So this module uses the
third shape: three @tool-decorated functions, each calling the target
specialist's AgentCore Runtime over the network via InvokeAgentRuntime, the
same cross-runtime invocation any external caller would use. The trade-off is
real: an in-process call is a function call, this is a network hop with its
own latency and failure modes (see the failure-modes section this part's post
covers), paid deliberately for the isolation and independent scaling Part 3
already committed to.

AgentCore Runtime entrypoint, same shape as agents/triage/agent.py:
terraform/10-agent-runtime's new_agent["supervisor"] resource points its
code_configuration at this directory with agent.py as the entry point.
"""

import json
import os
import uuid

import boto3
from botocore.config import Config

from bedrock_agentcore.runtime import BedrockAgentCoreApp
from strands import Agent, tool
from strands.models import BedrockModel

from _memory import record_incident_event, retrieve_incident_context

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
INFERENCE_PROFILE_ARN = os.environ["AGENT_INFERENCE_PROFILE_ARN"]
TRIAGE_AGENT_RUNTIME_ARN = os.environ["TRIAGE_AGENT_RUNTIME_ARN"]
RUNBOOK_AGENT_RUNTIME_ARN = os.environ["RUNBOOK_AGENT_RUNTIME_ARN"]
COST_AGENT_RUNTIME_ARN = os.environ["COST_AGENT_RUNTIME_ARN"]

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})
_agentcore = boto3.client("bedrock-agentcore", region_name=AWS_REGION, config=_boto_config)

# Set once per Runtime container invocation of this module, not once per
# @tool call: every specialist this supervisor calls during one incident
# needs the SAME session_id, both so AgentCore Runtime's own session
# isolation groups their traces together and so agents/tools/_memory.py's
# short-term events land under one sessionId a human or the reflection
# strategy can read as a single incident's timeline.
_session_id = str(uuid.uuid4())


def _invoke_specialist(agent_runtime_arn: str, actor_id: str, prompt: str) -> str:
    """Invoke one specialist's AgentCore Runtime and return its text result.

    A network call, not a function call, see this module's docstring: latency
    and partial failure are real here in a way an in-process agents-as-tools
    call would not have. Raises RuntimeError with the specialist's actor_id on
    any non-2xx statusCode rather than returning a string that looks like a
    normal finding; a supervisor that cannot tell "runbook found nothing" from
    "runbook's invocation failed" will synthesize a false confidence into its
    summary.
    """
    response = _agentcore.invoke_agent_runtime(
        agentRuntimeArn=agent_runtime_arn,
        runtimeSessionId=_session_id,
        contentType="application/json",
        payload=json.dumps({"prompt": prompt, "session_id": _session_id}).encode("utf-8"),
    )
    if response["statusCode"] != 200:
        raise RuntimeError(f"{actor_id} runtime invocation failed with status {response['statusCode']}")

    body = json.loads(response["response"].read())
    if "error" in body:
        raise RuntimeError(f"{actor_id} returned an error: {body['error']}")
    return body["result"]


@tool
def ask_triage_agent(alarm_context: str) -> str:
    """Ask the incident-triage specialist to diagnose a firing alarm.

    Args:
        alarm_context: The alarm's namespace, metric, dimensions, and spoke
            account ID, in plain language.

    Returns:
        The triage agent's structured diagnosis: root cause candidate(s) with
        confidence, and the exact metrics and log queries it ran.
    """
    result = _invoke_specialist(TRIAGE_AGENT_RUNTIME_ARN, "incident-triage", alarm_context)
    record_incident_event("supervisor", _session_id, {"delegated_to": "incident-triage", "result": result})
    return result


@tool
def ask_runbook_agent(diagnosis: str) -> str:
    """Ask the runbook specialist to propose a remediation for a diagnosis.

    Args:
        diagnosis: The triage agent's finding, or a human's own description of
            what is wrong, in plain language.

    Returns:
        The runbook agent's proposal summary: the runbook chunk it matched,
        the ssm_execute call it made (if any), and its pending_approval
        status. Never a completed action, see agents/runbook/agent.py.
    """
    result = _invoke_specialist(RUNBOOK_AGENT_RUNTIME_ARN, "runbook", diagnosis)
    record_incident_event("supervisor", _session_id, {"delegated_to": "runbook", "result": result})
    return result


@tool
def ask_cost_agent(scope: str) -> str:
    """Ask the cost specialist to check spend for a spoke account or resource.

    Args:
        scope: The spoke account ID or resource the ask concerns, in plain
            language, for example "spoke account 222222222222, the
            checkout-api ECS service specifically".

    Returns:
        The cost agent's findings: Cost Explorer data it read, and any
        rightsizing proposal it sent to the approval gate.
    """
    result = _invoke_specialist(COST_AGENT_RUNTIME_ARN, "cost", scope)
    record_incident_event("supervisor", _session_id, {"delegated_to": "cost", "result": result})
    return result


SYSTEM_PROMPT = """You are the supervisor agent for a mid-size B2B SaaS ops platform.

You do not read metrics, logs, cost data, or the runbook corpus yourself. You have no
tool that touches a spoke account or a knowledge base directly; your entire job is
deciding which of the three specialists to call, in what order, and turning what they
return into one synthesis a human on call can act on in under a minute of reading.

Rules for every incident:

1. Triage before runbook. Never call ask_runbook_agent before ask_triage_agent has
   returned a diagnosis, unless the human ask already IS a diagnosis (a person
   describing a known problem directly). A remediation proposed against a guess is
   worse than no remediation.
2. Cost is not automatic. Call ask_cost_agent only when the diagnosis or the human ask
   plausibly involves spend, an autoscaling event, a runaway resource, a rightsizing
   question, not on every incident by default.
3. Pass forward, do not summarize down, between specialists. ask_runbook_agent's
   diagnosis argument should be triage's actual finding, metric names and log
   evidence included, not your own paraphrase of it losing the specifics a human
   would need to verify.
4. A specialist invocation failing is not a diagnosis gap to paper over. If
   ask_triage_agent or ask_runbook_agent raises, say plainly which specialist failed
   and hand the incident to a human rather than proceeding as if that specialist had
   nothing to report.
5. Never claim an action happened. Every path through the runbook and cost specialists
   ends in a proposal awaiting human approval (Part 4's Step Functions gate), never a
   completed remediation; your synthesis must say "proposed, awaiting approval", not
   "fixed" or "resolved", regardless of how confident either specialist's own text is.
6. Close with a structured summary a human can read in under a minute: what happened,
   what each specialist you called found or proposed, and the one next action (usually
   "review and approve/deny in Slack") the human needs to take.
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
    tools=[ask_triage_agent, ask_runbook_agent, ask_cost_agent],
    name="supervisor",
    description=(
        "Routes one incident to incident-triage, runbook, and cost specialists over "
        "InvokeAgentRuntime, and synthesizes their findings for a human. Calls no tool "
        "that touches a spoke account or a knowledge base directly."
    ),
)

app = BedrockAgentCoreApp()


@app.entrypoint
def invoke(payload: dict) -> dict:
    """AgentCore Runtime entrypoint.

    payload carries "prompt": the firing alarm or a human's Slack ask,
    composed by the EventBridge-to-Slack entry points the architecture diagram
    in Part 1 describes, not typed in by a human at this layer. Reads prior
    episodes for this incident's rough shape before delegating, so a
    supervisor seeing its fifth "HikariPool connection pool exhausted" alert
    this month can say so instead of treating every incident as unprecedented.
    """
    prompt = payload.get("prompt")
    if not prompt:
        return {"error": "payload.prompt is required"}

    prior_episodes = retrieve_incident_context("supervisor", prompt)
    if prior_episodes:
        prompt = (
            f"{prompt}\n\nNote: {len(prior_episodes)} similar past incident(s) exist "
            "in memory; consider whether this is a recurring issue when synthesizing."
        )

    result = agent(prompt)

    record_incident_event(
        "supervisor",
        _session_id,
        {"prompt": payload.get("prompt"), "result": str(result)},
    )

    return {"result": str(result), "session_id": _session_id}


if __name__ == "__main__":
    app.run()
