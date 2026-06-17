"""cost-read: AgentCore Gateway MCP tool, one Lambda, one purpose.

Reads Cost Explorer usage for a spoke account, grouped by a single dimension. The
cost agent (Part 5) is the primary caller; this part only ships the tool, not the
agent that reasons over it. See cloudwatch_read.py's module docstring for the Gateway
Lambda-target invocation contract this handler follows.

Execution role: sts:AssumeRole into ops-readonly in each configured spoke (its
AWSBillingReadOnlyAccess attachment is what actually grants ce:GetCostAndUsage, see
terraform/00-foundation/modules/spoke-roles), plus its own log group. Nothing else.
"""

import json
import os
from datetime import date, timedelta

from _sts import _boto_config, assume_role

OPS_READONLY_ROLE_NAME = os.environ.get("OPS_READONLY_ROLE_NAME", "ops-readonly")

_VALID_GRANULARITIES = ("DAILY", "MONTHLY")


def handler(event: dict, context) -> dict:
    """Lambda entrypoint for the cost-read Gateway target.

    Expected event fields: spoke_account_id, granularity ("DAILY" or "MONTHLY",
    default "DAILY"), lookback_days (default 30), group_by_dimension (default
    "SERVICE"; any Cost Explorer GroupDefinition dimension, for example "SERVICE",
    "REGION", "USAGE_TYPE").

    Returns the queried window plus a list of {period_start, group, amount,
    unit} rows. Cost Explorer's own data lag (typically up to 24 hours before a
    day's spend is final) is not something this tool can shorten; callers should
    treat the most recent 1 to 2 days of any DAILY query as provisional.
    """
    spoke_account_id = event["spoke_account_id"]
    granularity = event.get("granularity", "DAILY")
    if granularity not in _VALID_GRANULARITIES:
        raise ValueError(f"granularity must be one of {_VALID_GRANULARITIES}, got {granularity!r}")
    lookback_days = int(event.get("lookback_days", 30))
    group_by_dimension = event.get("group_by_dimension", "SERVICE")

    session = assume_role(spoke_account_id, OPS_READONLY_ROLE_NAME, "cost-read")
    cost_explorer = session.client("ce", config=_boto_config)

    end = date.today()
    start = end - timedelta(days=lookback_days)

    response = cost_explorer.get_cost_and_usage(
        TimePeriod={"Start": start.isoformat(), "End": end.isoformat()},
        Granularity=granularity,
        Metrics=["UnblendedCost"],
        GroupBy=[{"Type": "DIMENSION", "Key": group_by_dimension}],
    )

    rows = []
    for result in response["ResultsByTime"]:
        period_start = result["TimePeriod"]["Start"]
        for group in result["Groups"]:
            amount_info = group["Metrics"]["UnblendedCost"]
            rows.append({
                "period_start": period_start,
                "group": group["Keys"][0],
                "amount": amount_info["Amount"],
                "unit": amount_info["Unit"],
            })

    return {
        "spoke_account_id": spoke_account_id,
        "granularity": granularity,
        "group_by_dimension": group_by_dimension,
        "window_start": start.isoformat(),
        "window_end": end.isoformat(),
        "rows": rows,
    }


if __name__ == "__main__":
    # Local smoke test only, never runs under Lambda.
    print(json.dumps(handler({
        "spoke_account_id": "222222222222",
        "granularity": "DAILY",
        "lookback_days": 7,
        "group_by_dimension": "SERVICE",
    }, None), default=str))
