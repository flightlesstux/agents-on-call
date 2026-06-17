# Gateway and Tools: exported values. gateway_url is what an agent's Strands MCP
# client (or the AgentCore CLI, for local testing) connects to; the two role ARN
# outputs at the bottom are what 00-foundation's ops_readonly_assumer_role_arns and
# ops_mutate_assumer_role_arn variables expect once the whole platform is wired
# end to end, closing the loop this module's main.tf comment describes.

output "gateway_arn" {
  description = "ARN of the AgentCore Gateway exposing the four tools."
  value       = aws_bedrockagentcore_gateway.tools.gateway_arn
}

output "gateway_id" {
  description = "AgentCore-assigned ID of the Gateway, distinct from the ARN. Used when adding further gateway targets."
  value       = aws_bedrockagentcore_gateway.tools.gateway_id
}

output "gateway_url" {
  description = "MCP endpoint URL agents connect to for tool discovery and invocation (ListTools, InvokeTool, Ping)."
  value       = aws_bedrockagentcore_gateway.tools.gateway_url
}

output "cloudwatch_read_lambda_arn" {
  description = "ARN of the cloudwatch-read tool Lambda."
  value       = aws_lambda_function.cloudwatch_read.arn
}

output "logs_read_lambda_arn" {
  description = "ARN of the logs-read tool Lambda."
  value       = aws_lambda_function.logs_read.arn
}

output "cost_read_lambda_arn" {
  description = "ARN of the cost-read tool Lambda."
  value       = aws_lambda_function.cost_read.arn
}

output "ssm_execute_lambda_arn" {
  description = "ARN of the ssm-execute tool Lambda, the only mutating tool. Cannot reach a spoke directly; only starts the approval state machine below."
  value       = aws_lambda_function.ssm_execute.arn
}

output "mutation_approval_state_machine_arn" {
  description = "ARN of the Step Functions state machine implementing the waitForTaskToken approval gate."
  value       = aws_sfn_state_machine.mutation_approval.arn
}

output "approval_callback_base_url" {
  description = "Base invoke URL for the API Gateway HTTP API backing /succeed and /fail. Same value slack_post.py's APPROVAL_CALLBACK_BASE_URL environment variable carries."
  value       = aws_apigatewayv2_stage.approval_callback.invoke_url
}

output "ops_readonly_assumer_role_arns" {
  description = "Execution role ARNs of the three read tools (cloudwatch-read, logs-read, cost-read). Feed this list into 00-foundation's var.ops_readonly_assumer_role_arns so ops-readonly's trust policy names exactly these three principals, once both modules are applied against the same spoke set."
  value = [
    aws_iam_role.cloudwatch_read.arn,
    aws_iam_role.logs_read.arn,
    aws_iam_role.cost_read.arn,
  ]
}

output "ops_mutate_assumer_role_arn" {
  description = "Execution role ARN of the executor Lambda, the sole principal that should ever appear in ops-mutate's trust policy. Feed this into 00-foundation's var.ops_mutate_assumer_role_arn. Never add a second ARN to that variable: widening it defeats the point of a single audited mutation path."
  value       = aws_iam_role.executor.arn
}
