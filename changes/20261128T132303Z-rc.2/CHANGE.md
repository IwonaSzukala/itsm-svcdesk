---
lab6_change:
  id: CHG-20261128T132303Z
  candidate: "itsmlab.local/lab6-candidate:88049a79430e"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "Caddy weights back to 100/0/0 in one admin API call; svcdesk-stable (2.0.0) keeps running and serving throughout, so a rollback needs no restart and no new deploy"
  started: 2026-11-28T13:23:03Z
  finished: 2026-11-28T13:24:02Z
  outcome: promoted
  reason: "the candidate passed the shadow and every step: the shadow passed: 200 searches in the phase, 5xx 0.2538071066 %, slow 0 % after 11 s; step 1 at 10 % passed: 81 searches in the phase, 5xx 0.3418803419 %, slow 0 % after 26 s; step 2 at 50 % passed: 200 searches in the phase, 5xx 0.4439511654 %, slow 0 % after 16 s"
  actions:
    - {at: 2026-11-28T13:23:04Z, action: "start svcdesk-canary with the candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-11-28T13:23:05Z, action: "read svcdesk_build_info from Prometheus until the candidate was scraped", autonomy: read-only}
    - {at: 2026-11-28T13:23:05Z, action: "set weights 0/0/100 (stable/canary/shadow) for the shadow", autonomy: closed-loop}
    - {at: 2026-11-28T13:23:18Z, action: "read the candidate's SLIs and arrival rate from Prometheus, 6 looks during the shadow", autonomy: read-only}
    - {at: 2026-11-28T13:23:18Z, action: "set weights 90/10/0 (stable/canary/shadow) for step 1 at 10 %", autonomy: closed-loop}
    - {at: 2026-11-28T13:23:45Z, action: "read the candidate's SLIs and arrival rate from Prometheus, 13 looks during step 1 at 10 %", autonomy: read-only}
    - {at: 2026-11-28T13:23:45Z, action: "set weights 50/50/0 (stable/canary/shadow) for step 2 at 50 %", autonomy: closed-loop}
    - {at: 2026-11-28T13:24:02Z, action: "read the candidate's SLIs and arrival rate from Prometheus, 8 looks during step 2 at 50 %", autonomy: read-only}
    - {at: 2026-11-28T13:24:02Z, action: "set weights 0/100/0 (promote: the candidate serves every request)", autonomy: closed-loop}
---
# Change record

This run: candidate `itsmlab.local/lab6-candidate:88049a79430e`; gate thresholds 5 % 5xx and 10 % slower than
0.2 s; shadow until 200 mirrored searches, then steps 10 50 %.
Gate summary: the shadow passed: 200 searches in the phase, 5xx 0.2538071066 %, slow 0 % after 11 s; step 1 at 10 % passed: 81 searches in the phase, 5xx 0.3418803419 %, slow 0 % after 26 s; step 2 at 50 % passed: 200 searches in the phase, 5xx 0.4439511654 %, slow 0 % after 16 s; .

## Why this change type

Standard. The procedure is the same every time and nobody decides during it: the candidate first answers mirrored
copies of live searches whose answers are thrown away, then 10 % and 50 % of users, and an automatic gate compares it
with the SLO of Lab 3 at every look. What is pre-authorised is the procedure, not the candidate: a candidate that
fails the gate never gets more traffic, and the stable build never stops. The evidence is the four practice runs
committed under `changes/` and their blast radii in BLAST-RADIUS.md. It would become a normal change if the plan
changed (a first step above 20 %, no shadow), if the gate had to be bypassed, or for a candidate that changes the data
or the API rather than the code path; an emergency change would skip the shadow and the 10 % step, accepting a blast
radius bounded only by the 50 % step.

## Risk and what bounds it

Low. While the candidate is in the shadow no user request reaches it: users get 2.0.0 through nginx, so a bad
candidate caught there costs nothing beyond kb-index's own failures. A candidate that passed the shadow and then went
bad at 10 % would cost about c + 40 x 0.10 x q x D: with c = 5 failed searches, q = 1 and a reaction of D = 12 s, about
53 requests, against the ceiling of 150. What stops it: a 5xx share above 5 % with at least 5
failures, a slow share above 10 % with at least 10 slow searches, searches arriving at less
than a quarter of the rate their weight predicts, and the deadline of 160 s. What is not bounded: a defect the
two SLIs cannot see (a wrong answer with status 200 and a fast latency).

## What changed (ITSM-44)

Every change this run made to what users get, as annotations (also in annotations.json, ready for Grafana):

- 2026-11-28T13:23:04Z start svcdesk-canary with the candidate at weight 0 (candidate itsmlab.local/lab6-candidate:88049a79430e)
- 2026-11-28T13:23:05Z set weights 0/0/100 (stable/canary/shadow) for the shadow (candidate itsmlab.local/lab6-candidate:88049a79430e)
- 2026-11-28T13:23:18Z set weights 90/10/0 (stable/canary/shadow) for step 1 at 10 % (candidate itsmlab.local/lab6-candidate:88049a79430e)
- 2026-11-28T13:23:45Z set weights 50/50/0 (stable/canary/shadow) for step 2 at 50 % (candidate itsmlab.local/lab6-candidate:88049a79430e)
- 2026-11-28T13:24:02Z set weights 0/100/0 (promote: the candidate serves every request) (candidate itsmlab.local/lab6-candidate:88049a79430e)
