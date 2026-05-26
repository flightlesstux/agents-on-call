# Observability: CloudWatch dashboards, metrics, alarms, X-Ray tracing, structured logging configuration.
# Deployed last; aggregates signals from all prior modules.

terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}
