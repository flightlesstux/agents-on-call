# Spoke roles: input variables. All values come from the root module; this
# module holds no defaults for the trust relationship, so a caller cannot
# forget to scope it.

variable "spoke_account_id" {
  description = "Account ID this module deploys into. Used for output ARN construction and resource tags; the provider executing this module must already be authenticated against this account."
  type        = string
}

variable "ops_tooling_account_id" {
  description = "Account ID of the ops-tooling account, included in tags for readability. The actual trust boundary is enforced by the specific role ARNs in ops_readonly_assumer_role_arns and ops_mutate_assumer_role_arn, not by this account ID alone."
  type        = string
}

variable "ops_readonly_assumer_role_arns" {
  description = "IAM role ARNs allowed to assume ops-readonly."
  type        = list(string)
}

variable "ops_mutate_assumer_role_arn" {
  description = "Single IAM role ARN allowed to assume ops-mutate."
  type        = string
}

variable "external_id" {
  description = "Shared external ID required on both roles' AssumeRole calls."
  type        = string
  sensitive   = true
}

variable "allowed_ssm_automation_document_arns" {
  description = "Full ARNs of the SSM Automation documents ops-mutate may start."
  type        = list(string)
}

variable "tags" {
  description = "Tags applied to both IAM roles, merged with SpokeAccountId and OpsToolingAccountId."
  type        = map(string)
  default     = {}
}
