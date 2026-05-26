# Agent Runtime: AWS Lambda containers for Supervisor + Triage agents, EventBridge triggers, Bedrock agent definitions.
# Deploys after foundation; uses VPC and IAM from 00-foundation.

terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}
