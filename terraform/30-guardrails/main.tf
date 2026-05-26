# Guardrails: Bedrock guardrails policies (jailbreak detection, content filtering, token limit enforcement).
# Applies at model invocation time across all agents.

terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}
