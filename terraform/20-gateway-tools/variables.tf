# Gateway and Tools: input variables for the AgentCore Gateway, the four tool
# Lambdas, and the mutation approval pipeline (Step Functions, Slack posting,
# the API Gateway callback, and the post-approval executor).

variable "aws_region" {
  description = "Region this state is applied against. Must match 00-foundation's var.aws_region: the ops-readonly and ops-mutate role ARNs referenced below are region-agnostic (IAM is global) but the Lambdas, Gateway, and state machine created here are not."
  type        = string
  default     = "eu-west-1"
}

variable "platform_name" {
  description = "Short name prefixed onto every resource this module creates. Must match 00-foundation's and 10-agent-runtime's var.platform_name."
  type        = string
  default     = "agents-on-call"
}

variable "spoke_account_ids" {
  description = "12-digit account IDs of every spoke the read tools and the post-approval executor are allowed to reach. Used to build the exact ops-readonly and ops-mutate role ARNs each Lambda's execution role is granted sts:AssumeRole on, never a wildcard across the organization."
  type        = list(string)

  validation {
    condition     = length(var.spoke_account_ids) > 0
    error_message = "At least one spoke account ID is required, or none of the four tools has anything to reach."
  }
}

variable "ops_readonly_role_name" {
  description = "Name of the read-only role created in every spoke by 00-foundation/modules/spoke-roles. Combined with each entry in spoke_account_ids to build the exact role ARNs cloudwatch-read, logs-read, and cost-read are granted sts:AssumeRole on."
  type        = string
  default     = "ops-readonly"
}

variable "ops_mutate_role_name" {
  description = "Name of the mutate role created in every spoke by 00-foundation/modules/spoke-roles. Combined with each entry in spoke_account_ids to build the exact role ARNs the executor Lambda, and only the executor Lambda, is granted sts:AssumeRole on."
  type        = string
  default     = "ops-mutate"
}

variable "spoke_external_id" {
  description = "Shared external ID required on every AssumeRole call against ops-readonly and ops-mutate, must match the external_id passed to 00-foundation. Treat as a secret: source from a secret manager or a gitignored tfvars file, never as a literal committed to this repo. Passed to the read-tool and executor Lambdas as an environment variable, not baked into any deployment artifact."
  type        = string
  sensitive   = true
}

variable "allowed_ssm_automation_document_arns" {
  description = "Full ARNs of the SSM Automation documents this platform may propose running. Must be a subset of (ideally identical to) the list passed to 00-foundation's var.allowed_ssm_automation_document_arns: this module's copy drives ssm-execute's fail-fast allowlist check before an approval request is ever created; 00-foundation's copy drives ops-mutate's own IAM policy, which is the check that actually holds if this Lambda's code has a bug. Keeping both lists in sync is a deployment discipline, not something Terraform enforces across two independently-applied modules."
  type        = list(string)

  validation {
    condition     = length(var.allowed_ssm_automation_document_arns) > 0
    error_message = "ssm-execute with an empty allowlist rejects every proposal outright, a confusing failure mode to debug later. Require at least one document at plan time instead."
  }
}

variable "slack_webhook_secret_arn" {
  description = "Secrets Manager ARN holding the Slack incoming webhook URL slack_post.py posts approval cards to. Not created by this module: provisioning a Slack app and its webhook is a manual, per-workspace step outside Terraform's reach, the same category of out-of-band prerequisite as Bedrock model access in 00-foundation."
  type        = string
}

variable "approval_wait_timeout_seconds" {
  description = "TimeoutSeconds on the state machine's waitForTaskToken task. A proposal nobody acts on in Slack within this window fails the task and the whole execution ends in ApprovalDeniedOrTimedOut, instead of a paused execution aging silently forever. Default 24 hours: long enough to survive a weekend page going unanswered until Monday, short enough that a stale proposal cannot resurface and get approved against since-changed system state."
  type        = number
  default     = 86400
}

variable "state_machine_timeout_seconds" {
  description = "TimeoutSeconds on the state machine execution as a whole, a second ceiling above the wait task's own timeout. Belt and suspenders per the Step Functions waitForTaskToken tutorial's own guidance: an execution stuck in a state that is not the wait task for any other reason still terminates instead of accumulating forever."
  type        = number
  default     = 90000
}

variable "cedar_policy_engine_arn" {
  description = "ARN of a pre-created Cedar policy engine to attach to the Gateway via policy_engine_configuration. Optional, default null: aws_bedrockagentcore_policy_engine ships as a list-only Terraform resource as of this part's date (see the fact table's Part 4 entry, 2026-05-27), so the engine itself cannot be created here, only referenced once created out-of-band via the console or the AWS CLI. Leave null to run the Gateway without a Cedar policy layer; IAM scoping on the four tool Lambdas' execution roles is what actually enforces read-only in this part regardless of whether Cedar is attached."
  type        = string
  default     = null
}

variable "cedar_policy_engine_mode" {
  description = "LOG_ONLY records policy decisions without blocking; ENFORCE actually denies tool calls Cedar rejects. Only meaningful when cedar_policy_engine_arn is set. Start with LOG_ONLY against real traffic before flipping to ENFORCE, the same staged-rollout instinct as Guardrails' own tiers (Part 6)."
  type        = string
  default     = "LOG_ONLY"

  validation {
    condition     = contains(["LOG_ONLY", "ENFORCE"], var.cedar_policy_engine_mode)
    error_message = "cedar_policy_engine_mode must be LOG_ONLY or ENFORCE."
  }
}

variable "code_source_dir" {
  description = "Local path to the shared agents/tools directory this module zips its seven Lambda handlers from (cloudwatch_read.py, logs_read.py, cost_read.py, ssm_execute.py, slack_post.py, approval_callback.py, executor.py, plus the shared _sts.py helper)."
  type        = string
  default     = "../../agents/tools"
}

variable "tags" {
  description = "Tags applied to every resource this module creates. Should include the same cost-allocation key used in 00-foundation and 10-agent-runtime so the tool layer lands under the same cost view as the agents that call it."
  type        = map(string)
  default = {
    Project = "agents-on-call"
  }
}
