"""executor: the sole Lambda in this platform allowed to assume ops-mutate.

Invoked by Step Functions as the state after the wait-for-approval state resolves
successfully (RunApprovedAutomation in the state machine definition), never directly
by an agent or by API Gateway. terraform/00-foundation's ops-mutate trust policy
names exactly this Lambda's execution role as its only principal
(ops_mutate_assumer_role_arn), which is what makes "only the post-approval executor
can mutate a spoke" an IAM fact instead of a code-review convention: even a bug that
let some other Lambda try to assume ops-mutate would still fail at AssumeRole,
because that other Lambda's role is not on the trust policy's principal list.

By the time this function runs, a human has clicked approve in Slack, but nothing in
this wiring guarantees the document and parameters below are the exact ones that
human saw: approval_callback.py forwards the proposal from the clicked link's query
string without verifying it against what Step Functions recorded for that token (see
approval_callback.py's docstring). This function does not re-derive or re-validate
the diagnosis; its only job is to run precisely what the event says, bounded by
ops-mutate's own IAM allowlist, not by proof that a human saw this specific
combination.
"""

import json
import os

from _sts import _boto_config, assume_role

OPS_MUTATE_ROLE_NAME = os.environ.get("OPS_MUTATE_ROLE_NAME", "ops-mutate")


def handler(event: dict, context) -> dict:
    """Lambda entrypoint for the post-approval Step Functions state.

    event is the JSON that approval_callback.py passed to SendTaskSuccess as
    output: spoke_account_id, ssm_document_arn, ssm_parameters. No diagnosis or
    blast_radius fields are required here; they did their job informing the human,
    and re-checking them at execution time would only give a false sense that this
    function evaluates them, when the only check that matters, IAM's
    StartOnlyAllowlistedRunbooks statement on ops-mutate, already ran the moment
    AssumeRole below succeeds or fails.
    """
    spoke_account_id = event["spoke_account_id"]
    ssm_document_arn = event["ssm_document_arn"]
    ssm_parameters = event.get("ssm_parameters", {})

    # 300 seconds, shorter than the read tools' 900-second default in _sts.py: a
    # mutating credential should live for barely longer than the single
    # StartAutomationExecution call this function makes, not sit around able to be
    # reused for a follow-up call this function never intended to make.
    session = assume_role(
        spoke_account_id,
        OPS_MUTATE_ROLE_NAME,
        "post-approval-executor",
        duration_seconds=300,
    )
    ssm = session.client("ssm", config=_boto_config)

    response = ssm.start_automation_execution(
        DocumentName=ssm_document_arn,
        Parameters={k: [v] if not isinstance(v, list) else v for k, v in ssm_parameters.items()},
    )

    return {
        "status": "executing",
        "automation_execution_id": response["AutomationExecutionId"],
        "ssm_document_arn": ssm_document_arn,
        "spoke_account_id": spoke_account_id,
    }


if __name__ == "__main__":
    # Local smoke test only, never runs under Lambda.
    print(json.dumps(handler({
        "spoke_account_id": "222222222222",
        "ssm_document_arn": "arn:aws:ssm:eu-west-1:222222222222:document/restart-ecs-service",
        "ssm_parameters": {"ClusterName": "prod-checkout", "ServiceName": "checkout-api"},
    }, None), default=str))
