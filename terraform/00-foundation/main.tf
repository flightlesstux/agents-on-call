# Foundation: providers, org lookups, spoke IAM roles, and per-agent Bedrock
# inference profiles. Deployed first; everything else in this repo assumes
# ops-readonly, ops-mutate, and the inference profiles below already exist.
#
# Provider version floor: 6.47.0, the last aws provider release that shipped
# before this part's publish date. See the fact table entry for the Cedar
# policy-engine list resource, released in that same 6.47.0 line.

terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.47.0, < 7.0.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = var.tags
  }
}

# ---------------------------------------------------------------------------
# Organization lookups
# ---------------------------------------------------------------------------
# aws_organizations_organization returns basic org metadata from any member
# account; the full accounts list is populated only when Terraform runs in
# the management account or a delegated administrator. Here the lookup runs
# from the ops-tooling account and is used for output and reference only,
# not to enumerate spokes. Spoke onboarding is a separate pipeline, see the
# module block comment below.
data "aws_organizations_organization" "this" {}

data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

# ---------------------------------------------------------------------------
# Spoke IAM roles
# ---------------------------------------------------------------------------
# ops-readonly and ops-mutate are created IN EACH SPOKE ACCOUNT, not in
# ops-tooling. This module is meant to be applied once per spoke, with that
# spoke account's own provider. A provider alias per account works for a
# handful of spokes; at roughly 30 accounts this runs from a per-account
# pipeline instead, for example a Landing Zone Account Factory customization
# or one Terraform Cloud workspace per account, so a single root module
# never needs credentials for every spoke at once.
#
# This root module instantiates the module once against the default
# provider, so the example stays runnable with `terraform validate` and
# `terraform plan` against a single account. Point the provider at a
# spoke-specific alias when wiring up the real multi-account pipeline.
module "spoke_roles" {
  source = "./modules/spoke-roles"

  # providers = { aws = aws.spoke }  # real deploys pass a spoke-account provider alias; the default keeps this example single-account runnable

  spoke_account_id       = var.spoke_account_id
  ops_tooling_account_id = var.ops_tooling_account_id

  ops_readonly_assumer_role_arns = var.ops_readonly_assumer_role_arns
  ops_mutate_assumer_role_arn    = var.ops_mutate_assumer_role_arn

  external_id = var.external_id

  allowed_ssm_automation_document_arns = var.allowed_ssm_automation_document_arns

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Bedrock model access
# ---------------------------------------------------------------------------
# There is no Terraform resource for Bedrock foundation model access.
# Granting a model to an account is a manual step (Bedrock console, "Model
# access", or the equivalent one-off API call) that triggers an EULA
# acceptance workflow AWS processes asynchronously. It is not instant and it
# is not idempotent infrastructure, so it cannot be declared here the way an
# IAM role or an inference profile can.
#
# Practical effect on this project: request model access for every model
# referenced in var.agents, in every region the matching cross-region
# inference profile can route to, before the first `terraform apply` below,
# not after. A missing entitlement in one region of a multi-region profile
# fails invocations routed to that region only, not the whole profile,
# which makes the failure look intermittent instead of a plain missing
# grant, and it is the single most common reason a first apply in this repo
# "works" but the first agent invocation does not.

# ---------------------------------------------------------------------------
# Cross-region inference profiles
# ---------------------------------------------------------------------------
# System-defined cross-region profiles (for example
# "us.anthropic.claude-3-5-sonnet-20241022-v2:0") are AWS-managed: nothing to
# create for the profile itself once cross-region inference is available in
# a region. What Terraform manages here is an APPLICATION inference
# profile per agent: a user-defined wrapper around a system-defined profile
# so invocations can be tagged and cost-allocated per agent instead of
# pooled under one shared profile ARN.
resource "aws_bedrock_inference_profile" "agent" {
  for_each = var.agents

  name        = "${var.platform_name}-${each.key}"
  description = "Application inference profile for the ${each.key} agent, tagged for per-agent cost allocation."

  model_source {
    # copy_from targets the system-defined cross-region profile ARN, not a
    # raw foundation-model ARN, so calls route across that profile's
    # configured region set instead of a single region.
    copy_from = each.value.cross_region_profile_arn
  }

  tags = merge(var.tags, {
    Agent = each.key
  })
}
