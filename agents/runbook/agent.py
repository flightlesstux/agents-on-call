"""Runbook agent: executes playbooks and orchestrates remediations.

Takes supervisor direction and applies standard playbooks (restart service, scale up,
failover, etc.). All mutations require human approval via gateway. Reports execution
status and outcomes back to supervisor.
"""
