# Token Budgeting and Sizing Model

Filled in by Part 7 of the series (`agents-on-call-part-7-sizing-token-math`).

This is the worked spreadsheet behind that post: alarm volume, per-round token math, quota
ceilings, provisioned throughput break-even, prompt caching, and the platform's monthly bill.
Every dollar figure in the post traces back to a row in this file. Re-run it with your own
numbers before trusting it against a real account; the shape of the math is the deliverable,
not the specific totals.

## How to read this file

Two kinds of numbers appear below, and they are labeled every time so neither gets mistaken
for the other:

- **Sourced constants**: pulled from `docs/superpowers/research/2026-07-16-agents-on-call-facts.md`
  (the series fact table), each with the fact table's own source. These are real AWS prices
  and mechanics as of this series' write date.
- **Declared placeholder inputs**: this series never pins the platform to one specific Bedrock
  model, so no fact table row exists for a per-token model price or a Provisioned Throughput
  Model Unit's exact throughput ceiling. Those get a stand-in value, marked *(placeholder, not
  an AWS-published number)* everywhere they appear. Swap in your model's live Bedrock pricing
  page before using this for a real budget.

## Sourced constants (from the fact table)

| Constant | Value | Fact table row |
|---|---|---|
| AgentCore Runtime compute | $0.0895 / vCPU-hour, $0.00945 / GB-hour, 1-second billing minimum, 128MB minimum memory, idle CPU (waiting on the model or a tool) not charged | Part 3 / Part 7 |
| AgentCore Gateway | $0.005 / 1,000 API invocations (ListTools, InvokeTool, Ping); $0.025 / 1,000 Search invocations; $0.02 / 100 tools indexed per month | Part 4 |
| AgentCore Memory, short-term | $0.25 / 1,000 `CreateEvent` calls | Part 5 |
| AgentCore Memory, long-term | $0.75 / 1,000 records/month (built-in auto-extraction); $0.25 / 1,000 records/month (override or self-managed strategy) | Part 5 |
| AgentCore Memory, retrieval | $0.50 / 1,000 `RetrieveMemoryRecords` calls, same rate regardless of strategy | Part 5 |
| AgentCore Identity | Free when brokered through Runtime or Gateway (this platform's only path) | Part 5 |
| Guardrails, content filters | $0.15 / 1,000 text units | Part 6 |
| Guardrails, denied topics | $0.15 / 1,000 text units | Part 6 |
| Guardrails, PII / contextual grounding | $0.10 / 1,000 text units | Part 6 |
| Guardrails, word filters | Free | Part 6 |
| Prompt caching, cache read | 90% discount vs. the uncached input token price | Part 7 |
| Prompt caching, cache write | 1.25x the uncached input token price, no separate write fee | Part 7 |
| Cross-region inference | No routing surcharge, billed at the source region's per-token rate | Part 2 / Part 7 |
| Bedrock quotas, `bedrock-runtime` | TPM counts input+output tokens against one per-model quota; RPM is model-specific, some top-tier models carry no RPM quota at all, governed by tokens alone | Part 7 |
| Bedrock quotas, `bedrock-mantle` | Separate input/output token quotas, no RPM quota at all; self-service increase requests cover this endpoint as of 2026-05-27 | Part 7 |
| Provisioned Throughput billing | Hourly by Model Unit (MU); rate depends on model, MU count, and commitment length (no-commit, 1-month, 6-month, longer = cheaper hourly rate) | Part 7 |
| Provisioned Throughput, what an MU buys | A fixed input tokens/minute and output tokens/minute ceiling across all requests to that model | Part 7 |

## Declared placeholder inputs (not AWS-published facts)

| Placeholder | Value used below | Why |
|---|---|---|
| `I`, on-demand input price | $0.003 / 1,000 tokens | Stand-in for a mid-tier Bedrock model's list price. Replace with your model's live rate. |
| `O`, on-demand output price | $0.015 / 1,000 tokens | Same. A 5:1 output:input ratio is typical of the model class this platform targets, not an AWS commitment. |
| `T_in`, MU input ceiling | 200,000 tokens/minute | AWS does not publish per-model MU throughput; this is an illustrative round number. Real MU throughput is model-specific and requires a support ticket or a benchmark to pin down. |
| `T_out`, MU output ceiling | 100,000 tokens/minute | Same caveat. |
| `P`, PT hourly rate | $21.60 / MU-hour, no-commit | Illustrative; PT pricing is model- and commitment-specific and must come from the live console. |
| Text-unit approximation | ~4 characters per token, 1 text unit = 1,000 characters | A common rough heuristic for converting a token count to Guardrails' "text unit" billing dimension, not an AWS-published conversion. |

## Scenario assumptions

Alarm volume comes from Part 1's toil inventory: **40 pages a week**, unevenly spread across
~30 accounts. This model splits that into two investigation depths:

| Depth | Share | Volume/week | Tool-calling rounds |
|---|---|---|---|
| Shallow (resolves without escalation) | 70% | 28 | 3 |
| Deep (multi-account, multi-tool) | 30% | 12 | 8 |

28 + 12 = 40, matching Part 1's weekly figure exactly.

**Per-round token model.** Bedrock's Converse API has no server-side conversation state: every
round resends the full transcript so far. That means input tokens grow with every round, not
just output. The declared per-round building blocks:

| Element | Tokens | Notes |
|---|---|---|
| Static prefix `S` (system prompt, tool schemas, guardrail config) | 1,800 | Identical every round, every incident. Cacheable across rounds (see prompt caching, below). |
| Initial alarm payload | 400 | CloudWatch alarm metadata handed to the agent at round 1. |
| Assistant tool-call output, per round | 150 | The agent's own turn: reasoning plus a tool call. |
| Tool result appended to context, per round | 350 | What comes back from cloudwatch-read / logs-read / cost-read. |
| Final synthesis output (last round only) | 300 | Diagnosis plus proposed action, replaces the tool-call output on the last round. |

Round `r`'s input size: `input(r) = S + 400 + 500*(r-1)`, where 500 = 150 + 350 is the
per-round increment (the previous round's output plus its tool result, both now part of the
resent transcript).

## Token math worked example

### Shallow investigation (N=3)

| Round | Input tokens | Output tokens |
|---|---|---|
| 1 | 2,200 | 150 |
| 2 | 2,700 | 150 |
| 3 | 3,200 | 300 (synthesis) |
| **Total** | **8,100** | **600** |

Total per shallow incident: **8,700 tokens**.

### Deep investigation (N=8)

| Round | Input tokens | Output tokens |
|---|---|---|
| 1 | 2,200 | 150 |
| 2 | 2,700 | 150 |
| 3 | 3,200 | 150 |
| 4 | 3,700 | 150 |
| 5 | 4,200 | 150 |
| 6 | 4,700 | 150 |
| 7 | 5,200 | 150 |
| 8 | 5,700 | 300 (synthesis) |
| **Total** | **31,600** | **1,350** |

Total per deep incident: **32,950 tokens**, roughly 3.8x a shallow incident despite covering
under 3x the rounds. That's the resend penalty: input tokens grow quadratically in the number
of rounds (`total_input(N) = N*(S+400) + 500*N*(N-1)/2`), not linearly, because every round
re-pays for every prior round's content.

### Weekly and monthly triage-agent totals

| | Shallow (28/week) | Deep (12/week) | Total |
|---|---|---|---|
| Input tokens/week | 226,800 | 379,200 | 606,000 |
| Output tokens/week | 16,800 | 16,200 | 33,000 |
| Total tokens/week | 243,600 | 395,400 | **639,000** |

Monthly (using 52 weeks / 12 months = 4.33 weeks/month): **2,769,000 tokens/month** for the
triage agent alone (2,626,000 input, 143,000 output).

## The rest of the platform

The same round-based math extends to the other three agents, with different static prefixes
and round counts. The runbook and cost-sweep per-run figures round the raw formula result
(7,150 and 12,550) up to the nearest 50 and 500 respectively as estimation headroom; every
aggregate below uses the rounded figures, so the totals stay reproducible from this table:

| Agent | Runs/week | Rounds/run | Static prefix | Tokens/run | Tokens/week |
|---|---|---|---|---|---|
| Runbook execution | 6 (a subset of deep investigations that draft a mutation proposal) | 2 | 2,700 (adds a ~900-token Knowledge Base runbook chunk) | 7,200 | 43,200 |
| Cost sweep (daily, EventBridge Scheduler) | 7 | 4 | 1,800 | 13,050 | 91,350 |
| Supervisor (dispatch + escalation handoff + daily cost-report ack) | 53 (40 dispatch + 6 escalation + 7 ack) | 1 each | 1,800 | ~2,100-2,250 | 118,900 |

Platform-wide weekly total: **892,450 tokens** (842,900 input, 49,550 output).
Platform-wide monthly total: **~3,867,283 tokens** (~3,652,567 input, ~214,717 output).

## Burst profile: incidents vs. the daily cost sweep

The cost agent's volume above is smooth by design: one scheduled run a day, off-hours, never
overlapping an incident. The triage agent's volume is not. 40 alarms/week averages to about
**60 input tokens/minute** if spread perfectly evenly (606,000 tokens / 10,080 minutes/week),
but alarms correlate: a single upstream failure can fan out to several alarms firing within
the same few minutes, each spinning up its own triage session.

Eight correlated alarms hitting round 1 simultaneously is 8 x 2,200 = **17,600 input tokens
in that one minute** from triage alone, before the supervisor's own dispatch calls are added,
roughly **290x** the smoothed average. Quota and Provisioned Throughput sizing has to be built
against that peak, not the weekly average this document leads with. Averages tell you the
monthly bill; peaks tell you whether the account throttles during the exact ten minutes an
outage is underway.

## Provisioned Throughput break-even

An MU buys a fixed input and output tokens/minute ceiling for a flat hourly rate, billed
whether or not it's used. Break-even is the utilization fraction at which the flat PT cost
equals what the same volume would have cost on-demand.

```
max_monthly_input  = T_in  * 60 * 730         # 730 = hours in an average month (24*365/12)
max_monthly_output = T_out * 60 * 730

on_demand_equiv_cost = (max_monthly_input  / 1000) * I
                      + (max_monthly_output / 1000) * O

pt_monthly_cost = P * 730

break_even_utilization = pt_monthly_cost / on_demand_equiv_cost
```

Plugging in the placeholder values (`T_in=200,000`, `T_out=100,000`, `I=$0.003`, `O=$0.015`,
`P=$21.60`):

- Max monthly input at 100% MU utilization: 8,760,000,000 tokens -> $26,280 on-demand-equivalent
- Max monthly output at 100% MU utilization: 4,380,000,000 tokens -> $65,700 on-demand-equivalent
- On-demand-equivalent cost of 100% utilization: **$91,980/month**
- PT monthly cost (1 MU, no-commit): $21.60 x 730 = **$15,768/month**
- **Break-even utilization: 15,768 / 91,980 = 17.14%**

Once sustained utilization of that MU's ceiling passes ~17%, PT is cheaper than on-demand.
Below it, on-demand wins. The word doing the work is *sustained*: this is a monthly-average
calculation, and it assumes the ceiling is being pushed against continuously, not in the
occasional 17,600-token minute from the burst example above.

### Why this platform is nowhere near that break-even

This platform's actual monthly input volume (~3,652,567 tokens) against that same MU's
monthly input ceiling (8,760,000,000 tokens) is a utilization of **0.042%**, about **411x**
below the 17.14% break-even point. Buying one MU of Provisioned Throughput on day one, as Part
1 explicitly deferred and Part 2 flagged as the wrong move without this math, would cost
$15,768/month against a workload whose entire on-demand model bill comes to about $14/month.
PT only starts to make sense once sustained traffic is two to three orders of magnitude higher
than this platform's current alarm volume, and the only honest way to know when that threshold
is crossed is to keep measuring, not to guess a commitment level up front.

## Prompt caching effect on the math

Caching lets the growing per-round transcript from the token math section be split into a
cached prefix (read at a 90% discount) plus new content (written at a 1.25x multiplier, no
separate fee beyond that). Applied round-by-round: round 1 writes its full input to cache;
every later round reads the entire previous round's input at 10% of the normal price and only
pays full-plus-25% on the newly appended 500 tokens.

```
billing_input(1) = input(1) * 1.25
billing_input(r) = input(r-1) * 0.10 + 500 * 1.25         # for r >= 2
```

### Shallow (N=3)

| Round | Billing-equivalent input |
|---|---|
| 1 | 2,750 |
| 2 | 845 |
| 3 | 895 |
| **Total** | **4,490** (vs. 8,100 uncached, a 44.6% reduction) |

### Deep (N=8)

| Round | Billing-equivalent input |
|---|---|
| 1 | 2,750 |
| 2 | 845 |
| 3 | 895 |
| 4 | 945 |
| 5 | 995 |
| 6 | 1,045 |
| 7 | 1,095 |
| 8 | 1,145 |
| **Total** | **9,715** (vs. 31,600 uncached, a 69.3% reduction) |

The deeper the investigation, the more caching saves, because the resend penalty it is
cancelling out compounds with every extra round. Per-incident total cost (input + output,
output is unaffected by caching):

| | No caching | With caching | Reduction |
|---|---|---|---|
| Shallow incident | $0.0333 | $0.0225 | 32.5% |
| Deep incident | $0.1151 | $0.0494 | 57.1% |

Applied to the triage agent's full weekly mix (28 shallow + 12 deep), weekly input tokens drop
from 606,000 to 242,300, a 60.0% reduction, and the triage agent's monthly model cost drops
from **$10.02 to $5.29**, a $4.73/month saving (47.2%). The same caching mechanism applies to
the runbook and cost-sweep agents' own multi-round loops; this document only carries the full
recomputation for triage, since it's the highest-volume, highest-round-count agent and the one
where the effect is largest.

## Monthly cost model for the whole platform

All figures below are monthly, using the platform-wide token totals derived above and the
sourced constants from the top of this document.

| Category | No caching | Triage caching applied | Source |
|---|---|---|---|
| Model tokens (all 4 agents) | $14.18 | $9.45 | Placeholder `I`/`O` above |
| AgentCore Runtime compute | $0.05 | $0.05 | Sourced: $0.0895/vCPU-hr, $0.00945/GB-hr |
| AgentCore Gateway | $0.004 | $0.004 | Sourced: $0.005/1,000 invocations, $0.02/100 tools/month |
| AgentCore Memory | $0.35 | $0.35 | Sourced: $0.25/$0.75/$0.50 per 1,000, by category |
| Bedrock Guardrails | $6.19 | $6.19 | Sourced: $0.15+$0.15+$0.10 per 1,000 text units |
| AgentCore Identity | $0.00 | $0.00 | Sourced: free via Runtime/Gateway |
| **Total** | **$20.76** | **$16.03** | |

Two things worth sitting with in that table. First, Runtime, Gateway, and Memory are all
rounding errors at this volume: AgentCore's per-second billing and no-charge-for-idle-time
mean the managed infrastructure essentially costs nothing until concurrency and session
duration climb by orders of magnitude. Second, Guardrails is not a rounding error: at 30% of
the no-caching total (and 39% once caching shrinks the model line), it is the second largest
cost category on the platform, ahead of Runtime, Gateway, and Memory combined by roughly 15x.
A sizing exercise that stops at "how many tokens does the model see" misses a third of the
bill.

### Re-running this with your own numbers

1. Replace `I`, `O`, `T_in`, `T_out`, and `P` with your model's live Bedrock pricing page and,
   for PT, a support-ticket or benchmark-derived MU throughput figure. Nothing else in this
   document should be treated as a fact until that swap happens.
2. Replace the alarm volume, depth split, and round counts with your own on-call data. Part 1's
   40-pages-a-week figure and this document's 70/30 depth split are this specific fictional
   company's numbers, not a benchmark.
3. Re-run the per-round token estimates against your actual tool payloads. 350 tokens for a
   tool result is a placeholder; a CloudWatch metric dump or a log excerpt can easily be 5 to
   10x that, which changes every downstream number in this file proportionally.
4. Recompute the PT break-even and caching sections last, since both depend on every number
   above them.
