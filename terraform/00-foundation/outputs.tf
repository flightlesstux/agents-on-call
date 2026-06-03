# Foundation: exported values consumed by later modules. Spoke trust
# policies reference the role ARNs below when tool Lambdas and the
# post-approval executor are wired up to assume them.

output "organization_id" {
  description = "AWS Organizations ID, from the org lookup in main.tf. Reference only: this module does not enumerate or provision spoke accounts from it."
  value       = data.aws_organizations_organization.this.id
}

output "organization_master_account_id" {
  description = "Account ID of the organization's management account."
  value       = data.aws_organizations_organization.this.master_account_id
}

output "current_account_id" {
  description = "Account ID Terraform is authenticated against for this apply."
  value       = data.aws_caller_identity.current.account_id
}

output "current_region" {
  description = "Region Terraform is authenticated against for this apply, should match var.aws_region."
  value       = data.aws_region.current.region
}

output "ops_readonly_role_arn" {
  description = "ARN of the ops-readonly role created in the spoke account. Wire this into every read tool Lambda's assume-role call."
  value       = module.spoke_roles.ops_readonly_role_arn
}

output "ops_mutate_role_arn" {
  description = "ARN of the ops-mutate role created in the spoke account. Wire this into the post-approval executor Lambda only; no other caller should hold a reference to it."
  value       = module.spoke_roles.ops_mutate_role_arn
}

output "agent_inference_profile_arns" {
  description = "Map of agent name to its application inference profile ARN. Agent runtime configuration reads model routing from here instead of hardcoding a foundation-model or cross-region profile ARN in agent code."
  value       = { for name, profile in aws_bedrock_inference_profile.agent : name => profile.arn }
}
