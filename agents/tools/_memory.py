"""Shared AgentCore Memory helper: shared incident state across the supervisor,
triage, runbook, and cost agents.

Every agent invoked during one incident writes what it did and found as a
short-term event (CreateEvent), tagged with the same sessionId the supervisor
minted for that incident, so the next specialist asked about it is not
re-explaining context an earlier one already gathered in the same run. A
built-in EPISODIC memory strategy (terraform/10-agent-runtime's
aws_bedrockagentcore_memory_strategy) runs asynchronously over closed sessions
and extracts structured episodes, context, reasoning, actions, outcomes, into
long-term storage; retrieve_incident_context below reads those extracted
records back, which makes it a "have we seen this before" lookup against past
incidents, not a live read of the one currently in flight.

Kept as its own module, the same shared-helper pattern agents/tools/_sts.py
established for the Gateway Lambdas: every one of the four agents needs an
identical CreateEvent and RetrieveMemoryRecords call shape, and a fix to
session or actor conventions should be one file to change, not four.
"""

import json
import os
import time

import boto3
from botocore.config import Config

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
MEMORY_ID = os.environ.get("INCIDENT_MEMORY_ID")

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})
_agentcore = boto3.client("bedrock-agentcore", region_name=AWS_REGION, config=_boto_config)


def record_incident_event(actor_id: str, session_id: str, event: dict) -> str | None:
    """Write one short-term event to the shared incident memory.

    actor_id identifies which agent wrote the event ("supervisor",
    "incident-triage", "runbook", "cost"); session_id is the incident's own
    identifier, minted once by the supervisor per incoming alarm or Slack ask
    and passed unchanged to every specialist it calls (see
    agents/supervisor/agent.py's _invoke_specialist). Returns None instead of
    raising when INCIDENT_MEMORY_ID is unset, so an agent under local test
    without a provisioned memory resource degrades to "no shared memory"
    rather than failing a diagnosis over a missing environment variable.
    """
    if not MEMORY_ID:
        return None

    response = _agentcore.create_event(
        memoryId=MEMORY_ID,
        actorId=actor_id,
        sessionId=session_id,
        eventTimestamp=time.time(),
        payload=[
            {
                "conversational": {
                    "content": {"text": json.dumps(event, default=str)},
                    "role": "ASSISTANT",
                }
            }
        ],
    )
    return response["event"]["eventId"]


def retrieve_incident_context(actor_id: str, query: str, max_results: int = 5) -> list[dict]:
    """Search long-term memory for episodes from PAST incidents relevant to query.

    Reads from the EPISODIC strategy's extracted records under the
    /incidents/{actorId} namespace, not the live event stream of the incident
    in progress: every specialist already receives that incident's own
    findings directly in the prompt the supervisor composes for it. This
    function answers "have we seen this before", not "what has already
    happened in this run". Returns an empty list, the same degrade-quietly
    behavior as record_incident_event, when INCIDENT_MEMORY_ID is unset.
    """
    if not MEMORY_ID:
        return []

    response = _agentcore.retrieve_memory_records(
        memoryId=MEMORY_ID,
        namespace=f"/incidents/{actor_id}",
        searchCriteria={"searchQuery": query, "topK": max_results},
    )
    return response.get("memoryRecordSummaries", [])
