# Gateway and Tools: Lambda-based MCP gateway that enforces read-only default via allowlists.
# Sits between agents and external systems; routes requests, applies policies, logs access.

terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}
