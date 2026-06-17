"""logs-read: AgentCore Gateway MCP tool, one Lambda, one purpose.

Runs a CloudWatch Logs Insights query in a spoke account. Same logic as agent.py's
logs_read tool from Part 3, moved behind the Gateway. See cloudwatch_read.py's module
docstring for the Gateway Lambda-target invocation contract this handler follows.

Execution role: sts:AssumeRole into ops-readonly in each configured spoke, plus its
own log group. Nothing else.
"""

import json
import os
import time
from datetime import datetime, timedelta, timezone

from _sts import _boto_config, assume_role

OPS_READONLY_ROLE_NAME = os.environ.get("OPS_READONLY_ROLE_NAME", "ops-readonly")


def handler(event: dict, context) -> dict:
    """Lambda entrypoint for the logs-read Gateway target.

    Expected event fields: spoke_account_id, log_group_name, query_string,
    lookback_minutes (default 30), max_results (default 50).

    Returns the query string and matched rows, each row a dict of field name to
    value. Raises on query failure or timeout instead of returning an empty result
    that would read as "no errors" when it actually means "the query never
    finished", the same distinction Part 3's system prompt draws for the calling
    agent.
    """
    spoke_account_id = event["spoke_account_id"]
    log_group_name = event["log_group_name"]
    query_string = event["query_string"]
    lookback_minutes = int(event.get("lookback_minutes", 30))
    max_results = int(event.get("max_results", 50))

    session = assume_role(spoke_account_id, OPS_READONLY_ROLE_NAME, "logs-read")
    logs = session.client("logs", config=_boto_config)

    end = datetime.now(timezone.utc)
    start = end - timedelta(minutes=lookback_minutes)

    start_response = logs.start_query(
        logGroupName=log_group_name,
        startTime=int(start.timestamp()),
        endTime=int(end.timestamp()),
        queryString=query_string,
        limit=max_results,
    )
    query_id = start_response["queryId"]

    # 0.9s between polls, 20 attempts, 18 seconds total: identical ceiling to the
    # direct-call version in agents/triage/agent.py. A stuck query fails this tool
    # call instead of stalling the whole agent invocation or, behind the Gateway,
    # stalling the Lambda past its own configured timeout.
    for _ in range(20):
        result = logs.get_query_results(queryId=query_id)
        status = result["status"]
        if status == "Complete":
            rows = [
                {field["field"]: field["value"] for field in row}
                for row in result["results"]
            ]
            return {"query_string": query_string, "rows": rows}
        if status in ("Failed", "Cancelled", "Timeout"):
            raise RuntimeError(f"Logs Insights query {query_id} ended with status {status}")
        time.sleep(0.9)

    raise RuntimeError(f"Logs Insights query {query_id} did not complete within 18 seconds")


if __name__ == "__main__":
    # Local smoke test only, never runs under Lambda.
    print(json.dumps(handler({
        "spoke_account_id": "222222222222",
        "log_group_name": "/aws/ecs/prod-checkout",
        "query_string": 'fields @timestamp, @message | filter @message like /timeout/ | sort @timestamp desc',
        "lookback_minutes": 15,
    }, None), default=str))
