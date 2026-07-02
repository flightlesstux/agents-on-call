# Agent Runtime: AgentCore Runtime hosting the triage agent from
# agents/triage/agent.py, its execution role, and the S3 code artifact that
# role pulls from. Deploys after 00-foundation; consumes that module's
# ops-readonly role name and the triage agent's application inference
# profile ARN as inputs (see variables.tf), rather than re-deriving them.
#
# Artifact type: agent_runtime_artifact.code_configuration (S3 zip), not
# container_configuration (ECR image). Both are valid per the
# aws_bedrockagentcore_agent_runtime schema; code_configuration was chosen
# because it is the direct-code-deployment path AgentCore's own CLI defaults
# to (CodeZip), and this agent has exactly two dependencies
# (strands-agents, bedrock-agentcore) with no need for a custom base image,
# system packages, or a Dockerfile to maintain. A future part that needs
# compiled dependencies or a non-Python runtime would be the trigger to
# switch this module to container_configuration; nothing else in this
# design depends on staying on one artifact type.
#
# Runtime requires ARM64 (Graviton): the code_configuration.runtime value
# below selects the Python interpreter version, not the CPU architecture,
# but any dependency with compiled extensions must resolve to an
# ARM64/manylinux wheel or the deployment fails ELF-header validation at
# upload time. Neither of this agent's two dependencies ships compiled
# extensions today; a future dependency that does would need
# `pip install --platform manylinux2014_aarch64 --only-binary=:all:` in
# whatever CI step produces the artifact this module is pointed at.

terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.47.0, < 7.0.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = var.tags
  }
}

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------
# Code artifact
# ---------------------------------------------------------------------------
# archive_file here is a local convenience for this example: it zips the
# agent's source so `terraform validate` and `terraform plan` are runnable
# without a separate build step. It does NOT vendor strands-agents or
# bedrock-agentcore into the zip, and code_configuration.code does not
# accept a requirements file. A real deployment pipeline builds the
# dependency-inclusive, ARM64-validated zip in CI (the AgentCore CLI's
# `deploy` command does this automatically) and this module's
# archive_source_dir/output_path would point at that CI artifact instead.
data "archive_file" "triage_agent_code" {
  type        = "zip"
  source_dir  = "${path.module}/${var.code_source_dir}"
  output_path = "${path.module}/.build/triage-agent.zip"
}

resource "aws_s3_bucket" "agent_artifacts" {
  bucket = "${var.platform_name}-agent-artifacts-${data.aws_caller_identity.current.account_id}"

  tags = var.tags
}

resource "aws_s3_bucket_versioning" "agent_artifacts" {
  bucket = aws_s3_bucket.agent_artifacts.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Keying by the zip's own MD5 means every code change uploads a new object
# and every unchanged apply is a no-op, without hand-maintained version
# numbers. code_configuration.code.s3.version_id below pins the runtime to
# this exact object version regardless of what else later lands under the
# same key.
resource "aws_s3_object" "triage_agent_code" {
  bucket = aws_s3_bucket.agent_artifacts.id
  key    = "triage/triage-agent.zip"
  source = data.archive_file.triage_agent_code.output_path
  etag   = data.archive_file.triage_agent_code.output_md5

  # Without this, the object can be created before versioning finishes
  # enabling on the bucket, and version_id below comes back null on first
  # apply, which aws_bedrockagentcore_agent_runtime then rejects.
  depends_on = [aws_s3_bucket_versioning.agent_artifacts]
}

# ---------------------------------------------------------------------------
# Execution role
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "triage_runtime_trust" {
  statement {
    sid     = "AssumeByAgentCoreRuntimeService"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["bedrock-agentcore.amazonaws.com"]
    }

    # Confused-deputy protection: without these, any AgentCore Runtime in
    # any account could ask this role to assume it. Scopes the trust to
    # runtimes running in this account (SourceAccount) and specifically to
    # bedrock-agentcore resources in this account and region (SourceArn),
    # matching the pattern AWS documents for bedrock-agentcore.amazonaws.com
    # execution role trust policies.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:bedrock-agentcore:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

resource "aws_iam_role" "triage_runtime" {
  name               = "${var.platform_name}-triage-agent-runtime"
  assume_role_policy = data.aws_iam_policy_document.triage_runtime_trust.json

  tags = var.tags
}

# Cross-region inference authorizes at two levels: the application
# inference profile this agent calls, and the underlying foundation models
# that profile can route requests to across its configured region set.
# Scoping only to the profile ARN produces AccessDeniedException on
# invocations that route to a region this role has no foundation-model
# grant in, which reads as an intermittent failure rather than a plain
# missing permission, the same trap 00-foundation's comment on Bedrock
# model access describes for the model-access entitlement itself.
data "aws_iam_policy_document" "triage_runtime_permissions" {
  statement {
    sid    = "InvokeInferenceProfile"
    effect = "Allow"
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = [var.agent_inference_profile_arn]
  }

  statement {
    sid    = "InvokeUnderlyingFoundationModels"
    effect = "Allow"
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = ["arn:aws:bedrock:*::foundation-model/*"]
  }

  statement {
    sid     = "AssumeOpsReadonlyInSpokes"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    resources = [
      for account_id in var.spoke_account_ids :
      "arn:aws:iam::${account_id}:role/${var.ops_readonly_role_name}"
    ]
  }

  statement {
    sid       = "ReadOwnCodeArtifact"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.agent_artifacts.arn}/triage/*"]
  }

  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams",
    ]
    resources = ["arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/bedrock-agentcore/runtimes/*"]
  }
}

resource "aws_iam_role_policy" "triage_runtime_permissions" {
  name   = "triage-agent-runtime-permissions"
  role   = aws_iam_role.triage_runtime.id
  policy = data.aws_iam_policy_document.triage_runtime_permissions.json
}

# ---------------------------------------------------------------------------
# AgentCore Runtime
# ---------------------------------------------------------------------------
resource "aws_bedrockagentcore_agent_runtime" "triage" {
  agent_runtime_name = "${replace(var.platform_name, "-", "_")}_triage"
  description        = "Incident-triage agent: reads CloudWatch metrics and Logs Insights across spokes, diagnoses, never mutates."
  role_arn           = aws_iam_role.triage_runtime.arn

  agent_runtime_artifact {
    code_configuration {
      entry_point = ["agent.py"]
      runtime     = "PYTHON_3_12"

      code {
        s3 {
          bucket     = aws_s3_bucket.agent_artifacts.id
          prefix     = aws_s3_object.triage_agent_code.key
          version_id = aws_s3_object.triage_agent_code.version_id
        }
      }
    }
  }

  environment_variables = {
    AWS_REGION                  = var.aws_region
    AGENT_INFERENCE_PROFILE_ARN = var.agent_inference_profile_arn
    OPS_READONLY_ROLE_NAME      = var.ops_readonly_role_name
    SPOKE_EXTERNAL_ID           = var.spoke_external_id
  }

  # PUBLIC, not VPC: this agent's only outbound calls are Bedrock model
  # invocation and cross-account sts:AssumeRole plus the resulting
  # CloudWatch/Logs API calls, all public AWS service endpoints reached over
  # IAM-authenticated HTTPS. There is no private network resource (a
  # database, an internal load balancer) this agent talks to directly, so a
  # VPC attachment would add NAT/endpoint cost and complexity with nothing
  # to show for it. A future tool that must reach something inside a VPC is
  # the trigger to revisit this, not a default-security instinct to VPC
  # everything.
  network_configuration {
    network_mode = "PUBLIC"
  }

  protocol_configuration {
    server_protocol = "HTTP"
  }

  tags = merge(var.tags, {
    Agent = "triage"
  })
}

# ---------------------------------------------------------------------------
# Part 5: shared incident memory, and three more agent runtimes
# ---------------------------------------------------------------------------
# Everything below is additive to the triage runtime above, not a rewrite of
# it: that resource block, its execution role, and its code artifact stay
# exactly as Part 3 shipped them. The three new agents share close to
# identical shape (same artifact type, same base permission set, same
# network and protocol configuration), the same DRY pressure Part 4 hit at
# Gateway's four tools, so these use a local map and for_each instead of
# three more triage-shaped blocks pasted in turn. Triage is left as the
# explicit one-off it already was rather than folded into the same pattern:
# rewriting Part 3's already-shipped block to match would be a Part 5 diff
# to Part 3's code for no behavior change, and this series adds, it does not
# silently refactor, what an earlier part already shipped.

# ---------------------------------------------------------------------------
# AgentCore Memory: shared incident state across all four agents
# ---------------------------------------------------------------------------
# One memory resource for the whole platform, not one per agent: the point
# of the supervisor pattern is that triage's findings, runbook's proposal,
# and cost's sweep results are legible to each other and to the supervisor
# synthesizing them, which only holds if every agent writes into the same
# memoryId. actorId (see agents/tools/_memory.py) is what tells one agent's
# events apart from another's inside that shared memory, not a separate
# memory resource per agent.
resource "aws_bedrockagentcore_memory" "incident" {
  name                  = "${replace(var.platform_name, "-", "_")}_incident_memory"
  description           = "Shared short-term event stream and long-term episodic memory for one incident's supervisor, triage, runbook, and cost agents."
  event_expiry_duration = var.memory_event_expiry_days

  # memory_execution_role_arn deliberately omitted: per the fact table, it
  # is required only when a memory uses a CUSTOM strategy with a
  # model-processing override block (SEMANTIC_OVERRIDE,
  # USER_PREFERENCE_OVERRIDE, and so on). EPISODIC below is a built-in
  # type, not CUSTOM, so AWS runs its own reflection step without this
  # platform needing to grant or manage a role for it.
  tags = merge(var.tags, { Component = "memory" })
}

# EPISODIC is one of four built-in strategy types (SEMANTIC, SUMMARIZATION,
# USER_PREFERENCE, EPISODIC), at most one of each per memory. AWS runs a
# reflection step over closed sessions that extracts structured episodes,
# context, reasoning, actions, outcomes, into long-term storage under the
# namespace below; agents/tools/_memory.py's retrieve_incident_context reads
# those back for a NEW incident that resembles a past one. Terraform support
# for this strategy type landed 2026-04-29, almost two months before this
# part's own date; see the fact table's Part 5 entry.
resource "aws_bedrockagentcore_memory_strategy" "episodic" {
  name       = "incident-episodes"
  memory_id  = aws_bedrockagentcore_memory.incident.id
  type       = "EPISODIC"
  namespaces = ["/incidents/{actorId}"]
}

# ---------------------------------------------------------------------------
# Three new agent runtimes: supervisor, runbook, cost_optimizer
# ---------------------------------------------------------------------------
locals {
  new_agents = {
    supervisor = {
      description              = "Supervisor agent: routes an incident to triage, runbook, and cost specialists over InvokeAgentRuntime, synthesizes their findings for a human. Calls no tool that touches a spoke or a knowledge base directly."
      needs_gateway            = false
      needs_kb                 = false
      needs_invoke_specialists = true
    }
    runbook = {
      description              = "Runbook agent: retrieves candidate SSM Automation steps from the runbook Knowledge Base, proposes execution via the Gateway's ssm-execute tool. Never executes directly."
      needs_gateway            = true
      needs_kb                 = true
      needs_invoke_specialists = false
    }
    cost_optimizer = {
      description              = "Cost agent: scheduled daily sweep over spoke Cost Explorer data via the Gateway's cost-read tool, proposes rightsizing via ssm-execute into the same approval gate as runbook."
      needs_gateway            = true
      needs_kb                 = false
      needs_invoke_specialists = false
    }
  }

  # agent.py plus whichever shared agents/tools/ helper modules that agent's
  # code imports, zipped flat into one archive so `from _memory import ...`
  # resolves the same way at runtime as it does in this repo's own
  # directory layout. Every new agent needs _memory.py; only the two that
  # connect to Gateway need _gateway_mcp.py too.
  new_agent_files = {
    supervisor     = ["_memory.py"]
    runbook        = ["_memory.py", "_gateway_mcp.py"]
    cost_optimizer = ["_memory.py", "_gateway_mcp.py"]
  }
}

data "archive_file" "new_agent_code" {
  for_each    = local.new_agents
  type        = "zip"
  output_path = "${path.module}/.build/${each.key}-agent.zip"

  source {
    content  = file("${path.module}/../../agents/${each.key}/agent.py")
    filename = "agent.py"
  }

  dynamic "source" {
    for_each = local.new_agent_files[each.key]
    content {
      content  = file("${path.module}/../../agents/tools/${source.value}")
      filename = source.value
    }
  }
}

resource "aws_s3_object" "new_agent_code" {
  for_each = local.new_agents

  bucket = aws_s3_bucket.agent_artifacts.id
  key    = "${each.key}/${each.key}-agent.zip"
  source = data.archive_file.new_agent_code[each.key].output_path
  etag   = data.archive_file.new_agent_code[each.key].output_md5

  depends_on = [aws_s3_bucket_versioning.agent_artifacts]
}

# Same trust policy triage's own runtime role uses: identical content
# regardless of which agent it names, since it trusts the AgentCore Runtime
# service scoped to this account and region, not to any one agent.
resource "aws_iam_role" "new_agent_runtime" {
  for_each = local.new_agents

  name               = "${var.platform_name}-${replace(each.key, "_", "-")}-agent-runtime"
  assume_role_policy = data.aws_iam_policy_document.triage_runtime_trust.json

  tags = var.tags
}

data "aws_iam_policy_document" "new_agent_permissions" {
  for_each = local.new_agents

  statement {
    sid    = "InvokeInferenceProfile"
    effect = "Allow"
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = [var.new_agent_inference_profile_arns[each.key]]
  }

  statement {
    sid    = "InvokeUnderlyingFoundationModels"
    effect = "Allow"
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = ["arn:aws:bedrock:*::foundation-model/*"]
  }

  statement {
    sid       = "ReadOwnCodeArtifact"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.agent_artifacts.arn}/${each.key}/*"]
  }

  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams",
    ]
    resources = ["arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/bedrock-agentcore/runtimes/*"]
  }

  # Every agent writes its own events and reads long-term episodes back,
  # scoped to exactly the one memory resource this module owns, not a
  # wildcard across whatever memories might exist in the account later.
  statement {
    sid    = "UseIncidentMemory"
    effect = "Allow"
    actions = [
      "bedrock-agentcore:CreateEvent",
      "bedrock-agentcore:RetrieveMemoryRecords",
    ]
    resources = [aws_bedrockagentcore_memory.incident.arn]
  }

  dynamic "statement" {
    for_each = each.value.needs_gateway ? [1] : []
    content {
      sid       = "InvokeToolGateway"
      effect    = "Allow"
      actions   = ["bedrock-agentcore:InvokeGateway"]
      resources = [var.tool_gateway_arn]
    }
  }

  dynamic "statement" {
    for_each = each.value.needs_kb ? [1] : []
    content {
      sid       = "RetrieveRunbookKnowledgeBase"
      effect    = "Allow"
      actions   = ["bedrock-agent-runtime:Retrieve"]
      resources = [var.runbook_kb_arn]
    }
  }

  # Only the supervisor gets this statement, and it is the one place in
  # this module that reaches forward to the other two agents' own runtime
  # resources below. Terraform resolves the resulting dependency from the
  # HCL references here, not from where each resource sits in the file:
  # runbook and cost_optimizer's own roles and runtimes have no such
  # back-reference to supervisor, so they apply first, and supervisor's
  # role (and therefore its runtime) applies after theirs, automatically.
  dynamic "statement" {
    for_each = each.value.needs_invoke_specialists ? [1] : []
    content {
      sid    = "InvokeSpecialistRuntimes"
      effect = "Allow"
      actions = [
        "bedrock-agentcore:InvokeAgentRuntime",
      ]
      resources = [
        aws_bedrockagentcore_agent_runtime.triage.agent_runtime_arn,
        aws_bedrockagentcore_agent_runtime.new_agent["runbook"].agent_runtime_arn,
        aws_bedrockagentcore_agent_runtime.new_agent["cost_optimizer"].agent_runtime_arn,
      ]
    }
  }
}

resource "aws_iam_role_policy" "new_agent_permissions" {
  for_each = local.new_agents

  name   = "${each.key}-agent-runtime-permissions"
  role   = aws_iam_role.new_agent_runtime[each.key].id
  policy = data.aws_iam_policy_document.new_agent_permissions[each.key].json
}

resource "aws_bedrockagentcore_agent_runtime" "new_agent" {
  for_each = local.new_agents

  agent_runtime_name = "${replace(var.platform_name, "-", "_")}_${each.key}"
  description        = each.value.description
  role_arn           = aws_iam_role.new_agent_runtime[each.key].arn

  agent_runtime_artifact {
    code_configuration {
      entry_point = ["agent.py"]
      runtime     = "PYTHON_3_12"

      code {
        s3 {
          bucket     = aws_s3_bucket.agent_artifacts.id
          prefix     = aws_s3_object.new_agent_code[each.key].key
          version_id = aws_s3_object.new_agent_code[each.key].version_id
        }
      }
    }
  }

  environment_variables = merge(
    {
      AWS_REGION                  = var.aws_region
      AGENT_INFERENCE_PROFILE_ARN = var.new_agent_inference_profile_arns[each.key]
      INCIDENT_MEMORY_ID          = aws_bedrockagentcore_memory.incident.id
    },
    each.value.needs_gateway ? { TOOL_GATEWAY_URL = var.tool_gateway_url } : {},
    each.value.needs_kb ? { RUNBOOK_KNOWLEDGE_BASE_ID = var.runbook_kb_id } : {},
    each.value.needs_invoke_specialists ? {
      TRIAGE_AGENT_RUNTIME_ARN  = aws_bedrockagentcore_agent_runtime.triage.agent_runtime_arn
      RUNBOOK_AGENT_RUNTIME_ARN = aws_bedrockagentcore_agent_runtime.new_agent["runbook"].agent_runtime_arn
      COST_AGENT_RUNTIME_ARN    = aws_bedrockagentcore_agent_runtime.new_agent["cost_optimizer"].agent_runtime_arn
    } : {}
  )

  # Same PUBLIC / HTTP choice triage made, for the same reason: none of the
  # three new agents talks to anything inside a VPC either. The
  # supervisor's only outbound calls are Bedrock and InvokeAgentRuntime;
  # runbook and cost add Gateway and, for runbook, the Knowledge Base's
  # Retrieve API, all public AWS service endpoints over IAM-authenticated
  # HTTPS.
  network_configuration {
    network_mode = "PUBLIC"
  }

  protocol_configuration {
    server_protocol = "HTTP"
  }

  tags = merge(var.tags, { Agent = each.key })
}

# ---------------------------------------------------------------------------
# EventBridge Scheduler: the cost agent's daily trigger
# ---------------------------------------------------------------------------
# Universal target, not a Lambda shim: arn:aws:scheduler:::aws-sdk:{service}:
# {apiAction} reaches bedrock-agentcore's InvokeAgentRuntime directly, no
# intermediate compute needed. Confirmed against a live, deployed example
# (github.com/deeheber/job-search-agent, cdk/lib/job-search-agent-stack.ts),
# not assumed from EventBridge Scheduler's own "270+ services, 6000+
# actions" universal-target claim alone: that example's Universal target
# uses service = "bedrockagentcore", action = "invokeAgentRuntime", and
# Input keys AgentRuntimeArn / Payload in that exact PascalCase, which the
# target.input below mirrors. invokeAgentRuntime is not on EventBridge
# Scheduler's blocked-action list (read-only prefixes, plus a specific
# carve-out for Bedrock's own invokeModel); it is a mutating call from
# Scheduler's point of view even though it happens to be read-mostly here.
data "aws_iam_policy_document" "cost_scheduler_trust" {
  statement {
    sid     = "AssumeByEventBridgeScheduler"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }

    # Confused-deputy protection, same two-condition shape as the runtime
    # trust policies above, except SourceArn here must name the schedule
    # GROUP, not the schedule itself: AWS's guidance for
    # scheduler.amazonaws.com trust policies is explicit that SourceArn
    # should not be scoped to one schedule or a schedule-name prefix, only
    # to the group ARN. No aws_scheduler_schedule_group resource exists in
    # this module, so this names the account's implicit "default" group.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = ["arn:aws:scheduler:${var.aws_region}:${data.aws_caller_identity.current.account_id}:schedule-group/default"]
    }
  }
}

resource "aws_iam_role" "cost_scheduler" {
  name               = "${var.platform_name}-cost-agent-scheduler"
  assume_role_policy = data.aws_iam_policy_document.cost_scheduler_trust.json

  tags = var.tags
}

# Scoped to the one runtime ARN this schedule ever invokes, the same
# exact-ARN pattern (no trailing wildcard) InvokeSpecialistRuntimes above
# uses for the identical action, not a wildcard across every runtime this
# account might ever host.
data "aws_iam_policy_document" "cost_scheduler_permissions" {
  statement {
    sid       = "InvokeCostAgentRuntime"
    effect    = "Allow"
    actions   = ["bedrock-agentcore:InvokeAgentRuntime"]
    resources = [aws_bedrockagentcore_agent_runtime.new_agent["cost_optimizer"].agent_runtime_arn]
  }
}

resource "aws_iam_role_policy" "cost_scheduler_permissions" {
  name   = "cost-agent-scheduler-permissions"
  role   = aws_iam_role.cost_scheduler.id
  policy = data.aws_iam_policy_document.cost_scheduler_permissions.json
}

# cron(0 6 * * ? *): every day at 06:00 UTC. EventBridge cron fields are
# minute hour day-of-month month day-of-week year; day-of-month and
# day-of-week cannot both be "*", exactly one of the two must be "?".
# aws_scheduler_schedule has no tags argument (checked against the
# provider's own schema, not assumed from the tags = var.tags pattern
# everywhere else in this file), so none is set here.
resource "aws_scheduler_schedule" "cost_agent_daily" {
  name                = "${var.platform_name}-cost-agent-daily"
  description         = "Daily trigger for the cost agent's Cost Explorer sweep across configured spoke accounts."
  schedule_expression = "cron(0 6 * * ? *)"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = "arn:aws:scheduler:::aws-sdk:bedrockagentcore:invokeAgentRuntime"
    role_arn = aws_iam_role.cost_scheduler.arn

    # Payload matches agent.py's own entrypoint contract: "prompt" plus a
    # "session_id" minted fresh per run. <aws.scheduler.execution-id> is an
    # EventBridge Scheduler context attribute, substituted per invocation
    # attempt before delivery; a plain static string here could not satisfy
    # "fresh per scheduled run" on its own.
    input = jsonencode({
      AgentRuntimeArn = aws_bedrockagentcore_agent_runtime.new_agent["cost_optimizer"].agent_runtime_arn
      Payload = jsonencode({
        prompt     = "Run today's scheduled daily cost sweep."
        session_id = "cost-agent-daily-<aws.scheduler.execution-id>"
      })
    })
  }
}
