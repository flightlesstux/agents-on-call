"""Supervisor agent: orchestrates incident response by routing to specialist agents.

Receives incident context, decides whether to engage triage, runbook, or cost specialist,
aggregates their findings, and surfaces a decision tree to the on-call human via Slack.
All actions that mutate state (e.g., approve remediation) require human approval.
"""
