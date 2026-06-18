"""approval-callback: the Lambda behind API Gateway's /succeed and /fail routes.

A human clicking the Approve or Deny link slack_post.py generated lands here. This
handler's entire job is translating that click into exactly one Step Functions call:
SendTaskSuccess on /succeed, SendTaskFailure on /fail, both addressed by the task
token carried in the link's query string, not by any state-machine ARN. That
addressing is why this Lambda's IAM policy grants states:SendTaskSuccess and
states:SendTaskFailure on Resource "*": neither API accepts a resource-scoped ARN,
the task token itself is the only handle Step Functions gives a caller for a
specific paused execution, and IAM has nothing more specific to scope against (see
terraform/20-gateway-tools/main.tf's approval_callback_permissions for the same
point made in HCL).

The output attached to SendTaskSuccess becomes the input to whatever state follows
the wait state, RunApprovedAutomation in the state machine definition, which is how
the original proposal (spoke_account_id, ssm_document_arn, ssm_parameters) reaches
executor.py despite this Lambda holding no memory of it beyond the current request.

Risk worth flagging here: this handler never checks the proposal carried in the
link's query string against what Step Functions actually recorded when ssm-execute
started the execution for that token. It trusts the caller-supplied JSON as-is and
forwards it straight to send_task_success, so a tampered link could substitute a
different ssm_document_arn or ssm_parameters than the ones a human actually saw in
Slack. ops-mutate's own IAM allowlist (Part 2) bounds what that substitution can run,
but nothing in this Lambda enforces that the document-and-parameters combination a
human approved is the one executor.py ends up receiving.
"""

import json
import os
import urllib.parse

import boto3
from botocore.config import Config

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})
_sfn = boto3.client("stepfunctions", region_name=AWS_REGION, config=_boto_config)


def _parse_query_string(event: dict) -> dict:
    """Extract task_token and proposal from an API Gateway HTTP API v2 event.

    API Gateway HTTP APIs (payload format 2.0) put the raw query string on
    rawQueryString rather than pre-parsing it into queryStringParameters the way
    REST APIs (v1) do for repeated keys, but for the single-valued parameters this
    handler expects, queryStringParameters is populated and simpler to read.
    """
    params = event.get("queryStringParameters") or {}
    if "task_token" not in params or "proposal" not in params:
        raise ValueError("task_token and proposal query parameters are both required")
    return {
        "task_token": params["task_token"],
        "proposal": json.loads(urllib.parse.unquote(params["proposal"])),
    }


def handler(event: dict, context) -> dict:
    """Lambda entrypoint for both the /succeed and /fail API Gateway routes.

    Which route fired distinguishes approve from deny; event["rawPath"] carries
    that ("/succeed" or "/fail"), set by the two aws_apigatewayv2_route resources
    that both point at this same integration.
    """
    parsed = _parse_query_string(event)
    task_token = parsed["task_token"]
    proposal = parsed["proposal"]
    path = event.get("rawPath", "")

    if path.endswith("/succeed"):
        _sfn.send_task_success(taskToken=task_token, output=json.dumps(proposal))
        body = "Approved. The executor will run the proposed action shortly."
    elif path.endswith("/fail"):
        _sfn.send_task_failure(
            taskToken=task_token,
            error="ApprovalDenied",
            cause="A human denied this mutation proposal in Slack.",
        )
        body = "Denied. No action will run."
    else:
        return {"statusCode": 404, "body": "Unknown callback path."}

    return {
        "statusCode": 200,
        "headers": {"Content-Type": "text/plain"},
        "body": body,
    }
