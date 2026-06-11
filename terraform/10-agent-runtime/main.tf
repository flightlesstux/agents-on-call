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
