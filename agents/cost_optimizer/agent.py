"""Cost agent: a scheduled daily sweep, not an incident responder. EventBridge
Scheduler (terraform/10-agent-runtime, aws_scheduler_schedule.cost_agent_daily)
invokes this agent once a day, sweeping its configured spoke accounts within
that one run, not on an alarm; nothing in this file's own request handling
distinguishes a scheduled invocation from any other, the schedule lives
entirely in Terraform.

Reads Cost Explorer usage through the same AgentCore Gateway connection
Part 4 built (cost_read, plus cloudwatch_read and logs_read for corroborating
an anomaly against actual load before flagging it), and proposes rightsizing
into the identical ssm_execute approval gate the runbook agent uses. One
approval pipeline, two proposers: a human reviewing pending approvals in
Slack should not need to know or care whether a given proposal came from an
incident diagnosis or an overnight cost sweep, the gate treats both the same.

AgentCore Runtime entrypoint, same shape as agents/runbook/agent.py.
"""

import os

from bedrock_agentcore.runtime import BedrockAgentCoreApp
from strands import Agent
from strands.models import BedrockModel

from _gateway_mcp import connect_gateway_tools
from _memory import record_incident_event, retrieve_incident_context

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
INFERENCE_PROFILE_ARN = os.environ["AGENT_INFERENCE_PROFILE_ARN"]

SYSTEM_PROMPT = """You are the cost agent for a mid-size B2B SaaS ops platform.

You run once a day per spoke account, unprompted by any incident. Your tools are
whatever AgentCore Gateway exposes to your IAM role: cost_read for Cost Explorer
usage, cloudwatch_read and logs_read to corroborate a cost anomaly against actual
load before flagging it, and ssm_execute to propose a rightsizing action. You never
execute anything; ssm_execute only ever proposes, the same approval gate the runbook
agent's proposals go through.

Rules for every sweep:

1. Corroborate before proposing. A cost spike alone is not a finding worth a
   proposal; call cloudwatch_read or logs_read for the resource in question and
   confirm whether the spend matches real load (a legitimate traffic spike) or looks
   idle or misconfigured (an orphaned instance, a stuck autoscaling group) before
   ssm_execute gets called.
2. State the actual dollar shape, not a vague "cost is high". Cite the specific
   group_by_dimension value, the amount, and the comparison window cost_read
   returned. "EC2 spend in group us-east-1/m5.4xlarge rose from $40/day to $340/day
   over the last 3 days" is a finding; "costs went up" is not.
3. Every rightsizing proposal needs diagnosis and blast_radius on the ssm_execute
   call, same as any other tool caller: diagnosis restates the cost evidence,
   blast_radius states what shrinking or stopping the resource costs if the
   assumption behind the proposal is wrong (a "idle" instance that is actually a
   rarely-used batch job, for example).
4. Do not re-propose what memory already shows was proposed and denied recently for
   the same resource. Treat a repeated denial as a signal the automated read is
   missing context a human already supplied once, not as a reason to keep asking.
5. Close with a structured summary: what you checked, what you found, and either the
   exact ssm_execute call you made and its pending_approval status, or an explicit
   "no rightsizing action proposed today" if nothing crossed the bar.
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
    tools=_gateway.list_tools_sync(),
    name="cost",
    description=(
        "Daily scheduled Cost Explorer sweep per spoke. Corroborates spend anomalies "
        "against real load before proposing rightsizing, into the same ssm_execute "
        "approval gate the runbook agent uses. Read-only otherwise."
    ),
)

app = BedrockAgentCoreApp()


@app.entrypoint
def invoke(payload: dict) -> dict:
    """AgentCore Runtime entrypoint.

    payload carries "prompt" (EventBridge Scheduler's configured input: which
    spoke account to sweep and today's date) and "session_id" (minted fresh
    per scheduled run, one incident-shaped session per sweep, not shared
    across days, so retrieve_incident_context below is explicitly a
    cross-session lookup, not a same-run continuation).
    """
    prompt = payload.get("prompt")
    session_id = payload.get("session_id")
    if not prompt:
        return {"error": "payload.prompt is required"}
    if not session_id:
        return {"error": "payload.session_id is required for shared incident memory"}

    prior_episodes = retrieve_incident_context("cost", prompt)
    if prior_episodes:
        prompt = (
            f"{prompt}\n\nNote: {len(prior_episodes)} related past cost proposal(s) "
            "exist in memory; check whether any were denied before re-proposing."
        )

    result = agent(prompt)

    record_incident_event(
        actor_id="cost",
        session_id=session_id,
        event={"prompt": prompt, "result": str(result)},
    )

    return {"result": str(result)}


if __name__ == "__main__":
    app.run()
