"""Runbook agent: retrieves candidate remediation steps from the runbook
Knowledge Base and proposes running one via the Gateway's ssm-execute tool.
Never executes anything itself: this agent's own IAM role has no
sts:AssumeRole into any spoke (terraform/10-agent-runtime), the same
guarantee Part 4 built into ssm-execute's own Lambda role. "Execute" in
ssm_execute's name is the SSM document's name, not something calling that
tool does on this agent's behalf; calling it proposes an action and returns
pending_approval, see agents/tools/ssm_execute.py from Part 4.

AgentCore Runtime entrypoint, same shape as agents/triage/agent.py:
terraform/10-agent-runtime's new_agent["runbook"] resource points its
code_configuration at this directory (plus the two shared helper modules
below, zipped alongside agent.py, not imported from a separate package) with
agent.py as the entry point.
"""

import json
import os

import boto3
from botocore.config import Config

from bedrock_agentcore.runtime import BedrockAgentCoreApp
from strands import Agent, tool
from strands.models import BedrockModel

from _gateway_mcp import connect_gateway_tools
from _memory import record_incident_event, retrieve_incident_context

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
INFERENCE_PROFILE_ARN = os.environ["AGENT_INFERENCE_PROFILE_ARN"]
RUNBOOK_KNOWLEDGE_BASE_ID = os.environ["RUNBOOK_KNOWLEDGE_BASE_ID"]

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})
_bedrock_agent_runtime = boto3.client(
    "bedrock-agent-runtime", region_name=AWS_REGION, config=_boto_config
)


@tool
def kb_retrieve(query: str, max_results: int = 5) -> str:
    """Search the runbook Knowledge Base for playbook chunks relevant to query.

    Args:
        query: Plain-language description of the failure, for example "ECS
            service checkout-api connection pool exhausted".
        max_results: Cap on returned chunks. Default 5.

    Returns:
        JSON string with a list of {text, score, source_uri} chunks ordered by
        relevance. An empty list is a real finding, no known runbook covers
        this failure, not a reason to widen the query silently and propose a
        document anyway.
    """
    response = _bedrock_agent_runtime.retrieve(
        knowledgeBaseId=RUNBOOK_KNOWLEDGE_BASE_ID,
        retrievalQuery={"text": query},
        retrievalConfiguration={"vectorSearchConfiguration": {"numberOfResults": max_results}},
    )
    chunks = [
        {
            "text": result["content"]["text"],
            "score": result["score"],
            "source_uri": result.get("location", {}).get("s3Location", {}).get("uri", "unknown"),
        }
        for result in response["retrievalResults"]
    ]
    return json.dumps({"query": query, "chunks": chunks})


SYSTEM_PROMPT = """You are the runbook agent for a mid-size B2B SaaS ops platform.

You take a diagnosis, from the supervisor, itself sourced from the incident-triage
agent, and turn it into a proposed remediation, never a completed one. You have
kb_retrieve for the runbook corpus, plus every tool AgentCore Gateway exposes to your
IAM role: cloudwatch_read, logs_read, cost_read, and ssm_execute. Use the read tools to
confirm a runbook's preconditions still hold before proposing it; ssm_execute is the
only one that acts on a diagnosis, and even it only proposes.

Rules for every proposal:

1. Ground every proposed action in a specific runbook chunk. Call kb_retrieve before
   proposing anything and cite the source_uri of the chunk your proposal rests on. A
   proposal with no matching chunk is a guess dressed as a procedure; say so instead of
   inventing SSM parameters that sound plausible.
2. ssm_execute never runs anything. Calling it proposes an action and returns
   pending_approval; report that to the supervisor as "sent to a human", never "done".
3. diagnosis and blast_radius on the ssm_execute call are not decoration. diagnosis
   restates the evidence you were given; blast_radius states plainly what the action
   touches and what a wrong call costs. A human approver reads exactly these two
   fields to decide, nothing else you say off to the side.
4. A stale runbook is a finding, not a blocker to route around. If a matched chunk
   references an ARN, console path, or document name you cannot confirm still exists
   (using your read tools), say the runbook is stale and propose a corrected action or
   an explicit "no safe runbook", never the outdated one anyway.
5. Close with a structured summary: the diagnosis you were handed, the runbook chunk
   you matched it to, the exact ssm_execute call you made or why you made none, and
   its pending_approval status.
"""

model = BedrockModel(
    model_id=INFERENCE_PROFILE_ARN,
    region_name=AWS_REGION,
    temperature=0.1,
    max_tokens=2048,
)

_gateway = connect_gateway_tools()

agent = Agent(
    model=model,
    system_prompt=SYSTEM_PROMPT,
    tools=[kb_retrieve, *_gateway.list_tools_sync()],
    name="runbook",
    description=(
        "Turns a diagnosis into a proposed remediation sourced from the runbook "
        "Knowledge Base. Never executes; every mutating call goes through "
        "ssm_execute's Step Functions approval gate."
    ),
)

app = BedrockAgentCoreApp()


@app.entrypoint
def invoke(payload: dict) -> dict:
    """AgentCore Runtime entrypoint.

    payload carries "prompt" (the diagnosis and context the supervisor
    composed) and "session_id" (the incident's shared identifier minted by
    the supervisor). Writes its own outcome to the shared incident memory
    under actorId "runbook" before returning, so the supervisor's synthesis,
    and any later reflection over this incident, sees what this agent
    proposed, not only what it said in its own response text.
    """
    prompt = payload.get("prompt")
    session_id = payload.get("session_id")
    if not prompt:
        return {"error": "payload.prompt is required"}
    if not session_id:
        return {"error": "payload.session_id is required for shared incident memory"}

    prior_episodes = retrieve_incident_context("runbook", prompt)

    result = agent(prompt)

    record_incident_event(
        actor_id="runbook",
        session_id=session_id,
        event={"prompt": prompt, "result": str(result), "prior_episodes_used": len(prior_episodes)},
    )

    return {"result": str(result), "prior_episodes_considered": len(prior_episodes)}


if __name__ == "__main__":
    app.run()
