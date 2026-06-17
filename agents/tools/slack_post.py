"""slack-post: the Step Functions Task this platform's approval wait state invokes.

Not a Gateway tool: no agent calls this directly, and it is never wired to a Gateway
target. Step Functions invokes it as a plain Lambda Task with
"Resource": "arn:aws:states:::lambda:invoke.waitForTaskToken" (see
terraform/20-gateway-tools/main.tf's state machine definition), which means this
function's own job is small and synchronous: post one Slack message carrying the
proposal and two links, then return. The actual wait happens in Step Functions after
this Lambda returns, not inside it; this Lambda does not block on a human's decision,
it only hands the task token to Slack so a human clicking a link later is what
resumes the state machine (see approval_callback.py).

Stub level on purpose: posts to an incoming webhook URL with stdlib urllib instead of
a Slack SDK dependency, and the approve/deny links are plain GET requests carrying
the task token and the original proposal as URL parameters rather than a signed,
single-use token backed by a datastore. That is a real weakness (a forwarded or
logged link is a forwarded or logged approval capability) worth hardening before this
runs against anything real; documented here rather than hidden, consistent with this
repo's own "requires per-organization hardening" framing in the README.
"""

import json
import os
import urllib.parse
import urllib.request

import boto3
from botocore.config import Config

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
SLACK_WEBHOOK_SECRET_ARN = os.environ["SLACK_WEBHOOK_SECRET_ARN"]
APPROVAL_CALLBACK_BASE_URL = os.environ["APPROVAL_CALLBACK_BASE_URL"]

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})
_secrets = boto3.client("secretsmanager", region_name=AWS_REGION, config=_boto_config)


def _slack_webhook_url() -> str:
    """Fetch the incoming webhook URL from Secrets Manager on every invocation.

    No in-process caching: this Lambda invokes rarely (once per mutation proposal,
    not once per agent turn), so the extra GetSecretValue call costs nothing that
    matters and a rotated webhook takes effect on the very next approval request
    instead of whenever this execution environment happens to recycle.
    """
    response = _secrets.get_secret_value(SecretId=SLACK_WEBHOOK_SECRET_ARN)
    return response["SecretString"]


def handler(event: dict, context) -> None:
    """Lambda entrypoint for the Step Functions waitForTaskToken Task.

    event carries the original ssm-execute proposal plus Step Functions' own
    "$$.Task.Token" injected as TaskToken by the state machine's Parameters block.
    Returns nothing meaningful to the state machine: a normal return here only tells
    Step Functions "the Task itself succeeded" (the Slack post went out), not "the
    proposal was approved". Approval or denial arrives later, out of band, through
    approval_callback.py calling SendTaskSuccess or SendTaskFailure with this same
    token.
    """
    task_token = event["TaskToken"]
    proposal = {
        "spoke_account_id": event["SpokeAccountId"],
        "ssm_document_arn": event["SsmDocument"],
        "ssm_parameters": event.get("SsmParameters", {}),
        "diagnosis": event["Diagnosis"],
        "blast_radius": event["BlastRadius"],
    }

    # The callback endpoints are stateless: everything the executor needs downstream
    # rides along in the query string instead of a server-side proposal store, see
    # this module's docstring for the trade-off. A production version replaces this
    # with a DynamoDB-backed proposal ID and a short opaque token in the link instead.
    query = urllib.parse.urlencode({
        "task_token": task_token,
        "proposal": json.dumps(proposal),
    })
    approve_url = f"{APPROVAL_CALLBACK_BASE_URL}/succeed?{query}"
    deny_url = f"{APPROVAL_CALLBACK_BASE_URL}/fail?{query}"

    message = {
        "text": (
            f"*Mutation approval requested*\n"
            f"*Spoke account:* {proposal['spoke_account_id']}\n"
            f"*Diagnosis:* {proposal['diagnosis']}\n"
            f"*Blast radius:* {proposal['blast_radius']}\n"
            f"*SSM document:* {proposal['ssm_document_arn']}\n"
            f"*Parameters:* {json.dumps(proposal['ssm_parameters'])}\n"
            f"<{approve_url}|Approve> | <{deny_url}|Deny>"
        )
    }

    request = urllib.request.Request(
        _slack_webhook_url(),
        data=json.dumps(message).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        response.read()
