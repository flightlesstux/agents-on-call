"""Shared cross-account credential helper for the Gateway tool Lambdas.

cloudwatch_read.py, logs_read.py, and cost_read.py all assume ops-readonly before
touching a spoke account; executor.py assumes ops-mutate, and only after Step
Functions has already recorded a human approval. Same mechanics either way (mirrors
agents/triage/agent.py's _assume_ops_readonly from Part 3): a short STS session, the
shared external ID as a second factor against the confused-deputy problem, and one
function every caller goes through so the four Lambdas cannot drift on how they
authenticate against a spoke.

Kept as its own module instead of copy-pasted into each handler on purpose: a fix to
session duration or the external-ID handling here is a fix everywhere at once, not
four places to remember to update in step.
"""

import os

import boto3
from botocore.config import Config

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
SPOKE_EXTERNAL_ID = os.environ["SPOKE_EXTERNAL_ID"]

_boto_config = Config(retries={"max_attempts": 5, "mode": "adaptive"})


def assume_role(
    spoke_account_id: str,
    role_name: str,
    session_name: str,
    duration_seconds: int = 900,
) -> boto3.Session:
    """Assume a named role in the given spoke account and return a scoped session.

    role_name is ops-readonly for the three read tools, ops-mutate for the executor.
    Callers pass the role name rather than this module hardcoding one, since the two
    roles have very different trust policies (see terraform/00-foundation): ops-mutate
    trusts exactly one principal, the executor's own execution role, while
    ops-readonly trusts every read tool's execution role. Getting the wrong role here
    fails loudly at AssumeRole, not silently at the AWS API call that follows.

    session_name should be the tool or Lambda name (cloudwatch-read, executor, ...),
    not a per-invocation value: CloudTrail's RoleSessionName field is what makes
    "which Lambda made this call" answerable from the security account's trail
    without cross-referencing Lambda request IDs.

    900 seconds (15 minutes) by default rather than the 1-hour ceiling both roles'
    trust policies allow: a tool call still needing its credentials after 15 minutes
    is stuck on something else, and a shorter-lived credential shrinks the blast
    radius if it ever leaked out of the process. The executor overrides this to a
    shorter value still, see executor.py.
    """
    sts = boto3.client("sts", region_name=AWS_REGION, config=_boto_config)
    role_arn = f"arn:aws:iam::{spoke_account_id}:role/{role_name}"
    creds = sts.assume_role(
        RoleArn=role_arn,
        RoleSessionName=session_name,
        ExternalId=SPOKE_EXTERNAL_ID,
        DurationSeconds=duration_seconds,
    )["Credentials"]
    return boto3.Session(
        aws_access_key_id=creds["AccessKeyId"],
        aws_secret_access_key=creds["SecretAccessKey"],
        aws_session_token=creds["SessionToken"],
        region_name=AWS_REGION,
    )
