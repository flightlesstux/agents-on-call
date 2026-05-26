# Foundation: VPC, IAM roles, Bedrock model access, basic networking.
# Deployed first; provides the base infrastructure for agent runtimes.

terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}
