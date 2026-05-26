"""Cost optimizer agent: identifies cost-saving opportunities in affected systems.

When an incident escalates costs (e.g., auto-scaled workload), this agent analyzes
spend patterns, proposes optimizations (spot fleet, resource deprovisioning, rightsizing),
and reports recommendations to the supervisor. Read-only; optimizations require approval.
"""
