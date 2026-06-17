"""cloudwatch-read: AgentCore Gateway MCP tool, one Lambda, one purpose.

Reads a CloudWatch metric's recent datapoints from a spoke account. Same logic as
agent.py's cloudwatch_read tool from Part 3, moved behind the Gateway so every agent
in the platform calls the same Lambda instead of each agent wiring its own copy of
this function directly, which is exactly the thing that stops scaling once a second
agent needs the same read.

AgentCore Gateway invokes this Lambda with the tool's declared input_schema fields as
the event payload (see terraform/20-gateway-tools/main.tf's tool_schema block for
cloudwatch-read) and matches the return value against the declared output_schema.
This handler owns none of that wiring; it only has to accept the fields the schema
promises and return JSON matching the schema it promises back.

Execution role: terraform/20-gateway-tools grants this Lambda's role exactly
sts:AssumeRole into ops-readonly in each configured spoke, plus its own log group.
Nothing else. It cannot reach a spoke account any other way.
"""

import json
import os
from datetime import datetime, timedelta, timezone

from _sts import _boto_config, assume_role

OPS_READONLY_ROLE_NAME = os.environ.get("OPS_READONLY_ROLE_NAME", "ops-readonly")


def handler(event: dict, context) -> dict:
    """Lambda entrypoint for the cloudwatch-read Gateway target.

    Expected event fields (from the tool's input_schema): spoke_account_id,
    namespace, metric_name, dimensions (object, metric dimension name/value pairs),
    lookback_minutes (default 60), stat (default "Average"),
    period_seconds (default 60).

    Returns the metric identity plus a list of {timestamp, value} datapoints ordered
    oldest to newest. An empty datapoint list is a real, reportable finding (the
    metric emitted no data in the window), not an error to retry past, same rule
    Part 3's system prompt already places on the calling agent.
    """
    spoke_account_id = event["spoke_account_id"]
    namespace = event["namespace"]
    metric_name = event["metric_name"]
    dimensions = event.get("dimensions", {})
    lookback_minutes = int(event.get("lookback_minutes", 60))
    stat = event.get("stat", "Average")
    period_seconds = int(event.get("period_seconds", 60))

    session = assume_role(spoke_account_id, OPS_READONLY_ROLE_NAME, "cloudwatch-read")
    cloudwatch = session.client("cloudwatch", config=_boto_config)

    end = datetime.now(timezone.utc)
    start = end - timedelta(minutes=lookback_minutes)

    response = cloudwatch.get_metric_statistics(
        Namespace=namespace,
        MetricName=metric_name,
        Dimensions=[{"Name": k, "Value": v} for k, v in dimensions.items()],
        StartTime=start,
        EndTime=end,
        Period=period_seconds,
        Statistics=[stat],
    )

    datapoints = sorted(response["Datapoints"], key=lambda d: d["Timestamp"])
    return {
        "namespace": namespace,
        "metric_name": metric_name,
        "dimensions": dimensions,
        "stat": stat,
        "datapoints": [
            {"timestamp": d["Timestamp"].isoformat(), "value": d[stat]}
            for d in datapoints
        ],
    }


if __name__ == "__main__":
    # Local smoke test only, never runs under Lambda. Requires AWS credentials with
    # permission to assume ops-readonly directly (i.e. a human's own role added
    # temporarily to the spoke's trust policy), not the Lambda execution role.
    print(json.dumps(handler({
        "spoke_account_id": "222222222222",
        "namespace": "AWS/ApplicationELB",
        "metric_name": "TargetResponseTime",
        "dimensions": {"LoadBalancer": "app/prod-checkout/50dc6c495c0c9188"},
        "lookback_minutes": 30,
    }, None), default=str))
