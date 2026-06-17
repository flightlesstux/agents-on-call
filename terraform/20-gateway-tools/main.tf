# Gateway and Tools: AgentCore Gateway exposing four least-privilege Lambdas as MCP
# tools, plus the mutation approval pipeline behind the one tool that can mutate
# anything. Deploys after 00-foundation and 10-agent-runtime; consumes the former's
# ops-readonly/ops-mutate role names and spoke account list as inputs, and produces
# the ops_readonly_assumer_role_arns / ops_mutate_assumer_role_arn values 00-foundation
# expects back once the whole platform is wired end to end (see outputs.tf).
#
# Provider version floor: 6.50.0, not 00-foundation's 6.47.0. policy_engine_configuration
# on aws_bedrockagentcore_gateway (the Cedar write-path block used below, optionally)
# shipped in 6.50.0 (2026-06-10, see the fact table's Part 4 entry), eight days before
# this part's own publish date and safe under the backdating rule from Part 3 onward.

terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.50.0, < 7.0.0"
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

locals {
  ops_readonly_role_arns = [
    for account_id in var.spoke_account_ids :
    "arn:aws:iam::${account_id}:role/${var.ops_readonly_role_name}"
  ]
  ops_mutate_role_arns = [
    for account_id in var.spoke_account_ids :
    "arn:aws:iam::${account_id}:role/${var.ops_mutate_role_name}"
  ]
  lambda_log_arn = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/*"
}

# =============================================================================
# Tool Lambdas: cloudwatch-read, logs-read, cost-read (read-only, assume
# ops-readonly), ssm-execute (the only mutating tool, assumes nothing)
# =============================================================================
# Each read tool gets its own zip (its handler plus the shared _sts.py helper) and
# its own execution role. Sharing one role across the three would work today, since
# they trust and grant identically, but a role per Lambda keeps a future divergence
# (say, cost-read someday also needing ce:GetCostForecast that the other two should
# never have) a one-role change instead of a shared-role audit.

data "archive_file" "cloudwatch_read_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/cloudwatch-read.zip"

  source {
    content  = file("${var.code_source_dir}/cloudwatch_read.py")
    filename = "cloudwatch_read.py"
  }
  source {
    content  = file("${var.code_source_dir}/_sts.py")
    filename = "_sts.py"
  }
}

data "archive_file" "logs_read_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/logs-read.zip"

  source {
    content  = file("${var.code_source_dir}/logs_read.py")
    filename = "logs_read.py"
  }
  source {
    content  = file("${var.code_source_dir}/_sts.py")
    filename = "_sts.py"
  }
}

data "archive_file" "cost_read_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/cost-read.zip"

  source {
    content  = file("${var.code_source_dir}/cost_read.py")
    filename = "cost_read.py"
  }
  source {
    content  = file("${var.code_source_dir}/_sts.py")
    filename = "_sts.py"
  }
}

data "archive_file" "ssm_execute_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/ssm-execute.zip"

  source {
    content  = file("${var.code_source_dir}/ssm_execute.py")
    filename = "ssm_execute.py"
  }
}

# ---------------------------------------------------------------------------
# cloudwatch-read
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "cloudwatch_read_trust" {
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

resource "aws_iam_role" "cloudwatch_read" {
  name               = "${var.platform_name}-cloudwatch-read"
  assume_role_policy = data.aws_iam_policy_document.cloudwatch_read_trust.json
  tags               = var.tags
}

data "aws_iam_policy_document" "cloudwatch_read_permissions" {
  statement {
    sid       = "AssumeOpsReadonlyInSpokes"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = local.ops_readonly_role_arns
  }

  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = [local.lambda_log_arn]
  }
}

resource "aws_iam_role_policy" "cloudwatch_read_permissions" {
  name   = "cloudwatch-read-permissions"
  role   = aws_iam_role.cloudwatch_read.id
  policy = data.aws_iam_policy_document.cloudwatch_read_permissions.json
}

resource "aws_lambda_function" "cloudwatch_read" {
  function_name    = "${var.platform_name}-cloudwatch-read"
  description      = "AgentCore Gateway MCP tool: reads a CloudWatch metric from a spoke account via ops-readonly. Read-only."
  role             = aws_iam_role.cloudwatch_read.arn
  handler          = "cloudwatch_read.handler"
  runtime          = "python3.12"
  timeout          = 30
  memory_size      = 256
  filename         = data.archive_file.cloudwatch_read_zip.output_path
  source_code_hash = data.archive_file.cloudwatch_read_zip.output_base64sha256

  environment {
    variables = {
      AWS_REGION             = var.aws_region
      OPS_READONLY_ROLE_NAME = var.ops_readonly_role_name
      SPOKE_EXTERNAL_ID      = var.spoke_external_id
    }
  }

  tags = merge(var.tags, { Tool = "cloudwatch-read" })
}

# ---------------------------------------------------------------------------
# logs-read
# ---------------------------------------------------------------------------
resource "aws_iam_role" "logs_read" {
  name               = "${var.platform_name}-logs-read"
  assume_role_policy = data.aws_iam_policy_document.cloudwatch_read_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "logs_read_permissions" {
  name   = "logs-read-permissions"
  role   = aws_iam_role.logs_read.id
  policy = data.aws_iam_policy_document.cloudwatch_read_permissions.json
}

resource "aws_lambda_function" "logs_read" {
  function_name    = "${var.platform_name}-logs-read"
  description      = "AgentCore Gateway MCP tool: runs a CloudWatch Logs Insights query in a spoke account via ops-readonly. Read-only."
  role             = aws_iam_role.logs_read.arn
  handler          = "logs_read.handler"
  runtime          = "python3.12"
  timeout          = 30
  memory_size      = 256
  filename         = data.archive_file.logs_read_zip.output_path
  source_code_hash = data.archive_file.logs_read_zip.output_base64sha256

  environment {
    variables = {
      AWS_REGION             = var.aws_region
      OPS_READONLY_ROLE_NAME = var.ops_readonly_role_name
      SPOKE_EXTERNAL_ID      = var.spoke_external_id
    }
  }

  tags = merge(var.tags, { Tool = "logs-read" })
}

# ---------------------------------------------------------------------------
# cost-read
# ---------------------------------------------------------------------------
resource "aws_iam_role" "cost_read" {
  name               = "${var.platform_name}-cost-read"
  assume_role_policy = data.aws_iam_policy_document.cloudwatch_read_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "cost_read_permissions" {
  name   = "cost-read-permissions"
  role   = aws_iam_role.cost_read.id
  policy = data.aws_iam_policy_document.cloudwatch_read_permissions.json
}

resource "aws_lambda_function" "cost_read" {
  function_name    = "${var.platform_name}-cost-read"
  description      = "AgentCore Gateway MCP tool: reads Cost Explorer usage for a spoke account via ops-readonly. Read-only."
  role             = aws_iam_role.cost_read.arn
  handler          = "cost_read.handler"
  runtime          = "python3.12"
  timeout          = 30
  memory_size      = 256
  filename         = data.archive_file.cost_read_zip.output_path
  source_code_hash = data.archive_file.cost_read_zip.output_base64sha256

  environment {
    variables = {
      AWS_REGION             = var.aws_region
      OPS_READONLY_ROLE_NAME = var.ops_readonly_role_name
      SPOKE_EXTERNAL_ID      = var.spoke_external_id
    }
  }

  tags = merge(var.tags, { Tool = "cost-read" })
}

# ---------------------------------------------------------------------------
# ssm-execute: the only mutating tool, and it still cannot reach a spoke
# ---------------------------------------------------------------------------
# No sts:AssumeRole permission anywhere in this role. states:StartExecution,
# scoped to exactly the one state machine below, is the entire permission set.
data "aws_iam_policy_document" "ssm_execute_permissions" {
  statement {
    sid       = "StartApprovalStateMachineOnly"
    effect    = "Allow"
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.mutation_approval.arn]
  }

  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = [local.lambda_log_arn]
  }
}

resource "aws_iam_role" "ssm_execute" {
  name               = "${var.platform_name}-ssm-execute"
  assume_role_policy = data.aws_iam_policy_document.cloudwatch_read_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "ssm_execute_permissions" {
  name   = "ssm-execute-permissions"
  role   = aws_iam_role.ssm_execute.id
  policy = data.aws_iam_policy_document.ssm_execute_permissions.json
}

resource "aws_lambda_function" "ssm_execute" {
  function_name    = "${var.platform_name}-ssm-execute"
  description      = "AgentCore Gateway MCP tool: proposes an SSM Automation run and starts the approval state machine. The only mutating tool; cannot reach a spoke directly."
  role             = aws_iam_role.ssm_execute.arn
  handler          = "ssm_execute.handler"
  runtime          = "python3.12"
  timeout          = 15
  memory_size      = 256
  filename         = data.archive_file.ssm_execute_zip.output_path
  source_code_hash = data.archive_file.ssm_execute_zip.output_base64sha256

  environment {
    variables = {
      AWS_REGION                 = var.aws_region
      APPROVAL_STATE_MACHINE_ARN = aws_sfn_state_machine.mutation_approval.arn
      ALLOWED_SSM_DOCUMENT_ARNS  = jsonencode(var.allowed_ssm_automation_document_arns)
    }
  }

  tags = merge(var.tags, { Tool = "ssm-execute" })
}

# =============================================================================
# Mutation approval pipeline: Step Functions waitForTaskToken, Slack posting,
# API Gateway callback, post-approval executor
# =============================================================================

# ---------------------------------------------------------------------------
# slack-post: the Task the wait state invokes
# ---------------------------------------------------------------------------
data "archive_file" "slack_post_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/slack-post.zip"

  source {
    content  = file("${var.code_source_dir}/slack_post.py")
    filename = "slack_post.py"
  }
}

data "aws_iam_policy_document" "slack_post_permissions" {
  statement {
    sid       = "ReadSlackWebhookSecret"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [var.slack_webhook_secret_arn]
  }

  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = [local.lambda_log_arn]
  }
}

resource "aws_iam_role" "slack_post" {
  name               = "${var.platform_name}-slack-post"
  assume_role_policy = data.aws_iam_policy_document.cloudwatch_read_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "slack_post_permissions" {
  name   = "slack-post-permissions"
  role   = aws_iam_role.slack_post.id
  policy = data.aws_iam_policy_document.slack_post_permissions.json
}

resource "aws_lambda_function" "slack_post" {
  function_name    = "${var.platform_name}-slack-post"
  description      = "Step Functions waitForTaskToken Task: posts the mutation proposal to Slack with approve/deny links carrying the task token."
  role             = aws_iam_role.slack_post.arn
  handler          = "slack_post.handler"
  runtime          = "python3.12"
  timeout          = 15
  memory_size      = 128
  filename         = data.archive_file.slack_post_zip.output_path
  source_code_hash = data.archive_file.slack_post_zip.output_base64sha256

  environment {
    variables = {
      AWS_REGION                 = var.aws_region
      SLACK_WEBHOOK_SECRET_ARN   = var.slack_webhook_secret_arn
      APPROVAL_CALLBACK_BASE_URL = aws_apigatewayv2_stage.approval_callback.invoke_url
    }
  }

  tags = merge(var.tags, { Component = "approval-gate" })
}

# ---------------------------------------------------------------------------
# approval-callback: API Gateway /succeed and /fail
# ---------------------------------------------------------------------------
data "archive_file" "approval_callback_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/approval-callback.zip"

  source {
    content  = file("${var.code_source_dir}/approval_callback.py")
    filename = "approval_callback.py"
  }
}

# states:SendTaskSuccess and states:SendTaskFailure address a specific paused
# execution by the opaque task token passed in the API call, not by an ARN IAM can
# scope a Resource statement to; AWS documents both actions as usable only with
# Resource "*" for this reason (the same shape ops-mutate's own
# InspectAndStopOwnExecutions statement in 00-foundation hits for a different pair
# of SSM APIs). The real boundary on this Lambda is that it can call these two APIs
# and nothing else, not which execution ARN it is scoped to.
data "aws_iam_policy_document" "approval_callback_permissions" {
  statement {
    sid    = "ResumeApprovalStateMachine"
    effect = "Allow"
    actions = [
      "states:SendTaskSuccess",
      "states:SendTaskFailure",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = [local.lambda_log_arn]
  }
}

resource "aws_iam_role" "approval_callback" {
  name               = "${var.platform_name}-approval-callback"
  assume_role_policy = data.aws_iam_policy_document.cloudwatch_read_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "approval_callback_permissions" {
  name   = "approval-callback-permissions"
  role   = aws_iam_role.approval_callback.id
  policy = data.aws_iam_policy_document.approval_callback_permissions.json
}

resource "aws_lambda_function" "approval_callback" {
  function_name    = "${var.platform_name}-approval-callback"
  description      = "API Gateway backing Lambda for /succeed and /fail: translates a human's Slack click into SendTaskSuccess or SendTaskFailure."
  role             = aws_iam_role.approval_callback.arn
  handler          = "approval_callback.handler"
  runtime          = "python3.12"
  timeout          = 15
  memory_size      = 128
  filename         = data.archive_file.approval_callback_zip.output_path
  source_code_hash = data.archive_file.approval_callback_zip.output_base64sha256

  environment {
    variables = {
      AWS_REGION = var.aws_region
    }
  }

  tags = merge(var.tags, { Component = "approval-gate" })
}

resource "aws_apigatewayv2_api" "approval_callback" {
  name          = "${var.platform_name}-approval-callback"
  description   = "Slack approve/deny callback endpoints for mutation proposals."
  protocol_type = "HTTP"
}

resource "aws_apigatewayv2_integration" "approval_callback" {
  api_id                 = aws_apigatewayv2_api.approval_callback.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.approval_callback.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "succeed" {
  api_id    = aws_apigatewayv2_api.approval_callback.id
  route_key = "GET /succeed"
  target    = "integrations/${aws_apigatewayv2_integration.approval_callback.id}"
}

resource "aws_apigatewayv2_route" "fail" {
  api_id    = aws_apigatewayv2_api.approval_callback.id
  route_key = "GET /fail"
  target    = "integrations/${aws_apigatewayv2_integration.approval_callback.id}"
}

resource "aws_apigatewayv2_stage" "approval_callback" {
  api_id      = aws_apigatewayv2_api.approval_callback.id
  name        = "$default"
  auto_deploy = true

  tags = var.tags
}

resource "aws_lambda_permission" "approval_callback_invoke" {
  statement_id  = "AllowApiGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.approval_callback.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.approval_callback.execution_arn}/*/*"
}

# ---------------------------------------------------------------------------
# executor: the sole principal allowed to assume ops-mutate
# ---------------------------------------------------------------------------
data "archive_file" "executor_zip" {
  type        = "zip"
  output_path = "${path.module}/.build/executor.zip"

  source {
    content  = file("${var.code_source_dir}/executor.py")
    filename = "executor.py"
  }
  source {
    content  = file("${var.code_source_dir}/_sts.py")
    filename = "_sts.py"
  }
}

data "aws_iam_policy_document" "executor_permissions" {
  statement {
    sid       = "AssumeOpsMutateInSpokes"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = local.ops_mutate_role_arns
  }

  statement {
    sid    = "WriteOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = [local.lambda_log_arn]
  }
}

resource "aws_iam_role" "executor" {
  name               = "${var.platform_name}-executor"
  assume_role_policy = data.aws_iam_policy_document.cloudwatch_read_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "executor_permissions" {
  name   = "executor-permissions"
  role   = aws_iam_role.executor.id
  policy = data.aws_iam_policy_document.executor_permissions.json
}

resource "aws_lambda_function" "executor" {
  function_name    = "${var.platform_name}-executor"
  description      = "Post-approval executor: the sole Lambda permitted to assume ops-mutate. Invoked by Step Functions only after a human has approved in Slack."
  role             = aws_iam_role.executor.arn
  handler          = "executor.handler"
  runtime          = "python3.12"
  timeout          = 60
  memory_size      = 256
  filename         = data.archive_file.executor_zip.output_path
  source_code_hash = data.archive_file.executor_zip.output_base64sha256

  environment {
    variables = {
      AWS_REGION           = var.aws_region
      OPS_MUTATE_ROLE_NAME = var.ops_mutate_role_name
      SPOKE_EXTERNAL_ID    = var.spoke_external_id
    }
  }

  tags = merge(var.tags, { Component = "approval-gate" })
}

# ---------------------------------------------------------------------------
# Approval state machine: waitForTaskToken, then the post-approval executor
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "approval_state_machine" {
  name              = "/aws/vendedlogs/states/${var.platform_name}-mutation-approval"
  retention_in_days = 90

  tags = var.tags
}

data "aws_iam_policy_document" "state_machine_trust" {
  statement {
    sid     = "AssumeByStatesService"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }

    # Confused-deputy protection: without this, a state machine in a different
    # account could theoretically be granted this role by a misconfigured trust
    # elsewhere. Scopes the trust to state machines executing in this account,
    # matching the pattern this repo already applies to bedrock-agentcore.amazonaws.com
    # in terraform/10-agent-runtime.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "state_machine" {
  name               = "${var.platform_name}-mutation-approval-sfn"
  assume_role_policy = data.aws_iam_policy_document.state_machine_trust.json
  tags               = var.tags
}

data "aws_iam_policy_document" "state_machine_permissions" {
  statement {
    sid    = "InvokeApprovalPipelineLambdas"
    effect = "Allow"
    actions = [
      "lambda:InvokeFunction",
    ]
    resources = [
      aws_lambda_function.slack_post.arn,
      aws_lambda_function.executor.arn,
    ]
  }

  # CloudWatch Logs delivery for Step Functions execution history uses a
  # destination-management API family (Create/Get/UpdateLogDelivery and the
  # resource-policy calls) that, like SendTaskSuccess above, has no ARN-scoped
  # resource type to restrict to; AWS's own state-machine logging setup guide
  # grants these on Resource "*". Kept to level ERROR below, not full execution
  # data: this part is not where the platform's observability story lives, see
  # Part 8.
  statement {
    sid    = "LogDeliveryForExecutionHistory"
    effect = "Allow"
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "state_machine_permissions" {
  name   = "mutation-approval-sfn-permissions"
  role   = aws_iam_role.state_machine.id
  policy = data.aws_iam_policy_document.state_machine_permissions.json
}

resource "aws_sfn_state_machine" "mutation_approval" {
  name     = "${var.platform_name}-mutation-approval"
  role_arn = aws_iam_role.state_machine.arn

  # waitForTaskToken: NotifySlackAndWaitForApproval invokes slack-post, which
  # returns immediately after posting to Slack, but the state itself does not
  # complete until something outside this state machine calls SendTaskSuccess or
  # SendTaskFailure with the token in $$.Task.Token, see approval_callback.py.
  # TimeoutSeconds on this state (var.approval_wait_timeout_seconds) and on the
  # whole state machine below (var.state_machine_timeout_seconds) both exist per
  # the AWS human-approval tutorial's own guidance: without them, a proposal
  # nobody ever clicks ages as a paused execution forever instead of failing loud.
  definition = jsonencode({
    Comment        = "Human approval gate for ops-mutate SSM Automation execution."
    StartAt        = "NotifySlackAndWaitForApproval"
    TimeoutSeconds = var.state_machine_timeout_seconds
    States = {
      NotifySlackAndWaitForApproval = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke.waitForTaskToken"
        Parameters = {
          FunctionName = aws_lambda_function.slack_post.arn
          Payload = {
            "TaskToken.$"      = "$$.Task.Token"
            "Diagnosis.$"      = "$.diagnosis"
            "BlastRadius.$"    = "$.blast_radius"
            "SsmDocument.$"    = "$.ssm_document_arn"
            "SsmParameters.$"  = "$.ssm_parameters"
            "SpokeAccountId.$" = "$.spoke_account_id"
          }
        }
        TimeoutSeconds = var.approval_wait_timeout_seconds
        Next           = "RunApprovedAutomation"
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            Next        = "ApprovalDeniedOrTimedOut"
          }
        ]
      }
      RunApprovedAutomation = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.executor.arn
          "Payload.$"  = "$"
        }
        End = true
      }
      ApprovalDeniedOrTimedOut = {
        Type  = "Fail"
        Cause = "Mutation proposal was denied by a human or timed out waiting for approval."
      }
    }
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.approval_state_machine.arn}:*"
    include_execution_data = false
    level                  = "ERROR"
  }

  tags = merge(var.tags, { Component = "approval-gate" })
}

# =============================================================================
# AgentCore Gateway: the MCP tool plane in front of the four tool Lambdas
# =============================================================================
data "aws_iam_policy_document" "gateway_trust" {
  statement {
    sid     = "AssumeByAgentCoreGatewayService"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["bedrock-agentcore.amazonaws.com"]
    }

    # Same confused-deputy shape as 10-agent-runtime's runtime execution role:
    # scopes trust to bedrock-agentcore resources in this account and region.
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

resource "aws_iam_role" "gateway" {
  name               = "${var.platform_name}-gateway"
  assume_role_policy = data.aws_iam_policy_document.gateway_trust.json
  tags               = var.tags
}

# The Gateway's own role needs exactly one permission: invoke the four tool
# Lambdas it targets. Not the approval-pipeline Lambdas (slack-post, executor,
# approval-callback), which the Gateway never calls directly, only Step Functions
# and API Gateway do.
data "aws_iam_policy_document" "gateway_permissions" {
  statement {
    sid    = "InvokeToolLambdas"
    effect = "Allow"
    actions = [
      "lambda:InvokeFunction",
    ]
    resources = [
      aws_lambda_function.cloudwatch_read.arn,
      aws_lambda_function.logs_read.arn,
      aws_lambda_function.cost_read.arn,
      aws_lambda_function.ssm_execute.arn,
    ]
  }
}

resource "aws_iam_role_policy" "gateway_permissions" {
  name   = "gateway-tool-invocation"
  role   = aws_iam_role.gateway.id
  policy = data.aws_iam_policy_document.gateway_permissions.json
}

resource "aws_bedrockagentcore_gateway" "tools" {
  name            = "${var.platform_name}-tools"
  description     = "MCP tool plane: cloudwatch-read, logs-read, cost-read, ssm-execute. AWS_IAM authorizer, IAM does the access control both for who can call the Gateway and what each tool Lambda can touch."
  role_arn        = aws_iam_role.gateway.arn
  protocol_type   = "MCP"
  authorizer_type = "AWS_IAM"

  # Optional Cedar policy layer, see variables.tf's cedar_policy_engine_arn
  # comment for why the engine itself is a variable, not a resource, at this
  # part's date.
  dynamic "policy_engine_configuration" {
    for_each = var.cedar_policy_engine_arn == null ? [] : [var.cedar_policy_engine_arn]
    content {
      arn  = policy_engine_configuration.value
      mode = var.cedar_policy_engine_mode
    }
  }

  tags = merge(var.tags, { Component = "gateway" })
}

# ---------------------------------------------------------------------------
# Gateway targets: one per tool Lambda, credentialed via the Gateway's own IAM
# role (gateway_iam_role), not an external OAuth or API-key provider, since all
# four Lambdas live in this same account and trust this same role directly.
# ---------------------------------------------------------------------------
resource "aws_bedrockagentcore_gateway_target" "cloudwatch_read" {
  gateway_identifier = aws_bedrockagentcore_gateway.tools.gateway_id
  name               = "cloudwatch-read"
  description        = "Reads a CloudWatch metric's recent datapoints from a spoke account."

  credential_provider_configuration {
    gateway_iam_role {}
  }

  target_configuration {
    mcp {
      lambda {
        lambda_arn = aws_lambda_function.cloudwatch_read.arn

        tool_schema {
          inline_payload {
            name        = "cloudwatch_read"
            description = "Read a CloudWatch metric's recent datapoints from a spoke account. An empty datapoint list is a real finding, not an error."

            input_schema {
              type = "object"

              property {
                name        = "spoke_account_id"
                type        = "string"
                description = "12-digit account ID of the spoke to query."
                required    = true
              }
              property {
                name        = "namespace"
                type        = "string"
                description = "CloudWatch namespace, for example AWS/ApplicationELB."
                required    = true
              }
              property {
                name        = "metric_name"
                type        = "string"
                description = "Metric name, for example TargetResponseTime."
                required    = true
              }
              property {
                name        = "dimensions"
                type        = "object"
                description = "Metric dimensions as name/value string pairs."
                required    = true
              }
              property {
                name        = "lookback_minutes"
                type        = "integer"
                description = "How far back from now to query. Default 60."
                required    = false
              }
              property {
                name        = "stat"
                type        = "string"
                description = "CloudWatch statistic: Average, Sum, Maximum, Minimum, or SampleCount. Default Average."
                required    = false
              }
              property {
                name        = "period_seconds"
                type        = "integer"
                description = "Granularity of each datapoint in seconds. Default 60."
                required    = false
              }
            }
          }
        }
      }
    }
  }
}

resource "aws_bedrockagentcore_gateway_target" "logs_read" {
  gateway_identifier = aws_bedrockagentcore_gateway.tools.gateway_id
  name               = "logs-read"
  description        = "Runs a CloudWatch Logs Insights query in a spoke account."

  credential_provider_configuration {
    gateway_iam_role {}
  }

  target_configuration {
    mcp {
      lambda {
        lambda_arn = aws_lambda_function.logs_read.arn

        tool_schema {
          inline_payload {
            name        = "logs_read"
            description = "Run a CloudWatch Logs Insights query in a spoke account. Raises on query failure or timeout rather than returning an empty result."

            input_schema {
              type = "object"

              property {
                name        = "spoke_account_id"
                type        = "string"
                description = "12-digit account ID of the spoke to query."
                required    = true
              }
              property {
                name        = "log_group_name"
                type        = "string"
                description = "Log group to query, for example /aws/ecs/prod-checkout."
                required    = true
              }
              property {
                name        = "query_string"
                type        = "string"
                description = "A CloudWatch Logs Insights query string."
                required    = true
              }
              property {
                name        = "lookback_minutes"
                type        = "integer"
                description = "How far back from now to query. Default 30."
                required    = false
              }
              property {
                name        = "max_results"
                type        = "integer"
                description = "Cap on returned rows. Default 50."
                required    = false
              }
            }
          }
        }
      }
    }
  }
}

resource "aws_bedrockagentcore_gateway_target" "cost_read" {
  gateway_identifier = aws_bedrockagentcore_gateway.tools.gateway_id
  name               = "cost-read"
  description        = "Reads Cost Explorer usage for a spoke account, grouped by one dimension."

  credential_provider_configuration {
    gateway_iam_role {}
  }

  target_configuration {
    mcp {
      lambda {
        lambda_arn = aws_lambda_function.cost_read.arn

        tool_schema {
          inline_payload {
            name        = "cost_read"
            description = "Read Cost Explorer usage for a spoke account, grouped by one dimension (default SERVICE)."

            input_schema {
              type = "object"

              property {
                name        = "spoke_account_id"
                type        = "string"
                description = "12-digit account ID of the spoke to query."
                required    = true
              }
              property {
                name        = "granularity"
                type        = "string"
                description = "DAILY or MONTHLY. Default DAILY."
                required    = false
              }
              property {
                name        = "lookback_days"
                type        = "integer"
                description = "How far back from today to query. Default 30."
                required    = false
              }
              property {
                name        = "group_by_dimension"
                type        = "string"
                description = "Cost Explorer GroupDefinition dimension, for example SERVICE, REGION, USAGE_TYPE. Default SERVICE."
                required    = false
              }
            }
          }
        }
      }
    }
  }
}

resource "aws_bedrockagentcore_gateway_target" "ssm_execute" {
  gateway_identifier = aws_bedrockagentcore_gateway.tools.gateway_id
  name               = "ssm-execute"
  description        = "Proposes running an SSM Automation document against a spoke. Never runs it directly; starts a Step Functions approval flow. The only mutating tool on the platform."

  credential_provider_configuration {
    gateway_iam_role {}
  }

  target_configuration {
    mcp {
      lambda {
        lambda_arn = aws_lambda_function.ssm_execute.arn

        tool_schema {
          inline_payload {
            name        = "ssm_execute"
            description = "Propose running an allowlisted SSM Automation document against a spoke. Requires human approval in Slack before anything runs; returns pending_approval, never a completion status, from this call."

            input_schema {
              type = "object"

              property {
                name        = "spoke_account_id"
                type        = "string"
                description = "12-digit account ID of the spoke the automation would run in."
                required    = true
              }
              property {
                name        = "ssm_document_arn"
                type        = "string"
                description = "Full ARN of the SSM Automation document to propose. Must be on the platform's allowlist or the proposal is rejected before any approval request is created."
                required    = true
              }
              property {
                name        = "ssm_parameters"
                type        = "object"
                description = "The SSM Automation document's own input parameters."
                required    = false
              }
              property {
                name        = "diagnosis"
                type        = "string"
                description = "Evidence-backed reasoning for why this action is proposed. Shown to the human approver."
                required    = true
              }
              property {
                name        = "blast_radius"
                type        = "string"
                description = "Plain-language statement of what this action touches and what happens if it is wrong. Shown to the human approver."
                required    = true
              }
            }
          }
        }
      }
    }
  }
}
