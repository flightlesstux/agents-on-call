# Observability: exported values. The Bedrock invocation-log bucket and the
# platform-alerts SNS topic are the two other modules or a future part are
# most likely to need: 20-gateway-tools' Slack integration could subscribe
# to platform_alerts_topic_arn directly instead of this module's own
# log-only notifier Lambda, and an auditor pulling raw prompts needs
# bedrock_invocation_logs_bucket_name, not this module's Terraform state.

output "bedrock_invocation_logs_bucket_name" {
  description = "S3 bucket holding raw Bedrock invocation logs (full prompts and completions, subject to var.enable_bedrock_text_data_delivery). This is the audit trail this part's post argues for: every model call, in full, independent of whatever a trace or a dashboard chose to sample."
  value       = aws_s3_bucket.bedrock_invocation_logs.id
}

output "bedrock_invocation_logs_bucket_arn" {
  description = "ARN of the same bucket, for a future module's IAM policy that needs read access (an auditor role, a log-analysis pipeline) without duplicating the bucket_policy statement above."
  value       = aws_s3_bucket.bedrock_invocation_logs.arn
}

output "bedrock_invocation_logs_log_group_name" {
  description = "CloudWatch Logs group receiving the same invocation records in near-real-time, for Logs Insights queries during an active incident review rather than a batch pull from S3."
  value       = aws_cloudwatch_log_group.bedrock_invocation_logs.name
}

output "platform_alerts_topic_arn" {
  description = "SNS topic every Budget notification, Cost Anomaly Detection alert, and per-agent CloudWatch alarm in this module publishes to. A future Slack-forwarding change (see lambda/notifier/handler.py's module docstring) subscribes here instead of this module growing a second alert path."
  value       = aws_sns_topic.platform_alerts.arn
}

output "notifier_lambda_arn" {
  description = "ARN of the observability-notify Lambda subscribed to platform_alerts_topic_arn."
  value       = aws_lambda_function.notifier.arn
}

output "notifier_dlq_arn" {
  description = "ARN of the SQS dead-letter queue behind the notifier Lambda's async SNS invocation. A non-empty queue here means an alert failed to process after Lambda's retries ran out; alarming on ApproximateNumberOfMessagesVisible on this queue is the natural next hardening step, not implemented here to avoid a dashboard that alarms on its own alarming pipeline three layers deep."
  value       = aws_sqs_queue.notifier_dlq.arn
}

output "agent_dashboard_names" {
  description = "Map of agent name to its CloudWatch dashboard name, for constructing console URLs or for a README table listing each agent's dashboard."
  value       = { for name, dashboard in aws_cloudwatch_dashboard.agent : name => dashboard.dashboard_name }
}

output "cost_anomaly_monitor_arn" {
  description = "ARN of the platform-wide Cost Anomaly Detection monitor, in case a later part adds a second, more targeted monitor (per-agent, for example) that should coexist with this one rather than replace it."
  value       = aws_ce_anomaly_monitor.platform.arn
}
