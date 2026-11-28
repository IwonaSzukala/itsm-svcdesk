---
lab6_blast_radius:
  postmortem_action: {bug: ITSM-44, commit: b73458c18d6059d941c998f695bd7a9ec7087513}
---
<!-- ai-generated: 80% - Claude Code drafted the arithmetic and the prose from my deploy.config.yaml, my Lab 3 slo.md and the four saved practice runs; I chose the shadow-first design, the thresholds and the change classification, and checked every number against changes/ -->

# Blast radius

## Gate

**Baseline: `lab3: student`.** My Lab 3 `slo.md` (identical to the one in my accepted `lab3/v1`) sets availability at
99 % and latency at 99 % within 0.2 s over 28 days. Both fit Lab 6: the threshold is below 1 s, and my `kb-index`
profile keeps the stable build far under both budgets - the checker's `stable-vs-gate` advisory measured 0.17-0.25 %
5xx and 0.00-0.06 % of searches slower than 0.2 s over about 4,800 warm-up answers.

**Thresholds as burn rates.** Availability: `max_burn_rate: 5`, so a share above 5 x (1 - 0.99) = **5 %** fails a phase
- 20 to 30 times the floor of 0.17-0.25 %, and six times below the 30 % every errors candidate reaches. Latency:
`max_burn_rate: 10`, a threshold of 10 x 0.01 = **10 %** - over 150 times the floor of at most 0.06 %, three times below
a slow candidate's 30 %. I kept availability tighter than latency because its floor is the one that actually exists;
both stay inside R-09 (burn >= 1, threshold <= 20 %).

**How many searches before a verdict.** The gate counts from Prometheus counters, not from a `[5m]` rate: at every look
it subtracts the candidate's counters at its start from their value now, all four numbers read at one instant (a
second in the past), so every count is exact and the window is the candidate's whole life. A share is a verdict only
with enough bad searches behind it: at least **5 failures** and at least **10 slow searches**. At a 0.25 % floor the
chance of 5 failures among the ~1,000 searches an honest candidate answers over a whole promotion is about 1 in 100,000
(binomial), so the minimum counts, not the shares, are what keep the honest candidate safe. A bad candidate pays them
quickly: at 40 mirrored searches a second a 30 % errors candidate produces 5 failures in under half a second of
traffic, and the gate sees them at the next scrape (5 s) and look (2 s).

**The shadow first.** Before any user reaches the candidate, nginx mirrors every live search to it and throws the
answers away (weights 0/0/100). The shadow passes only after **200** candidate searches (`shadow.min_requests`) and at
least 10 s, so that slow searches - observed only when they complete, 1.2-2 s late - are counted. 200 is deliberately
above 120, the most searches a hang may answer: a hang can never pass the shadow by answering its quota.

**No data and the hang.** `or vector(0)` makes "no 5xx series" read as 0 failures, never as missing data. A real "no
data" (Prometheus not answering) is never a pass: after 15 s of it the gate rolls back. The hang is caught by an
**arrival check**: over the last 10 s the candidate must receive at least a quarter of the searches its weight
predicts, measured against the stable build's searches in the same window (ratio 1 in the shadow, w/(100 - w) in a
step), so the check works at any traffic level. A hang's searches stop arriving within 3 s of the mirror starting; the
check is judged from 15 s into a phase, and rolls back with "0 in the last 10 s against 401 on the stable build".

## Blast radius

Measured in the four saved practice runs (`changes/20261128T13*`, seed `practice`), against
`failures ~ c + R x w x q x D` with R = 40 searches a second:

| run | behaviour | outcome | measured blast radius | c | w (users) | q | D (s) | predicted |
|---|---|---|---|---|---|---|---|---|
| rc.1 | hang (stopped after 40 searches) | rolled back after 22.4 s | 0 | 0 | 0 (shadow) | 1 | ~17 | 0 |
| rc.2 | honest | promoted after 59.4 s | 5 | - | 0.10 then 0.50 | floor | - | about 0-5 (kb-index's own) |
| rc.3 | slow (35 % of searches over 0.2 s) | rolled back after 10.7 s | 0 | 10 | 0 (shadow) | 0.35 | ~7 | 0 |
| rc.4 | errors (43 % 5xx) | rolled back after 13.8 s | 0 | 5 | 0 (shadow) | 0.43 | ~7 | 0 |

**Why the bad runs cost nothing.** In the shadow the users' weight w is 0: every user request goes through nginx to
the stable build, and the failures the gate needs (c) are paid by mirrored copies nobody waits for. The formula's
second term, R x w x q x D, is then 0 whatever D is, and the first term is not a user-visible failure at all. That is
the point of the shadow, and Stretch 1's ceiling of 5 for a bad candidate holds with room to spare: no user request in
rc.1, rc.3 or rc.4 was answered by the candidate. D is dominated by the scrape interval (up to 5 s) and the look
interval (2 s); for the hang, by the 15 s the arrival check needs before it judges.

**The honest run's 5.** The candidate answered 1,040 user searches with 8 5xx; the stable build's 5xx share over the
same run predicted round(0.29 % x 1,040) = 3, so R-19 counts 8 - 3 = 5. Those are `kb-index`'s ordinary failures, a few
more than the estimate - noise in a floor measured on a few thousand answers, not something the release caused.

**What would push a run over 150.** A bad candidate reaching users: if one had passed the shadow and failed only at
10 %, it would cost c + 40 x 0.10 x q x D = 5 + 40 x 0.1 x 0.6 x 9 = about 27 at q = 0.6 and D = 9 s; the same at a first
step of 50 % about 115. A hang reaching the 10 % step would cost 40 x 0.1 x 1 x 17 = about 68 before the arrival check
fires - which is why the shadow requires more than 120 searches. A `[5m]` window or a gate that treats no data as
healthy would let a hang run to the deadline: 40 x 0.1 x 160 = 640.

## Change classification

**Standard change.** An unattended release through this procedure is pre-authorised, low risk and well understood:
the procedure is fixed in `deploy.sh` and `deploy.config.yaml`, under version control and reviewed before any run;
every candidate first answers mirrored copies of live searches whose answers nobody receives; the gate compares it
with my own Lab 3 SLO at every look; the stable build never stops serving, so a rollback is one admin API call; and
the evidence is four practice runs with blast radii 0, 5, 0, 0, plus twelve more runs on three other practice seeds
(p01, p05, p09) that all reached the right verdict (run with the version before commit `c9d2912`, which only changed
where a step starts counting its own searches). What is pre-authorised is the procedure, not the candidate.

**The autonomy ladder.** Starting the candidate at weight 0 is **closed-loop** - it is invisible to users and changes
nothing they get. Reading Prometheus (the build check and every look of the gate) is **read-only**. Every weight
change - into the shadow, each step, the promotion and the rollback - is **closed-loop**: the script decides from its
own readings and acts, because nobody can approve anything during a run (stdin is closed) and a rollback that waited
for a person would multiply D, and with it the blast radius, by minutes. Nothing is **approve-then-act** during the
run; the approval happens before it, as a review of any change to `deploy.config.yaml` or the gate.

**What would change it.** A new kind of change - a schema migration, an API change, a dependency upgrade the SLIs
cannot judge - or any edit to the plan or the thresholds would make it a **normal** change until the new procedure has
its own practice evidence. Outside a lab I would want a person to approve the plan's numbers (the steps, the
thresholds, the 200-search shadow) once, and to be paged - not asked - when the gate rolls back.

## Postmortem action

**The action item: ITSM-44** of my Lab 4 postmortem - "Add a feature-flag change annotation to the shop dashboard so
'what changed?' is answered at a glance" (type mitigate). The Lab 4 incident was three feature flags switched on at
once; the on-call saw the symptoms (checkout errors, ad latency) but nothing on any dashboard said that something had
just changed, so "what changed?" had to be answered by reconstructing the fault from metrics.

**What commit `b73458c` does.** It makes the release process itself announce every change it makes. Each closed-loop
action of `deploy.sh` - the candidate started, the shadow switched on, every weight change, the promotion or the
rollback - becomes an annotation in the shape of Grafana's annotation API (`time` in milliseconds, `tags: [release,
svcdesk, change]`, `text` naming the action and the candidate), written to `$RELEASE_RECORD_DIR/annotations.json`, and
the same events become a "What changed (ITSM-44)" timeline at the end of every `CHANGE.md`. The honest practice run's
record lists five such events, from "start svcdesk-canary with the candidate at weight 0" at 13:23:04Z to "set
weights 0/100/0 (promote)" at 13:24:02Z.

**Where it stops short.** The release stack has no Grafana, so the annotations are written as ready-to-post payloads
rather than posted; a production version would `POST /api/annotations` with a service-account token, and the same
hook would have to exist in the flag service that caused the Lab 4 incident, which this release process does not
touch.
