# Foundation: input variables for provider config, org context, spoke role
# trust relationships, and per-agent inference profiles.

variable "aws_region" {
  description = "Region this state is applied against. Also the source region for cross-region inference billing: billed at the source region's per-token rate regardless of which region actually serves a given request."
  type        = string
  default     = "eu-west-1"
}

variable "ops_tooling_account_id" {
  description = "Account ID of the ops-tooling account. Included in outputs for readability; the actual trust boundary is the specific role ARNs below, not this account ID alone."
  type        = string
}

variable "spoke_account_id" {
  description = "Account ID of the spoke this invocation of the spoke-roles module targets. One spoke per module call, see the module block comment in main.tf for the multi-account rollout pattern."
  type        = string
}

variable "ops_readonly_assumer_role_arns" {
  description = "IAM role ARNs, in ops-tooling, allowed to assume ops-readonly in the spoke: tool Lambda execution roles (cloudwatch-read, logs-read, cost-read) or a shared agent runtime role, depending on which topology this deployment uses."
  type        = list(string)

  validation {
    condition     = length(var.ops_readonly_assumer_role_arns) > 0
    error_message = "At least one tool Lambda execution role must be allowed to assume ops-readonly, or no read tool can ever call a spoke."
  }
}

variable "ops_mutate_assumer_role_arn" {
  description = "IAM role ARN, in ops-tooling, of the single post-approval executor Lambda allowed to assume ops-mutate in the spoke. Exactly one role, never a list: widening this to more than one principal defeats the point of a single audited mutation path."
  type        = string
}

variable "external_id" {
  description = "Shared external ID required on every AssumeRole call against ops-readonly and ops-mutate, defense in depth against the confused-deputy problem on top of the account-scoped trust policy. Treat as a secret: source from a secret manager or a gitignored tfvars file, never as a literal committed to this repo."
  type        = string
  sensitive   = true
}

variable "allowed_ssm_automation_document_arns" {
  description = "Full ARNs of the SSM Automation documents ops-mutate is allowed to start, for example arn:aws:ssm:eu-west-1:222222222222:document/restart-ecs-service. Every runbook the platform can execute must be listed explicitly; StartAutomationExecution against any other document ARN is denied by omission, not by an explicit deny statement."
  type        = list(string)

  validation {
    condition     = length(var.allowed_ssm_automation_document_arns) > 0
    error_message = "ops-mutate with an empty document allowlist can assume the role but can never run anything, a confusing failure mode to debug later. Require at least one document at plan time instead."
  }
}

variable "agents" {
  description = "One entry per agent needing a tagged inference profile. Key is the agent name, used verbatim in the profile name and the Agent cost allocation tag; value carries the system-defined cross-region profile ARN that agent's model calls should route through."
  type = map(object({
    cross_region_profile_arn = string
  }))
}

variable "platform_name" {
  description = "Short name prefixed onto every resource this module creates."
  type        = string
  default     = "agents-on-call"
}

variable "tags" {
  description = "Tags applied to every resource via default_tags, plus merged onto per-agent inference profiles and the two spoke roles. Should include a cost allocation key consistent with the platform-wide Budgets and Cost Anomaly Detection setup."
  type        = map(string)
  default = {
    Project = "agents-on-call"
  }
}
