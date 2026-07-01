# Guardrails: input variables. Most of the policy content (denied topics,
# PII entity list, content filter set) is authored directly in main.tf, the
# same style 20-gateway-tools uses for its IAM policy documents: fixed
# platform behavior, not something a caller should be able to override
# per-apply. What is exposed here is the handful of knobs that legitimately
# vary by environment or need tuning without a code review of the whole
# policy block: messaging text, the tier, and the two contextual-grounding
# thresholds most likely to need adjustment against real traffic.

variable "aws_region" {
  description = "Region this state is applied against. Must match 00-foundation's, 10-agent-runtime's, and 20-gateway-tools' var.aws_region: Bedrock Guardrails resources are region-scoped, and an agent runtime in one region cannot attach a guardrail created in another."
  type        = string
  default     = "eu-west-1"
}

variable "platform_name" {
  description = "Short name prefixed onto every resource this module creates. Must match the other three modules' var.platform_name."
  type        = string
  default     = "agents-on-call"
}

variable "tier_name" {
  description = "STANDARD or CLASSIC. STANDARD (2025-06-24) improves detection of prompt and response variations and typos, supports up to 60 languages, and is what makes the PROMPT_ATTACK filter distinguish jailbreak attempts from prompt injection instead of scoring both the same way. Default STANDARD; there is no reason for this platform to run CLASSIC."
  type        = string
  default     = "STANDARD"

  validation {
    condition     = contains(["STANDARD", "CLASSIC"], var.tier_name)
    error_message = "tier_name must be STANDARD or CLASSIC."
  }
}

variable "blocked_input_messaging" {
  description = "Message returned to the caller when a guardrail blocks the input side of an invocation (a denied topic, a blocked PII entity, a detected prompt attack). Shown to whatever called the agent, human or supervisor agent, not silently swallowed."
  type        = string
  default     = "This request was blocked by a platform guardrail before reaching the model. If this looks like a false positive on a real incident, escalate to a human instead of retrying with rephrased text."
}

variable "blocked_outputs_messaging" {
  description = "Message returned when a guardrail blocks the output side of an invocation (contextual grounding failure, a denied topic surfacing in the response, an output-side content filter hit)."
  type        = string
  default     = "The model's response was blocked by a platform guardrail before being returned. This can mean the response was not grounded in the tool output it was supposed to answer from; treat this as a diagnosis to redo, not to retry blindly."
}

variable "prompt_attack_input_strength" {
  description = "Sensitivity of the PROMPT_ATTACK content filter's input evaluation: NONE, LOW, MEDIUM, or HIGH. Default HIGH: this platform's tools feed the model third-party text (log lines, alarm descriptions) an attacker can shape, the exact scenario this filter exists for, so the default favors catching more attacks over minimizing false positives. See this part's post for the false-positive trade-off before lowering this in production."
  type        = string
  default     = "HIGH"

  validation {
    condition     = contains(["NONE", "LOW", "MEDIUM", "HIGH"], var.prompt_attack_input_strength)
    error_message = "prompt_attack_input_strength must be NONE, LOW, MEDIUM, or HIGH."
  }
}

variable "grounding_threshold" {
  description = "Minimum contextual-grounding score (0.0 to 1.0) a response must clear against the source content (tool output, knowledge base passages) it was supposed to be grounded in. Below this, the guardrail blocks the response as unsupported by evidence. Default 0.75; tune down only after measuring real false-positive rate against real incident traffic, not before."
  type        = number
  default     = 0.75

  validation {
    condition     = var.grounding_threshold >= 0 && var.grounding_threshold <= 1
    error_message = "grounding_threshold must be between 0.0 and 1.0."
  }
}

variable "relevance_threshold" {
  description = "Minimum relevance score (0.0 to 1.0) a response must clear against the question or prompt it was answering. A weaker signal than grounding_threshold, still worth enforcing for a diagnosis a human will act on. Default 0.75."
  type        = number
  default     = 0.75

  validation {
    condition     = var.relevance_threshold >= 0 && var.relevance_threshold <= 1
    error_message = "relevance_threshold must be between 0.0 and 1.0."
  }
}

variable "tags" {
  description = "Tags applied to every resource this module creates. Should include the same cost-allocation key used in the other three modules, though Guardrails' own per-unit pricing (text units, not compute time) means this module's cost signal reads differently in Cost Explorer than the Lambda- and Runtime-based ones."
  type        = map(string)
  default = {
    Project = "agents-on-call"
  }
}
