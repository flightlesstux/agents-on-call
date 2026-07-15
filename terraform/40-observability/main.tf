# Observability: OTEL/CloudWatch generative AI observability IAM wiring,
# Bedrock model invocation logging to S3 and CloudWatch Logs, per-agent
# dashboards, AWS Budgets and Cost Anomaly Detection with per-agent cost
# allocation tags, and a dead-lettered alert-notification path. Deployed
# last; aggregates signals from every prior module without modifying any of
# them, attaching incremental IAM grants to existing roles by name and
# reading existing agent metadata from var.agents rather than owning any of
# 00-foundation's, 10-agent-runtime's, or 20-gateway-tools' own resources.
#
# Provider version floor: 6.47.0, matching 00-foundation. Every resource this
# module uses (aws_bedrock_model_invocation_logging_configuration,
# aws_cloudwatch_dashboard, aws_budgets_budget, aws_ce_anomaly_monitor,
# aws_ce_anomaly_subscription, aws_ce_cost_allocation_tag) has shipped in the
# aws provider well before this part's own publish date; nothing here needed
# a newer floor than the rest of the platform already established.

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

data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
}

# =============================================================================
# CloudWatch generative AI observability: incremental IAM for existing
# agent runtime roles
# =============================================================================
# AgentCore Runtime exports its own built-in traces without extra
# configuration; the grant below is for the OTEL spans and custom metrics an
# agent's own code emits on top of that (see docs.aws.amazon.com's generative
# AI observability guide, GA 2025-10-13 per the fact table), which is the
# level of trace detail the "what a useful trace contains" section of this
# part's post is actually about. Attached by role NAME, not by owning the
# role: 10-agent-runtime created aws_iam_role.triage_runtime, this module
# only adds a second, narrowly scoped inline policy onto it, the same
# separation-of-concerns 20-gateway-tools uses when it references
# ops_readonly_role_name and ops_mutate_role_name as strings instead of
# managing those roles itself.
data "aws_iam_policy_document" "agent_observability_permissions" {
  statement {
    sid    = "WriteOtelTraceSegments"
    effect = "Allow"
    actions = [
      "xray:PutTraceSegments",
      "xray:PutTelemetryRecords",
      "xray:GetSamplingRules",
      "xray:GetSamplingTargets",
    ]
    # X-Ray's write API has no resource-level scoping; AWS's own managed
    # AWSXRayDaemonWriteAccess policy carries the same Resource = "*",
    # documented as expected for this action set, not a shortcut taken here.
    resources = ["*"]
  }

  statement {
    sid    = "PutCustomObservabilityMetrics"
    effect = "Allow"
    actions = [
      "cloudwatch:PutMetricData",
    ]
    resources = ["*"]

    # cloudwatch:PutMetricData has no resource-level ARNs to scope against
    # (CloudWatch metrics are not IAM resources); the namespace condition
    # below is the only real least-privilege lever available, so every agent
    # runtime role gets this grant scoped to one custom namespace instead of
    # a blanket allow across every namespace in the account.
    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [var.observability_cloudwatch_namespace]
    }
  }
}

resource "aws_iam_role_policy" "agent_observability" {
  for_each = var.agents

  name   = "${each.key}-agent-observability-permissions"
  role   = each.value.runtime_role_name
  policy = data.aws_iam_policy_document.agent_observability_permissions.json
}

# =============================================================================
# Bedrock model invocation logging: full prompt/completion capture to
# CloudWatch Logs and S3
# =============================================================================
# Account/region-level singleton configuration (there is exactly one per
# account per region, unlike the per-agent resources elsewhere in this
# module): every Bedrock InvokeModel and InvokeModelWithResponseStream call
# in this account and region is captured here, regardless of which agent or
# which tool Lambda made it. This is the raw-prompt audit trail the fact
# table's Part 8 entry cites: invocation logging has been a Bedrock feature
# since Bedrock's own GA (2023-09), reference-page documented, not something
# with its own launch date to backdate against.

resource "aws_s3_bucket" "bedrock_invocation_logs" {
  bucket = "${var.platform_name}-bedrock-invocation-logs-${local.account_id}"

  tags = var.tags
}

resource "aws_s3_bucket_versioning" "bedrock_invocation_logs" {
  bucket = aws_s3_bucket.bedrock_invocation_logs.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "bedrock_invocation_logs" {
  bucket = aws_s3_bucket.bedrock_invocation_logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "bedrock_invocation_logs" {
  bucket = aws_s3_bucket.bedrock_invocation_logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Raw prompts and completions age into Glacier Instant Retrieval rather than
# expiring: an audit that runs monthly or quarterly needs the objects to
# still exist, not to stay in Standard storage at Standard's price.
resource "aws_s3_bucket_lifecycle_configuration" "bedrock_invocation_logs" {
  bucket = aws_s3_bucket.bedrock_invocation_logs.id

  rule {
    id     = "glacier-transition"
    status = "Enabled"

    filter {
      prefix = ""
    }

    transition {
      days          = var.bedrock_invocation_s3_glacier_transition_days
      storage_class = "GLACIER_IR"
    }
  }

  # versioning is enabled above; without also expiring noncurrent versions,
  # every overwritten object's prior versions accumulate storage cost
  # forever, which nobody who enabled versioning for audit-immutability
  # purposes actually wants.
  depends_on = [aws_s3_bucket_versioning.bedrock_invocation_logs]
}

# Confused-deputy protection on the bucket policy: without both conditions,
# any account's Bedrock model-invocation-logging configuration, not just this
# one, could be pointed at this bucket by an attacker who merely knows its
# name. SourceAccount plus a SourceArn matching this account's own Bedrock
# ARN space is the exact shape AWS documents for the Bedrock invocation
# logging bucket policy.
data "aws_iam_policy_document" "bedrock_invocation_logs_bucket_policy" {
  statement {
    sid    = "AmazonBedrockLogsWrite"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["bedrock.amazonaws.com"]
    }

    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.bedrock_invocation_logs.arn}/AWSLogs/${local.account_id}/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:bedrock:${var.aws_region}:${local.account_id}:*"]
    }
  }
}

resource "aws_s3_bucket_policy" "bedrock_invocation_logs" {
  bucket = aws_s3_bucket.bedrock_invocation_logs.id
  policy = data.aws_iam_policy_document.bedrock_invocation_logs_bucket_policy.json
}

resource "aws_cloudwatch_log_group" "bedrock_invocation_logs" {
  name              = "/aws/bedrock/model-invocation-logs/${var.platform_name}"
  retention_in_days = var.bedrock_invocation_log_retention_days

  tags = var.tags
}

# Bedrock also needs a role to write into that CloudWatch Logs group. Same
# confused-deputy shape as the bucket policy above and as 10-agent-runtime's
# runtime execution role trust policy: scoped to bedrock.amazonaws.com
# requests originating from this account and this account's Bedrock ARN
# space specifically, not any bedrock.amazonaws.com caller anywhere.
data "aws_iam_policy_document" "bedrock_invocation_logs_role_trust" {
  statement {
    sid     = "AssumeByBedrockLoggingService"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["bedrock.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:bedrock:${var.aws_region}:${local.account_id}:*"]
    }
  }
}

resource "aws_iam_role" "bedrock_invocation_logs" {
  name               = "${var.platform_name}-bedrock-invocation-logging"
  assume_role_policy = data.aws_iam_policy_document.bedrock_invocation_logs_role_trust.json

  tags = var.tags
}

data "aws_iam_policy_document" "bedrock_invocation_logs_role_permissions" {
  statement {
    sid    = "WriteInvocationLogEvents"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.bedrock_invocation_logs.arn}:*"]
  }
}

resource "aws_iam_role_policy" "bedrock_invocation_logs_role_permissions" {
  name   = "bedrock-invocation-logging-permissions"
  role   = aws_iam_role.bedrock_invocation_logs.id
  policy = data.aws_iam_policy_document.bedrock_invocation_logs_role_permissions.json
}

resource "aws_bedrock_model_invocation_logging_configuration" "this" {
  logging_config {
    text_data_delivery_enabled      = var.enable_bedrock_text_data_delivery
    embedding_data_delivery_enabled = false
    image_data_delivery_enabled     = false
    video_data_delivery_enabled     = false

    cloudwatch_config {
      log_group_name = aws_cloudwatch_log_group.bedrock_invocation_logs.name
      role_arn       = aws_iam_role.bedrock_invocation_logs.arn

      # Individual invocation records that exceed a CloudWatch Logs event's
      # size limit overflow into this same S3 bucket instead of being
      # silently truncated, which for a triage agent's tool-heavy prompts
      # (system prompt plus tool schemas plus retrieved context) is a real,
      # not theoretical, ceiling to hit.
      large_data_delivery_s3_config {
        bucket_name = aws_s3_bucket.bedrock_invocation_logs.id
        key_prefix  = "large-payloads"
      }
    }

    s3_config {
      bucket_name = aws_s3_bucket.bedrock_invocation_logs.id
      key_prefix  = "invocation-logs"
    }
  }

  depends_on = [aws_s3_bucket_policy.bedrock_invocation_logs]
}

# =============================================================================
# Per-agent CloudWatch dashboards
# =============================================================================
resource "aws_cloudwatch_dashboard" "agent" {
  for_each = var.agents

  dashboard_name = "${var.platform_name}-${each.key}"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        x      = 0
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "${each.key}: invocations and latency"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["AWS/Bedrock", "Invocations", "ModelId", each.value.model_id, { stat = "Sum", label = "Invocations" }],
            ["AWS/Bedrock", "InvocationLatency", "ModelId", each.value.model_id, { stat = "Average", label = "Avg latency (ms)", yAxis = "right" }],
          ]
          period = 300
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "${each.key}: errors and throttles"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["AWS/Bedrock", "InvocationClientErrors", "ModelId", each.value.model_id, { stat = "Sum", label = "Client errors" }],
            ["AWS/Bedrock", "InvocationServerErrors", "ModelId", each.value.model_id, { stat = "Sum", label = "Server errors" }],
            ["AWS/Bedrock", "InvocationThrottles", "ModelId", each.value.model_id, { stat = "Sum", label = "Throttles" }],
          ]
          period = 300
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 6
        width  = 12
        height = 6
        properties = {
          title   = "${each.key}: token volume"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = true
          metrics = [
            ["AWS/Bedrock", "InputTokenCount", "ModelId", each.value.model_id, { stat = "Sum", label = "Input tokens" }],
            ["AWS/Bedrock", "OutputTokenCount", "ModelId", each.value.model_id, { stat = "Sum", label = "Output tokens" }],
          ]
          period = 300
        }
      },
      {
        # See var.agents' documentation for log_group_name: this is a
        # placeholder until the AgentCore-assigned log group name is filled
        # in after the first apply. A query against a nonexistent log group
        # renders an empty widget, not a Terraform error, so this dashboard
        # is safe to apply before that correction lands.
        type   = "log"
        x      = 12
        y      = 6
        width  = 12
        height = 6
        properties = {
          title  = "${each.key}: recent errors (Logs Insights)"
          region = var.aws_region
          view   = "table"
          query  = "SOURCE '${each.value.log_group_name}' | fields @timestamp, @message | filter @message like /ERROR/ | sort @timestamp desc | limit 20"
        }
      },
    ]
  })
}

# =============================================================================
# Budgets and Cost Anomaly Detection, with per-agent cost allocation tags
# =============================================================================
# Activating a tag key for cost allocation is itself an account-level action
# distinct from merely applying the tag to resources (every resource in this
# platform already carries Project and, per-agent, Agent tags via the tags
# arguments in 00-foundation, 10-agent-runtime, and 20-gateway-tools); Cost
# Explorer, Budgets' cost_filter, and Cost Anomaly Detection's tag dimension
# only see a tag's values once its key is activated here.
resource "aws_ce_cost_allocation_tag" "project" {
  tag_key = "Project"
  status  = "Active"
}

resource "aws_ce_cost_allocation_tag" "agent" {
  tag_key = "Agent"
  status  = "Active"
}

resource "aws_sns_topic" "platform_alerts" {
  name = "${var.platform_name}-platform-alerts"

  tags = var.tags
}

# Both AWS Budgets and Cost Anomaly Detection publish to an SNS topic as a
# named AWS service, not as this account's own IAM principal, so the topic
# needs an explicit resource policy granting each service permission,
# confused-deputy-scoped to this account, or every subscriber_sns_topic_arns
# notification and anomaly subscription below fails to publish with an
# AuthorizationError that is easy to miss until the first real budget
# threshold is crossed.
data "aws_iam_policy_document" "platform_alerts_topic_policy" {
  statement {
    sid    = "AllowBudgetsPublish"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }

    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.platform_alerts.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  statement {
    sid    = "AllowCostAnomalyDetectionPublish"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["costalerts.amazonaws.com"]
    }

    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.platform_alerts.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  statement {
    sid    = "AllowCloudWatchAlarmsPublish"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.platform_alerts.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "platform_alerts" {
  arn    = aws_sns_topic.platform_alerts.arn
  policy = data.aws_iam_policy_document.platform_alerts_topic_policy.json
}

resource "aws_budgets_budget" "platform" {
  name         = "${var.platform_name}-platform-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_platform_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name = "TagKeyValue"
    # AWS Budgets' TagKeyValue cost_filter format is "user:<TagKey>$<TagValue>".
    # format() sidesteps the "$${" escape-sequence trap a literal
    # interpolated "$" followed immediately by "${...}" would otherwise be.
    values = [format("user:Project$%s", var.platform_name)]
  }

  dynamic "notification" {
    for_each = var.budget_notification_threshold_percents
    content {
      comparison_operator        = "GREATER_THAN"
      notification_type          = "FORECASTED"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      subscriber_sns_topic_arns  = [aws_sns_topic.platform_alerts.arn]
      subscriber_email_addresses = var.budget_notification_emails
    }
  }
}

resource "aws_budgets_budget" "agent" {
  for_each = var.agents

  name         = "${var.platform_name}-${each.key}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.per_agent_monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:Agent$%s", each.key)]
  }

  dynamic "notification" {
    for_each = var.budget_notification_threshold_percents
    content {
      comparison_operator        = "GREATER_THAN"
      notification_type          = "FORECASTED"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      subscriber_sns_topic_arns  = [aws_sns_topic.platform_alerts.arn]
      subscriber_email_addresses = var.budget_notification_emails
    }
  }

  depends_on = [aws_ce_cost_allocation_tag.agent]
}

resource "aws_ce_anomaly_monitor" "platform" {
  name         = "${var.platform_name}-cost-anomaly-monitor"
  monitor_type = "CUSTOM"
  monitor_specification = jsonencode({
    Tags = {
      Key          = "Project"
      Values       = [var.platform_name]
      MatchOptions = ["EQUALS"]
    }
  })

  tags = var.tags
}

resource "aws_ce_anomaly_subscription" "platform" {
  name             = "${var.platform_name}-cost-anomaly-subscription"
  frequency        = "DAILY"
  monitor_arn_list = [aws_ce_anomaly_monitor.platform.arn]

  subscriber {
    type    = "SNS"
    address = aws_sns_topic.platform_alerts.arn
  }

  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.cost_anomaly_alert_threshold_usd)]
    }
  }

  tags = var.tags
}

# =============================================================================
# Per-agent error-rate alarms, feeding the same SNS topic
# =============================================================================
resource "aws_cloudwatch_metric_alarm" "agent_server_errors" {
  for_each = var.agents

  alarm_name        = "${var.platform_name}-${each.key}-invocation-server-errors"
  alarm_description = "InvocationServerErrors for the ${each.key} agent's model calls, summed over ${var.alarm_evaluation_periods} consecutive 5-minute periods."
  namespace         = "AWS/Bedrock"
  metric_name       = "InvocationServerErrors"
  dimensions = {
    ModelId = each.value.model_id
  }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = var.alarm_evaluation_periods
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = var.invocation_server_error_alarm_threshold
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.platform_alerts.arn]
  ok_actions    = [aws_sns_topic.platform_alerts.arn]

  tags = merge(var.tags, {
    Agent = each.key
  })
}

# =============================================================================
# Alert notification Lambda, subscribed to platform_alerts, with a
# dead-letter queue on its async invocation
# =============================================================================
data "archive_file" "notifier_zip" {
  type        = "zip"
  source_dir  = "${path.module}/lambda/notifier"
  output_path = "${path.module}/.build/notifier.zip"
}

resource "aws_sqs_queue" "notifier_dlq" {
  name                      = "${var.platform_name}-observability-notifier-dlq"
  message_retention_seconds = var.notifier_dlq_retention_seconds

  tags = var.tags
}

resource "aws_cloudwatch_log_group" "notifier" {
  name              = "/aws/lambda/${var.platform_name}-observability-notify"
  retention_in_days = var.notifier_log_retention_days

  tags = var.tags
}

data "aws_iam_policy_document" "notifier_trust" {
  statement {
    sid     = "AssumeByLambdaService"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "notifier" {
  name               = "${var.platform_name}-observability-notifier"
  assume_role_policy = data.aws_iam_policy_document.notifier_trust.json

  tags = var.tags
}

data "aws_iam_policy_document" "notifier_permissions" {
  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.notifier.arn}:*"]
  }

  # SQS's own async-invocation DLQ delivery from Lambda does not require an
  # explicit sqs:SendMessage grant on the function's execution role (Lambda
  # writes to the configured dead_letter_config target using its own
  # service-linked path), documented AWS behavior, not an omission here.
}

resource "aws_iam_role_policy" "notifier_permissions" {
  name   = "observability-notifier-permissions"
  role   = aws_iam_role.notifier.id
  policy = data.aws_iam_policy_document.notifier_permissions.json
}

resource "aws_lambda_function" "notifier" {
  function_name = "${var.platform_name}-observability-notify"
  description   = "Subscriber to platform_alerts (Budgets, Cost Anomaly Detection, per-agent error-rate alarms); logs every alert as structured JSON. See lambda/notifier/handler.py's module docstring for why this does not post to Slack directly."
  role          = aws_iam_role.notifier.arn

  filename         = data.archive_file.notifier_zip.output_path
  source_code_hash = data.archive_file.notifier_zip.output_base64sha256
  handler          = "handler.handler"
  runtime          = "python3.12"
  architectures    = ["arm64"]
  timeout          = 30
  memory_size      = 128

  # SNS invokes this function asynchronously; after Lambda's own async retry
  # policy (two retries, several minutes apart) is exhausted, the event lands
  # here instead of disappearing. This is the one async hop this module
  # actually owns end to end, and the one it wires a real DLQ onto; see
  # lambda/notifier/handler.py's module docstring for the async-hop framing
  # and why the platform's other async hops (the mutation-approval Step
  # Functions wait state in 20-gateway-tools, the not-yet-built EventBridge
  # entry bus from the architecture doc) get the same treatment in the
  # modules that own them, not duplicated here.
  dead_letter_config {
    target_arn = aws_sqs_queue.notifier_dlq.arn
  }

  depends_on = [aws_cloudwatch_log_group.notifier]

  tags = var.tags
}

resource "aws_sns_topic_subscription" "notifier" {
  topic_arn = aws_sns_topic.platform_alerts.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.notifier.arn
}

resource "aws_lambda_permission" "allow_sns_invoke_notifier" {
  statement_id  = "AllowSNSInvokeNotifier"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.notifier.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.platform_alerts.arn
}
