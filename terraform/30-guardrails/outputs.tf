# Guardrails: exported values. guardrail_id and guardrail_version are what
# an agent's Strands BedrockModel expects for its guardrail_id and
# guardrail_version constructor arguments, which the SDK forwards into the
# Converse API's guardrailConfig on every model invocation. AgentCore
# Runtime would carry both the same way 10-agent-runtime's triage resource
# already carries AGENT_INFERENCE_PROFILE_ARN, as plain environment
# variables set on the aws_bedrockagentcore_agent_runtime resource. Wiring
# these two outputs into that module's environment_variables block is
# explicitly out of this module's scope (10-agent-runtime is not touched
# here); see this part's post for the illustrative agent.py change.

output "guardrail_id" {
  description = "ID of the guardrail. Feed into each agent runtime's AGENT_GUARDRAIL_ID environment variable, read by agent.py and passed as BedrockModel(guardrail_id=...)."
  value       = aws_bedrock_guardrail.platform.guardrail_id
}

output "guardrail_arn" {
  description = "ARN of the guardrail."
  value       = aws_bedrock_guardrail.platform.guardrail_arn
}

output "guardrail_version" {
  description = "Published, immutable version number agents should pin to (not DRAFT). Feed into each agent runtime's AGENT_GUARDRAIL_VERSION environment variable, read by agent.py and passed as BedrockModel(guardrail_version=...). Bumps only when aws_bedrock_guardrail_version.platform is re-applied after a reviewed change to the guardrail's policy config."
  value       = aws_bedrock_guardrail_version.platform.version
}
