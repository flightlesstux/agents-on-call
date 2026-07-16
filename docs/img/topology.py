"""AWS topology diagram for the Agents on Call platform.

Reproducible diagram, source of truth is docs/architecture.md (the Mermaid
diagrams there are canonical, this PNG is a visual companion for the README).

Icon notes (no official AWS icon exists for these, closest icon used instead,
label always says what the node really is):
  - AgentCore Runtime and the four Strands agents: diagrams.aws.ml.Sagemaker
    (closest managed-ML-hosting icon in the diagrams library).
  - AgentCore Memory: diagrams.aws.database.Dynamodb (session and long-term
    state store, Dynamodb icon reads as "managed state store").
  - Bedrock Guardrails: diagrams.aws.security.Shield (protective control
    icon, distinct from the Bedrock model icon it wraps).
  - Bedrock Knowledge Base: diagrams.aws.ml.Kendra (closest managed-retrieval
    icon; the real service is Bedrock Knowledge Bases).

Run:
  <venv>/bin/python docs/img/topology.py
Produces docs/img/topology.png
"""

from diagrams import Cluster, Diagram, Edge
from diagrams.aws.compute import Lambda
from diagrams.aws.cost import Budgets
from diagrams.aws.database import Dynamodb
from diagrams.aws.integration import Eventbridge, EventbridgeScheduler, StepFunctions
from diagrams.aws.management import Organizations, OrganizationsOrganizationalUnit
from diagrams.aws.ml import Bedrock, Kendra, Sagemaker
from diagrams.aws.management import Cloudwatch
from diagrams.aws.network import APIGateway
from diagrams.aws.security import IAM, IAMRole, Shield
from diagrams.aws.storage import S3

graph_attr = {
    "fontsize": "22",
    "bgcolor": "white",
    "pad": "0.4",
    "nodesep": "0.45",
    "ranksep": "0.8",
    "splines": "spline",
}

node_attr = {
    "fontsize": "12",
}

cluster_attr = {
    "fontsize": "14",
}

with Diagram(
    "Agents on Call: AWS Topology",
    filename="docs/img/topology",
    outformat="png",
    direction="LR",
    graph_attr=graph_attr,
    node_attr=node_attr,
    show=False,
):
    with Cluster("management account\norg root, SCPs, no workloads", graph_attr=cluster_attr):
        mgmt = Organizations("Organizations")

    with Cluster("security account\nCloudTrail, GuardDuty,\nSecurity Hub delegated admin", graph_attr=cluster_attr):
        sec = OrganizationsOrganizationalUnit("org security tooling")

    with Cluster("workload accounts (~30 spokes)", graph_attr=cluster_attr):
        ro_role = IAMRole("ops-readonly\nread-only managed policies\n+ explicit denies")
        mut_role = IAMRole("ops-mutate\nscoped SSM Automation only")

    with Cluster("ops-tooling account: the agent platform", graph_attr=cluster_attr):
        with Cluster("Entry", graph_attr=cluster_attr):
            eb = Eventbridge("EventBridge bus\ncross-account alarms")
            slack = APIGateway("Slack app\nAPI Gateway + verifier")
            sched = EventbridgeScheduler("Scheduler\ndaily cost sweep")

        with Cluster("Agent layer: AgentCore Runtime", graph_attr=cluster_attr):
            supervisor = Sagemaker("supervisor")
            triage = Sagemaker("incident-triage")
            runbook = Sagemaker("runbook")
            cost_agent = Sagemaker("cost")
            memory = Dynamodb("AgentCore Memory")
            identity = IAM("AgentCore Identity")

        with Cluster("Model layer", graph_attr=cluster_attr):
            bedrock = Bedrock("Bedrock\ncross-region inference profiles")
            guardrails = Shield("Bedrock Guardrails\nPII, denied topics,\nprompt-attack filters")
            kb = Kendra("Knowledge Base\nrunbook corpus")

        with Cluster("Tool layer: AgentCore Gateway", graph_attr=cluster_attr):
            gateway = APIGateway("AgentCore Gateway\nMCP tools")
            t_cw = Lambda("cloudwatch-read")
            t_logs = Lambda("logs-read")
            t_cost = Lambda("cost-read")
            t_ssm = Lambda("ssm-execute")

        with Cluster("Approval gate", graph_attr=cluster_attr):
            sfn = StepFunctions("Step Functions\nwaitForTaskToken")
            executor = Lambda("post-approval executor")

        with Cluster("Observability", graph_attr=cluster_attr):
            cw = Cloudwatch("CloudWatch\nOTEL traces, dashboards")
            s3_logs = S3("invocation logs")
            budgets = Budgets("Budgets +\nCost Anomaly Detection")

    # Org-level SCP relationship (dotted, control plane not data plane).
    mgmt >> Edge(style="dotted", label="SCPs") >> sec

    # Invisible rank-pulling edges only, keep management and security on the
    # same left-hand column as Entry instead of floating disconnected.
    mgmt >> Edge(style="invis") >> eb
    sec >> Edge(style="invis") >> eb

    # Entry into the agent layer.
    eb >> supervisor
    slack >> supervisor
    sched >> cost_agent

    # Supervisor fans out to specialists, wires memory and identity.
    supervisor >> triage
    supervisor >> runbook
    supervisor >> cost_agent
    supervisor >> identity
    triage >> memory
    runbook >> memory
    cost_agent >> memory

    # Agents call the model layer.
    triage >> bedrock
    runbook >> bedrock
    cost_agent >> bedrock
    bedrock >> guardrails
    triage >> kb
    runbook >> kb

    # Agents reach tools through the gateway.
    supervisor >> gateway
    gateway >> t_cw
    gateway >> t_logs
    gateway >> t_cost
    gateway >> t_ssm

    # Read tools assume the read-only spoke role.
    t_cw >> Edge(color="darkgreen", label="assume ops-readonly") >> ro_role
    t_logs >> Edge(color="darkgreen") >> ro_role
    t_cost >> Edge(color="darkgreen") >> ro_role

    # Mutating path: gateway hands off to Step Functions, never direct.
    t_ssm >> sfn
    sfn >> Edge(label="context + approval") >> slack
    sfn >> Edge(label="approved") >> executor
    executor >> Edge(color="firebrick", style="bold", label="assume ops-mutate") >> mut_role

    # Observability taps.
    bedrock >> Edge(style="dashed") >> cw
    gateway >> Edge(style="dashed") >> s3_logs
    cost_agent >> Edge(style="dashed") >> budgets
