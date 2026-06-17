"""ssm-execute: AgentCore Gateway MCP tool, the only mutating tool on the platform.

This is the one tool an agent calls to propose running an SSM Automation document
against a spoke. It never touches a spoke account: its IAM execution role has no
sts:AssumeRole permission into anything, only states:StartExecution against the
approval state machine below. The document actually runs, if a human approves, from
executor.py, a different Lambda holding a different role, invoked by Step Functions
after the wait state resolves. Two Lambdas, two roles, one narrow handoff between
them (a state machine execution), is what makes "the only mutating tool cannot reach
a spoke directly" a property of the wiring, not a promise this handler keeps by
choosing not to import boto3's sts client.

The document allowlist check below is a second, redundant guard on top of the real
one: ops-mutate's own IAM policy (terraform/00-foundation) already restricts
ssm:StartAutomationExecution to the same ARNs by resource-level permission, and that
IAM restriction is what actually holds if this Lambda's code has a bug. Checking here
too exists to fail fast and cheap, before a Step Functions execution and a Slack
message get created for a document that was never going to be allowed to run.
"""

import json
import os

import boto3
from botocore.config import Config

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
APPROVAL_STATE_MACHINE_ARN = os.environ["APPROVAL_STATE_MACHINE_ARN"]
ALLOWED_SSM_DOCUMENT_ARNS = frozenset(json.loads(os.environ["ALLOWED_SSM_DOCUMENT_ARNS"]))

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})
_sfn = boto3.client("stepfunctions", region_name=AWS_REGION, config=_boto_config)


def handler(event: dict, context) -> dict:
    """Lambda entrypoint for the ssm-execute Gateway target.

    Expected event fields: spoke_account_id, ssm_document_arn, ssm_parameters
    (object, the SSM Automation document's own input parameters), diagnosis (string,
    the agent's evidence-backed reasoning for why this action is proposed), and
    blast_radius (string, plain-language statement of what this action touches and
    what happens if it is wrong). diagnosis and blast_radius are not optional
    decoration: they are what the Slack approval card shows a human, and a human
    cannot approve what they cannot evaluate.

    Returns either an error (document not allowlisted, missing field) with no
    execution started, or a pending-approval status plus the state machine execution
    ARN, which is what the agent should report back as "proposed, awaiting a human"
    rather than "done".
    """
    spoke_account_id = event["spoke_account_id"]
    ssm_document_arn = event["ssm_document_arn"]
    ssm_parameters = event.get("ssm_parameters", {})
    diagnosis = event["diagnosis"]
    blast_radius = event["blast_radius"]

    if ssm_document_arn not in ALLOWED_SSM_DOCUMENT_ARNS:
        return {
            "status": "rejected",
            "reason": f"{ssm_document_arn} is not on the allowlist; no approval request was created.",
        }

    execution = _sfn.start_execution(
        stateMachineArn=APPROVAL_STATE_MACHINE_ARN,
        input=json.dumps({
            "spoke_account_id": spoke_account_id,
            "ssm_document_arn": ssm_document_arn,
            "ssm_parameters": ssm_parameters,
            "diagnosis": diagnosis,
            "blast_radius": blast_radius,
        }),
    )

    return {
        "status": "pending_approval",
        "execution_arn": execution["executionArn"],
        "message": (
            "Proposal sent to Slack for human approval. This action has NOT run yet "
            "and will not run unless a human approves it."
        ),
    }


if __name__ == "__main__":
    # Local smoke test only, never runs under Lambda.
    print(json.dumps(handler({
        "spoke_account_id": "222222222222",
        "ssm_document_arn": "arn:aws:ssm:eu-west-1:222222222222:document/restart-ecs-service",
        "ssm_parameters": {"ClusterName": "prod-checkout", "ServiceName": "checkout-api"},
        "diagnosis": "HikariPool-1 connection pool exhausted, 41 matching log rows in the last 15 minutes.",
        "blast_radius": "Restarts one ECS service (checkout-api) in prod-checkout; brief connection drop during restart.",
    }, None), default=str))
