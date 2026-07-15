"""observability-notify: the one Lambda this module owns, subscribed to the
platform-alerts SNS topic that AWS Budgets, Cost Anomaly Detection, and the
per-agent CloudWatch alarms in this same module all publish to.

SNS invokes a Lambda subscriber asynchronously: SNS hands the message off and
does not wait for this function to finish. That async hop is exactly the kind
the architecture doc's Observability line ("DLQs on every async hop") is
about, and it is the one async hop this module actually owns end to end, so
it is the one this module wires a real dead-letter queue onto. See
terraform/40-observability/main.tf's aws_lambda_function.notifier resource
for the dead_letter_config block; retries here run out after Lambda's default
async retry policy (two retries), and only then does the event land on the
SQS queue this module also creates, instead of disappearing silently.

This handler does not post to Slack directly. terraform/20-gateway-tools and
agents/tools/slack_post.py already own the platform's one Slack integration
(webhook secret, message formatting, the approval-card shape); duplicating
that wiring here, in a module with no ownership of that secret, would be a
second Slack integration to keep in sync with the first. Forwarding a
budget or anomaly alert into that same channel is real future work, not done
here: it would mean either granting this Lambda's role read access to
20-gateway-tools' slack_webhook_secret_arn (a cross-module secret share) or
publishing this topic's messages onto a channel slack_post.py already
subscribes to. Either is a one-module change once someone picks it; until
then, this handler's job is to log a structured, queryable record of every
alert this platform's observability layer raises, which is itself the
minimum useful behavior: an alert that only exists as an un-searched Lambda
log line is still better than one two retries away from disappearing.
"""

import json
import logging

logger = logging.getLogger()
logger.setLevel(logging.INFO)


def _classify(sns_message: dict) -> str:
    """Best-effort label for which of the three SNS publishers sent this.

    AWS Budgets, Cost Anomaly Detection, and CloudWatch alarms (via
    alarm_actions) all shape their SNS message bodies differently and none of
    the three is guaranteed present on every message this function will ever
    see, so this only ever informs a log field, never a branch that raises on
    an unrecognized shape.
    """
    if "AlarmName" in sns_message:
        return "cloudwatch_alarm"
    if "budgetName" in sns_message or "BudgetName" in sns_message:
        return "aws_budget"
    if "anomalyDetails" in sns_message or "AnomalyDetails" in sns_message:
        return "cost_anomaly"
    return "unknown"


def handler(event: dict, context) -> dict:
    """Lambda entrypoint for the platform-alerts SNS subscription.

    event["Records"] carries one or more SNS records per Lambda invocation
    (SNS batches when messages arrive close together). Each record's Sns.Message
    is the publisher's own JSON or plain-text body, not a shape this function
    controls, so it is logged whole rather than parsed field by field. A
    downstream consumer (a future Slack forwarder, a metrics extractor) reads
    from CloudWatch Logs or from the DLQ, not from this function's return
    value: SNS discards whatever an async subscriber returns.
    """
    processed = 0
    for record in event.get("Records", []):
        sns = record.get("Sns", {})
        raw_message = sns.get("Message", "{}")
        try:
            parsed_message = json.loads(raw_message)
        except (TypeError, ValueError):
            parsed_message = {"raw": raw_message}

        logger.info(
            json.dumps(
                {
                    "alert_source": _classify(parsed_message if isinstance(parsed_message, dict) else {}),
                    "sns_subject": sns.get("Subject"),
                    "sns_topic_arn": sns.get("TopicArn"),
                    "sns_timestamp": sns.get("Timestamp"),
                    "message": parsed_message,
                }
            )
        )
        processed += 1

    return {"processed": processed}
