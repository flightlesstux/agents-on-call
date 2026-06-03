# Spoke roles: exported role identifiers consumed by the root module's
# outputs and, from there, by the tool Lambda and post-approval executor
# configuration in ops-tooling.

output "ops_readonly_role_arn" {
  description = "ARN of the ops-readonly role."
  value       = aws_iam_role.ops_readonly.arn
}

output "ops_readonly_role_name" {
  description = "Name of the ops-readonly role, for CloudTrail queries scoped by role name."
  value       = aws_iam_role.ops_readonly.name
}

output "ops_mutate_role_arn" {
  description = "ARN of the ops-mutate role."
  value       = aws_iam_role.ops_mutate.arn
}

output "ops_mutate_role_name" {
  description = "Name of the ops-mutate role, for CloudTrail queries scoped by role name."
  value       = aws_iam_role.ops_mutate.name
}
