# Observability: input variables for OTEL/GenAI observability IAM wiring,
# Bedrock model invocation logging, per-agent dashboards, Budgets, Cost
# Anomaly Detection, and the one alert-notification Lambda this module owns.

variable "aws_region" {
  description = "Region this state is applied against. Must match 00-foundation's, 10-agent-runtime's, and 20-gateway-tools' var.aws_region: dashboards, log groups, and the invocation-logging configuration created here are region-scoped resources referencing agent runtimes and Lambdas deployed by those modules in the same region."
  type        = string
  default     = "eu-west-1"
}

variable "platform_name" {
  description = "Short name prefixed onto every resource this module creates. Must match the other modules' var.platform_name."
  type        = string
  default     = "agents-on-call"
}

variable "tags" {
  description = "Tags applied to every resource this module creates via default_tags. Should include the same cost-allocation key used elsewhere; the Agent key specifically is what aws_ce_cost_allocation_tag.agent below activates for Cost Explorer and what the per-agent aws_budgets_budget resources filter on."
  type        = map(string)
  default = {
    Project = "agents-on-call"
  }
}

# -----------------------------------------------------------------------------
# Per-agent wiring
# -----------------------------------------------------------------------------
variable "agents" {
  description = <<-EOT
    One entry per agent this module builds a dashboard for and grants
    incremental OTEL/CloudWatch permissions to. Key is the agent name, used
    verbatim in dashboard names and the Agent cost-allocation tag.

    runtime_role_name: the IAM role name (not ARN) of that agent's AgentCore
    Runtime execution role, created in terraform/10-agent-runtime (see that
    module's aws_iam_role.triage_runtime for the naming convention:
    "$${platform_name}-<agent>-agent-runtime"). Referenced here by name, the
    same cross-module string-reference pattern 00-foundation and
    20-gateway-tools already use for ops_readonly_role_name and
    ops_mutate_role_name, so this module never needs a copy of
    10-agent-runtime's state to attach a policy to a role it created.

    model_id: the underlying Bedrock foundation model ID (not the
    application inference profile ARN) that agent's calls route to. AWS/Bedrock
    CloudWatch metrics (Invocations, InvocationLatency, InvocationClientErrors,
    InvocationServerErrors, InputTokenCount, OutputTokenCount) are published
    dimensioned by ModelId, so the dashboard widgets below need the plain
    model ID even though the agent's own IAM policy and runtime config address
    it via the inference profile ARN (see 10-agent-runtime's
    InvokeInferenceProfile statement).

    log_group_name: the CloudWatch Logs Insights log group this agent's
    AgentCore Runtime actually writes to. NOT knowable at plan time: AgentCore
    assigns the runtime's log group name (which includes a runtime-generated
    ID suffix, not just the human-readable agent_runtime_name) only once the
    runtime resource exists, the same category of after-the-fact value as
    00-foundation's Bedrock model access section describes for model
    entitlements. The placeholder below is intentionally wrong; find the real
    value after the first apply with `agentcore logs <runtime-name>` (the
    AgentCore CLI's own logs command, see Part 3's fact table entry) or from
    the AgentCore console, then update this map and re-apply. Until it is
    corrected, the dashboard's log widget queries a log group that does not
    exist and simply renders no rows, a visible, not a silent, failure mode.
  EOT
  type = map(object({
    runtime_role_name = string
    model_id          = string
    log_group_name    = string
  }))
  default = {
    triage = {
      runtime_role_name = "agents-on-call-triage-agent-runtime"
      model_id          = "anthropic.claude-3-5-sonnet-20241022-v2:0"
      log_group_name    = "/aws/bedrock-agentcore/runtimes/REPLACE_WITH_TRIAGE_RUNTIME_LOG_GROUP"
    }
    supervisor = {
      runtime_role_name = "agents-on-call-supervisor-agent-runtime"
      model_id          = "anthropic.claude-3-5-sonnet-20241022-v2:0"
      log_group_name    = "/aws/bedrock-agentcore/runtimes/REPLACE_WITH_SUPERVISOR_RUNTIME_LOG_GROUP"
    }
    runbook = {
      runtime_role_name = "agents-on-call-runbook-agent-runtime"
      model_id          = "anthropic.claude-3-5-sonnet-20241022-v2:0"
      log_group_name    = "/aws/bedrock-agentcore/runtimes/REPLACE_WITH_RUNBOOK_RUNTIME_LOG_GROUP"
    }
    cost_optimizer = {
      runtime_role_name = "agents-on-call-cost-optimizer-agent-runtime"
      model_id          = "anthropic.claude-3-5-sonnet-20241022-v2:0"
      log_group_name    = "/aws/bedrock-agentcore/runtimes/REPLACE_WITH_COST_RUNTIME_LOG_GROUP"
    }
  }
}

variable "observability_cloudwatch_namespace" {
  description = "Namespace this module scopes each agent runtime role's incremental cloudwatch:PutMetricData grant to, via a StringEquals condition on cloudwatch:namespace. Keeps the observability IAM grant from becoming a blanket cloudwatch:PutMetricData on every namespace in the account, the same least-privilege instinct 10-agent-runtime's own IAM statements already follow."
  type        = string
  default     = "AgentsOnCall/Custom"
}

# -----------------------------------------------------------------------------
# Bedrock model invocation logging
# -----------------------------------------------------------------------------
variable "bedrock_invocation_log_retention_days" {
  description = "CloudWatch Logs retention for the Bedrock model invocation log group. Independent of the S3 copy's lifecycle below: CloudWatch here is for near-real-time Logs Insights queries during an incident review (see this part's post), S3 is the durable audit copy."
  type        = number
  default     = 90
}

variable "bedrock_invocation_s3_glacier_transition_days" {
  description = "Days after which raw invocation logs in S3 transition to Glacier Instant Retrieval. Audit retention needs the objects to exist, not to stay in Standard storage: an audit that runs monthly or quarterly does not need millisecond retrieval."
  type        = number
  default     = 90
}

variable "enable_bedrock_text_data_delivery" {
  description = "Whether Bedrock model invocation logging captures full prompt and completion text (not just invocation metadata) to CloudWatch Logs and S3. This is the setting the fact table cites under 'why raw prompts in S3 matter for audits': disabling it drops exactly the payload an audit needs, leaving only request metadata. Default true; a deployment with stricter data-residency requirements around raw prompt content is the one legitimate reason to flip this to false, and doing so should be a deliberate call, not a default."
  type        = bool
  default     = true
}

# -----------------------------------------------------------------------------
# Budgets and Cost Anomaly Detection
# -----------------------------------------------------------------------------
variable "monthly_platform_budget_usd" {
  description = "Overall monthly budget ceiling for everything tagged Project = <platform_name>, across all four agents plus the tool Lambdas, Gateway, and Step Functions. Sizing this against real numbers is Part 7's job; this default is a conservative placeholder for a platform still in its first production quarter."
  type        = number
  default     = 500
}

variable "per_agent_monthly_budget_usd" {
  description = "Monthly budget ceiling applied identically to each agent in var.agents, filtered on the Agent cost-allocation tag. A flat number rather than a per-agent map on purpose: until Part 7's sizing math and a real billing cycle establish which agent actually costs more (the diagnosis-heavy triage agent almost certainly costs more per invocation than the classification-heavy cost agent), an equal split is a defensible starting default, not a claim that the four agents cost the same to run."
  type        = number
  default     = 125
}

variable "budget_notification_threshold_percents" {
  description = "Percent-of-budget thresholds at which both the platform budget and every per-agent budget fire a FORECASTED notification. Forecasted, not ACTUAL: a forecast crossing the line gives the on-call rotation days of lead time before the actual spend does the same, which is the entire point of catching this before the monthly FinOps review does, three weeks late, per Part 1's toil inventory."
  type        = list(number)
  default     = [80, 100]
}

variable "budget_notification_emails" {
  description = "Email addresses that receive budget threshold notifications directly, in addition to the SNS topic every notification also always publishes to. Optional; leave empty to rely on the SNS topic and its Lambda subscriber alone."
  type        = list(string)
  default     = []
}

variable "cost_anomaly_alert_threshold_usd" {
  description = "Dollar-impact floor on the ANOMALY_TOTAL_IMPACT_ABSOLUTE dimension of the Cost Anomaly Detection subscription below. An anomaly under this dollar amount does not page anyone; the point is catching a misconfigured autoscaling group or an idle GPU instance (Part 1's own examples of what the old monthly FinOps review missed for weeks) while it is still a double-digit problem, not drowning the SNS topic in every single-dollar blip."
  type        = number
  default     = 50
}

# -----------------------------------------------------------------------------
# Per-agent error-rate alarms
# -----------------------------------------------------------------------------
variable "invocation_server_error_alarm_threshold" {
  description = "InvocationServerErrors count, summed over one 5-minute period, that trips each agent's CloudWatch alarm. Deliberately small: a platform this additive (see the architecture doc's framing, it never sits in the critical alerting path) should notice its own model-invocation failures well before they compound into an agent going silent mid-incident."
  type        = number
  default     = 3
}

variable "alarm_evaluation_periods" {
  description = "Consecutive breaching periods required before an alarm actually fires, on both the error-rate and throttle alarms below. 2, not 1: a single noisy period should not page anyone, the exact false-positive failure mode golden-set case incident-007 in evals/golden_set.json exists to keep the triage agent itself honest about."
  type        = number
  default     = 2
}

# -----------------------------------------------------------------------------
# Notifier Lambda and its dead-letter queue
# -----------------------------------------------------------------------------
variable "notifier_log_retention_days" {
  description = "CloudWatch Logs retention for the observability-notify Lambda's own log group."
  type        = number
  default     = 30
}

variable "notifier_dlq_retention_seconds" {
  description = "SQS message retention on the notifier's dead-letter queue. 14 days, SQS's own maximum: a message that lands here is evidence an alert was never processed after Lambda's async retries ran out, and it should stay queryable for as long as SQS allows, not expire on the same schedule as an ordinary work queue."
  type        = number
  default     = 1209600
}
