# Agent Runtime: input variables for the triage agent's IAM role, its code
# artifact, and the AgentCore Runtime resource itself.

terraform {
  required_version = ">= 1.9"
}

variable "aws_region" {
  description = "Region this state is applied against. Must match the region the 00-foundation module used for var.aws_region, since the inference profile ARN passed in below is region-scoped."
  type        = string
  default     = "eu-west-1"
}

variable "platform_name" {
  description = "Short name prefixed onto every resource this module creates. Must match 00-foundation's var.platform_name so resource names stay consistent across modules."
  type        = string
  default     = "agents-on-call"
}

variable "agent_inference_profile_arn" {
  description = "ARN of the triage agent's application inference profile, from 00-foundation's agent_inference_profile_arns[\"triage\"] output. Not a raw foundation-model ARN and not the AWS-managed system-defined cross-region profile ARN directly, see 00-foundation/main.tf for why the extra wrapper exists."
  type        = string
}

variable "spoke_account_ids" {
  description = "12-digit account IDs of every spoke the triage agent is allowed to read from. Used to scope the runtime role's sts:AssumeRole permission to exactly these ops-readonly role ARNs, not a wildcard across the whole organization. A spoke missing from this list is a spoke the agent cannot query, which fails loudly (AccessDenied on assume-role) rather than silently."
  type        = list(string)

  validation {
    condition     = length(var.spoke_account_ids) > 0
    error_message = "At least one spoke account ID is required, or the triage agent has no read tool it can actually use."
  }
}

variable "ops_readonly_role_name" {
  description = "Name of the read-only role created in every spoke by 00-foundation/modules/spoke-roles. Combined with each entry in spoke_account_ids to build the exact role ARNs this module grants sts:AssumeRole on."
  type        = string
  default     = "ops-readonly"
}

variable "spoke_external_id" {
  description = "Shared external ID required on every AssumeRole call against ops-readonly, must match the external_id passed to 00-foundation. Treat as a secret: source from a secret manager or a gitignored tfvars file, never as a literal committed to this repo. Passed to the runtime container as an environment variable, not baked into the deployment artifact."
  type        = string
  sensitive   = true
}

variable "code_source_dir" {
  description = "Local path to the triage agent's source directory, zipped by the archive_file data source below and uploaded as the runtime's code artifact. Defaults to the sibling agents/triage directory in this repo."
  type        = string
  default     = "../../agents/triage"
}

variable "tags" {
  description = "Tags applied to every resource this module creates. Should include the same cost-allocation key used in 00-foundation so the triage agent's runtime, its S3 artifact bucket, and its inference profile all land under one cost view."
  type        = map(string)
  default = {
    Project = "agents-on-call"
  }
}

# ---------------------------------------------------------------------------
# Part 5: shared incident memory, and three more agent runtimes
# ---------------------------------------------------------------------------

variable "memory_event_expiry_days" {
  description = "event_expiry_duration for the shared incident memory resource, in days. Must be between 7 and 365, the range the aws_bedrockagentcore_memory resource itself enforces. Default 30: long enough to reference a month-old incident's short-term events against the monthly FinOps review cadence Part 1's toil numbers described, short enough that this stays a bounded operational store, not an unbounded log."
  type        = number
  default     = 30
}

variable "new_agent_inference_profile_arns" {
  description = "Map of agent name (\"supervisor\", \"runbook\", \"cost_optimizer\") to that agent's application inference profile ARN, from 00-foundation's agent_inference_profile_arns output filtered to these three keys. Plays the same role var.agent_inference_profile_arn plays for triage, as a map because this module now provisions more than one non-triage runtime."
  type        = map(string)

  validation {
    condition     = alltrue([for k in ["supervisor", "runbook", "cost_optimizer"] : contains(keys(var.new_agent_inference_profile_arns), k)])
    error_message = "new_agent_inference_profile_arns must have an entry for each of supervisor, runbook, and cost_optimizer."
  }
}

variable "tool_gateway_url" {
  description = "MCP endpoint URL of the AgentCore Gateway, from terraform/20-gateway-tools' gateway_url output. runbook and cost_optimizer read this as TOOL_GATEWAY_URL to connect via agents/tools/_gateway_mcp.py; supervisor does not receive it, since it never calls Gateway directly, only the other three agents' own runtimes."
  type        = string
}

variable "tool_gateway_arn" {
  description = "ARN of the AgentCore Gateway, from terraform/20-gateway-tools' gateway_arn output. Scopes the InvokeToolGateway statement on runbook and cost_optimizer's execution roles to exactly this Gateway, not a wildcard across whatever else might exist under bedrock-agentcore in this account."
  type        = string
}

variable "runbook_kb_id" {
  description = "ID of the Bedrock Knowledge Base built over the runbook corpus. Provisioning the Knowledge Base itself (S3 data source, vector store, ingestion pipeline) is out of this module's scope, the same category of out-of-band prerequisite as Bedrock model access in 00-foundation and the Slack webhook secret in 20-gateway-tools: referenced here once it exists, not created here."
  type        = string
}

variable "runbook_kb_arn" {
  description = "ARN of the same Knowledge Base runbook_kb_id names. Scopes the RetrieveRunbookKnowledgeBase statement on runbook's execution role to exactly this Knowledge Base."
  type        = string
}
