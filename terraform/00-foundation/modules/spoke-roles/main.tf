# Spoke roles: ops-readonly and ops-mutate. Applied once per spoke account,
# see the comment on the module block in ../../main.tf for the multi-account
# rollout pattern. Both roles trust only specific IAM role ARNs in the
# ops-tooling account, never the account root, and both require the shared
# external ID on every AssumeRole call.

terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.47.0, < 7.0.0"
    }
  }
}

locals {
  role_tags = merge(var.tags, {
    SpokeAccountId      = var.spoke_account_id
    OpsToolingAccountId = var.ops_tooling_account_id
  })
}

# ---------------------------------------------------------------------------
# ops-readonly
# ---------------------------------------------------------------------------
# Assumable by every read tool Lambda in ops-tooling: cloudwatch-read,
# logs-read, cost-read. Built from AWS read-only managed policies, plus an
# explicit deny layered on top as defense in depth. The deny holds even if a
# future version of an attached managed policy quietly adds a mutating
# action, which is a documented way AWS managed policies have changed scope
# over time.
data "aws_iam_policy_document" "ops_readonly_trust" {
  statement {
    sid     = "AssumeFromOpsToolingReadTools"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = var.ops_readonly_assumer_role_arns
    }

    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = [var.external_id]
    }
  }
}

resource "aws_iam_role" "ops_readonly" {
  name                 = "ops-readonly"
  assume_role_policy   = data.aws_iam_policy_document.ops_readonly_trust.json
  max_session_duration = 3600

  tags = local.role_tags
}

# CloudWatchReadOnlyAccess covers both CloudWatch metrics and CloudWatch
# Logs reads (cloudwatch:Get*/Describe*/List*, logs:Get*/List*/StartQuery/
# FilterLogEvents), which is why cloudwatch-read and logs-read share one
# managed policy instead of two.
resource "aws_iam_role_policy_attachment" "ops_readonly_cloudwatch" {
  role       = aws_iam_role.ops_readonly.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchReadOnlyAccess"
}

# AWSBillingReadOnlyAccess covers Cost Explorer reads (ce:GetCostAndUsage,
# ce:GetDimensionValues, and related) for the cost-read tool.
resource "aws_iam_role_policy_attachment" "ops_readonly_billing" {
  role       = aws_iam_role.ops_readonly.name
  policy_arn = "arn:aws:iam::aws:policy/AWSBillingReadOnlyAccess"
}

# Explicit deny, independent of whatever the two managed policies above
# grant today. Denies win over allows in IAM's evaluation regardless of
# which policy, managed, inline, or a later policy version, produced the
# allow.
data "aws_iam_policy_document" "ops_readonly_explicit_deny" {
  statement {
    sid    = "DenyMutatingActionsRegardlessOfManagedPolicyDrift"
    effect = "Deny"
    actions = [
      "iam:*",
      "kms:Decrypt",
      "kms:GenerateDataKey*",
      "kms:ScheduleKeyDeletion",
      "ssm:SendCommand",
      "ssm:StartAutomationExecution",
      "ssm:StartSession",
      "ssm:TerminateSession",
      "ec2:RunInstances",
      "ec2:StopInstances",
      "ec2:TerminateInstances",
      "ec2:RebootInstances",
      "rds:DeleteDBInstance",
      "rds:StopDBInstance",
      "rds:RebootDBInstance",
      "s3:DeleteObject*",
      "s3:PutObject*",
      "s3:PutBucketPolicy",
      "logs:DeleteLogGroup",
      "logs:DeleteLogStream",
      "cloudwatch:DeleteAlarms",
      "cloudwatch:SetAlarmState",
      "dynamodb:DeleteTable",
      "dynamodb:DeleteItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "ops_readonly_explicit_deny" {
  name   = "explicit-deny-mutations"
  role   = aws_iam_role.ops_readonly.id
  policy = data.aws_iam_policy_document.ops_readonly_explicit_deny.json
}

# ---------------------------------------------------------------------------
# ops-mutate
# ---------------------------------------------------------------------------
# Assumable only by the single post-approval executor Lambda in ops-tooling,
# and only after a human has approved the proposed action in Slack. That
# approval happens upstream, in the Step Functions waitForTaskToken state;
# this role has no way to enforce it directly, so the trust policy narrows
# WHO can even try to assume it, and the permission policy narrows WHAT they
# can do once assumed.
data "aws_iam_policy_document" "ops_mutate_trust" {
  statement {
    sid     = "AssumeFromPostApprovalExecutorOnly"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = [var.ops_mutate_assumer_role_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = [var.external_id]
    }
  }
}

resource "aws_iam_role" "ops_mutate" {
  name               = "ops-mutate"
  assume_role_policy = data.aws_iam_policy_document.ops_mutate_trust.json
  # 3600 is IAM's own floor for max_session_duration, not a value chosen for
  # convenience: the post-approval executor's actual credential lifetime
  # should still be minimized in code (request the shortest STS session the
  # SDK allows on top of this ceiling), this field only bounds the ceiling.
  max_session_duration = 3600

  tags = local.role_tags
}

# Scoped to the exact SSM Automation documents this platform is allowed to
# run. StartAutomationExecution's resource-level permission targets the
# document's own ARN (arn:aws:ssm:region:account:document/name), the same
# resource type SSM uses for the document, not a wildcard "any automation"
# grant.
#
# GetAutomationExecution, DescribeAutomationExecutions, and
# StopAutomationExecution operate on an execution ID that does not exist
# until StartAutomationExecution returns one, so they cannot be pre-scoped
# to a specific execution ARN at plan time. They are left on Resource "*"
# here; the meaningful boundary for this role is which documents it can
# start, not which of its own executions it can later inspect or stop.
data "aws_iam_policy_document" "ops_mutate_permissions" {
  statement {
    sid       = "StartOnlyAllowlistedRunbooks"
    effect    = "Allow"
    actions   = ["ssm:StartAutomationExecution"]
    resources = var.allowed_ssm_automation_document_arns
  }

  statement {
    sid    = "InspectAndStopOwnExecutions"
    effect = "Allow"
    actions = [
      "ssm:GetAutomationExecution",
      "ssm:DescribeAutomationExecutions",
      "ssm:StopAutomationExecution",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "ops_mutate_permissions" {
  name   = "allowlisted-runbooks-only"
  role   = aws_iam_role.ops_mutate.id
  policy = data.aws_iam_policy_document.ops_mutate_permissions.json
}

# No managed-policy attachment on ops-mutate, on purpose. Every permission
# it has is enumerated above; an AWS-side managed policy update can never
# silently widen what this role can do. That is the opposite trade-off from
# ops-readonly, where broad read-only managed policies are an acceptable
# convenience because the explicit deny bounds the downside.
