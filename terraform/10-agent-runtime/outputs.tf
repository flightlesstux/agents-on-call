# Agent Runtime: exported values consumed by later parts. The supervisor
# agent (Part 5) invokes the triage agent by ARN; the Gateway wiring
# (Part 4) references the runtime role when it adds Gateway-specific
# permissions on top of what this module already grants.

output "triage_agent_runtime_arn" {
  description = "ARN of the triage agent's AgentCore Runtime resource. The supervisor agent invokes this ARN via InvokeAgentRuntime once Part 5 wires up the multi-agent supervisor pattern."
  value       = aws_bedrockagentcore_agent_runtime.triage.agent_runtime_arn
}

output "triage_agent_runtime_id" {
  description = "AgentCore-assigned ID of the triage runtime, distinct from the ARN. Used in `agentcore logs` / `agentcore traces` CLI invocations during local debugging."
  value       = aws_bedrockagentcore_agent_runtime.triage.agent_runtime_id
}

output "triage_agent_runtime_version" {
  description = "Version number AgentCore assigned to the currently deployed artifact. Increments on every apply that changes agent_runtime_artifact, giving a paper trail independent of the S3 object version."
  value       = aws_bedrockagentcore_agent_runtime.triage.agent_runtime_version
}

output "triage_runtime_role_arn" {
  description = "ARN of the triage agent's execution role. Part 4 references this when scoping which roles AgentCore Gateway targets trust, so the Gateway wiring can be additive to this role instead of creating a parallel one."
  value       = aws_iam_role.triage_runtime.arn
}

output "agent_artifacts_bucket" {
  description = "Name of the S3 bucket holding code_configuration artifacts for this and future agents in the runtime module. Reused as-is when Part 5 adds runtime resources for the supervisor, runbook, and cost agents, one object key per agent under the same bucket."
  value       = aws_s3_bucket.agent_artifacts.id
}

# ---------------------------------------------------------------------------
# Part 5: shared incident memory, and three more agent runtimes
# ---------------------------------------------------------------------------

output "incident_memory_id" {
  description = "ID of the shared AgentCore Memory resource. Supervisor, runbook, and cost read and write against this one ID; triage does not use it yet, see this part's failure-modes section."
  value       = aws_bedrockagentcore_memory.incident.id
}

output "incident_memory_arn" {
  description = "ARN of the shared AgentCore Memory resource."
  value       = aws_bedrockagentcore_memory.incident.arn
}

output "new_agent_runtime_arns" {
  description = "Map of agent name to its AgentCore Runtime ARN, for supervisor, runbook, and cost_optimizer. The supervisor's own environment_variables block already consumes runbook's and cost_optimizer's entries directly; this output is for anything outside this module (an EventBridge Scheduler target for cost_optimizer's daily sweep, for instance) that needs the same ARNs."
  value       = { for k, v in aws_bedrockagentcore_agent_runtime.new_agent : k => v.agent_runtime_arn }
}

output "new_agent_runtime_role_arns" {
  description = "Map of agent name to its execution role ARN, for supervisor, runbook, and cost_optimizer. Feed into a future Gateway or Knowledge Base access-policy update the same way 20-gateway-tools' role ARN outputs feed 00-foundation's spoke role trust policies."
  value       = { for k, v in aws_iam_role.new_agent_runtime : k => v.arn }
}
