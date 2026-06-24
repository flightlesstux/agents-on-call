"""Shared AgentCore Gateway MCP client helper: connects a Strands agent to the
four tools Part 4 built (cloudwatch-read, logs-read, cost-read, ssm-execute)
without hand-rolling a boto3 call per tool the way agents/triage/agent.py did
before Gateway existed for that agent to connect to.

aws_bedrockagentcore_gateway.tools (terraform/20-gateway-tools) uses
authorizer_type = "AWS_IAM": every call to the Gateway's MCP endpoint is a
plain SigV4-signed HTTPS request, authenticated with the credentials an
AgentCore Runtime container already has via its own execution role, no
separate OAuth client or API key to provision for this same-account,
same-platform case. connect_gateway_tools signs each request with those
credentials and returns an MCPClient whose list_tools_sync() result plugs
straight into Agent(tools=[...]); which of the four tools an agent actually
calls is a system-prompt and IAM decision (see runbook and cost_optimizer's
own execution role scoping), not something this file decides.
"""

import os

import boto3
import httpx
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest
from mcp.client.streamable_http import streamablehttp_client
from strands.tools.mcp import MCPClient

AWS_REGION = os.environ.get("AWS_REGION", "eu-west-1")
GATEWAY_URL = os.environ.get("TOOL_GATEWAY_URL")


class _SigV4Auth(httpx.Auth):
    """httpx.Auth hook streamablehttp_client calls once per outbound request.

    Service name "bedrock-agentcore", not a per-tool Lambda's own service
    name: the signature authenticates the caller to the Gateway's AWS_IAM
    authorizer, which then decides whether this role may invoke the Gateway
    at all (see terraform/10-agent-runtime's InvokeToolGateway statement),
    before any individual tool Lambda enters the picture.
    """

    def __init__(self, region: str):
        self._region = region
        self._credentials = boto3.Session().get_credentials()

    def auth_flow(self, request: httpx.Request):
        aws_request = AWSRequest(
            method=request.method,
            url=str(request.url),
            data=request.content,
            headers=dict(request.headers),
        )
        SigV4Auth(self._credentials, "bedrock-agentcore", self._region).add_auth(aws_request)
        request.headers.update(dict(aws_request.headers))
        yield request


def connect_gateway_tools() -> MCPClient:
    """Return a connected MCPClient exposing every tool Gateway indexes.

    Raises at import time, not mid-invocation, when TOOL_GATEWAY_URL is unset:
    an agent that needs Gateway tools and does not have one configured should
    fail loudly on cold start, not on the first prompt that happens to need a
    tool call.
    """
    if not GATEWAY_URL:
        raise RuntimeError("TOOL_GATEWAY_URL is not set; this agent has no Gateway to connect to.")

    client = MCPClient(lambda: streamablehttp_client(GATEWAY_URL, auth=_SigV4Auth(AWS_REGION)))
    client.start()
    return client
