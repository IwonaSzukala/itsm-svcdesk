#!/usr/bin/env bash
# ai-generated: 80% - the plumbing is the course's skeleton; Claude Code wrote the shadow phase, the gate loop and the record from my design (thresholds, minimum bad counts, the arrival check for the hang), I reviewed it against practice runs
#
# deploy.sh - a weighted canary with a shadow phase and an automated analysis gate (RELEASE-SPEC.md R-12 to R-29).
#
# The plan: the candidate starts at weight 0; nginx mirrors every live search to it while users get 2.0.0 only
# (the shadow, Stretch 1); then it takes the weights of deploy.config.yaml's steps. At every look the gate reads the
# candidate's 5xx share and its share slower than the SLO threshold since it started, and the rate its searches
# arrive at against the stable build's: a share above max_burn_rate x (1 - objective) with enough bad searches, or a
# candidate whose searches stop arriving (the hang), rolls back at once.
#
#   ./deploy.sh <candidate image reference>          # e.g. ghcr.io/swasik/svcdesk-v2-seeded:2.1.0-rc.1
#
# Exit status (R-15): 0 = promoted, 3 = rolled back; 1 = the script failed (a run without an outcome).
#
# Run by the course (itsmlab release 6, itsmlab verify 6, the grader): inside the checker image, on your stack's
# network, with stdin at end-of-file and every variable of R-13 set. Run by hand: on your machine against the stack
# you started with `docker compose -f release/compose.yml up -d --wait`, with the defaults below. By hand it needs
# bash 4 or newer, curl, jq, yq v4 (https://github.com/mikefarah/yq) and docker with Compose v2, as the checker
# image has; nothing else. It never reads stdin: nobody is there to answer (R-12).
set -euo pipefail

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "deploy.sh: needs bash 4 or newer (macOS ships 3.2: brew install bash, or run it with itsmlab release 6)" >&2
  exit 1
fi

# --- arguments ----------------------------------------------------------------------------------------------------
if [[ $# -ne 1 || -z ${1:-} || $1 == -* ]]; then
  echo "usage: ./deploy.sh <candidate image reference>" >&2
  exit 1
fi
CANDIDATE=$1                               # the reference exactly as given: it goes into CHANGE.md verbatim (R-25)

# --- environment (R-13); the defaults are for running by hand -----------------------------------------------------
# COMPOSE_FILE: the course sets your stack plus its override; use `docker compose` without -f and -p.
export COMPOSE_FILE=${COMPOSE_FILE:-release/compose.yml}
# COMPOSE_PROJECT_NAME: the course sets it. Unset, Compose takes `name:` from release/compose.yml (svcdesk-release
# in the template), which is the project `docker compose -f release/compose.yml up` started. Leave it unset by hand
# unless you started the stack with -p.
# PROMETHEUS_URL: the course sets http://prometheus:9090. By hand: the port release/compose.yml publishes.
PROMETHEUS_URL=${PROMETHEUS_URL:-http://127.0.0.1:${PROMETHEUS_PORT:-9090}}
# CADDY_ADMIN_URL: the course sets http://edge:2019. By hand it is unset, because the template does not publish the
# admin API on your machine (and should not: it can reconfigure the proxy). Unset, every admin call runs curl
# INSIDE the edge container, `docker compose exec -T edge curl http://127.0.0.1:2019/...`: the same API, reached
# from where it listens. Set it yourself only if you publish the port on loopback and point it there.
CADDY_ADMIN_URL=${CADDY_ADMIN_URL:-}
CADDY_SERVICE=${CADDY_SERVICE:-edge}       # the compose service that runs caddy:2.11.4 (exec mode only)
# RELEASE_RECORD_DIR: the course gives an empty directory per run. By hand: a new temporary directory, printed at
# the end (never under changes/: that is for the four runs `itsmlab verify 6 --save` records, R-26).
if [[ -z ${RELEASE_RECORD_DIR:-} ]]; then
  RELEASE_RECORD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lab6-change.XXXXXX")
fi
RELEASE_STRATEGY=${RELEASE_STRATEGY:-canary}   # canary, or flag in Stretch 2's runs (R-31)
CONFIG_FILE=${CONFIG_FILE:-deploy.config.yaml}

# --- logging and time -----------------------------------------------------------------------------------------------
# Everything the script says goes to stderr, so that helpers can print values on stdout for $(...). The course keeps
# both streams as run.log (R-26): say what you read and what you decided, with the numbers.
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }        # ISO 8601 UTC with Z (R-23)
now_s() { date -u +%s; }
STARTED=$(now_utc)
STARTED_S=$(now_s)
elapsed_s() { echo $(( $(now_s) - STARTED_S )); }

# calc <expression>: floating-point arithmetic, which bash does not have.   calc '10 * (1 - 0.995)'  ->  0.05
calc() { awk "BEGIN { printf \"%.10g\n\", ($1) }"; }
# check <condition>: true when the awk condition holds.                     if check "$share > $threshold"; then ...
check() { awk "BEGIN { exit !($1) }"; }

# dur_seconds <Prometheus duration>: 45s -> 45, 1m30s -> 90, 500ms -> 0.5 (R-07: durations are Prometheus durations)
dur_seconds() {
  local d=$1 total=0 n u
  [[ $d =~ ^([0-9]+(ms|s|m|h|d|w|y))+$ ]] || die "not a Prometheus duration: '$d'"
  while [[ $d =~ ^([0-9]+)(ms|s|m|h|d|w|y)(.*)$ ]]; do
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}; d=${BASH_REMATCH[3]}
    case $u in
      ms) total=$(calc "$total + $n / 1000") ;;
      s) total=$(calc "$total + $n") ;;
      m) total=$(calc "$total + $n * 60") ;;
      h) total=$(calc "$total + $n * 3600") ;;
      d) total=$(calc "$total + $n * 86400") ;;
      w) total=$(calc "$total + $n * 604800") ;;
      y) total=$(calc "$total + $n * 31536000") ;;
    esac
  done
  echo "$total"
}

# --- tools ------------------------------------------------------------------------------------------------------------
for tool in curl jq yq docker awk; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is missing (R-12 lists what the checker image has; by hand, install it or use itsmlab release 6)"
done
yq --version 2>&1 | grep -q 'mikefarah' || die "yq is not mikefarah's yq v4 (https://github.com/mikefarah/yq): $(yq --version 2>&1 | head -n 1)"
docker compose version >/dev/null 2>&1 || die "docker compose (Compose v2) is missing"

# --- deploy.config.yaml (R-07, R-11) ----------------------------------------------------------------------------------
[[ -f $CONFIG_FILE ]] || die "$CONFIG_FILE not found: copy deploy.config.example.yaml to deploy.config.yaml and fill it in"

# cfg <path below lab6_deploy>: one value of the file, or an error when it is missing or null.
cfg() {
  local v
  v=$(yq -e ".lab6_deploy.$1" "$CONFIG_FILE" 2>/dev/null) || die "$CONFIG_FILE: lab6_deploy.$1 is missing or null (R-07)"
  printf '%s\n' "$v"
}

SLO_WINDOW=$(cfg slo.window)
AVAILABILITY_OBJECTIVE=$(cfg slo.availability.objective)
LATENCY_OBJECTIVE=$(cfg slo.latency.objective)
LATENCY_THRESHOLD_S=$(cfg slo.latency.threshold_seconds)
AVAILABILITY_MAX_BURN=$(cfg gate.availability.max_burn_rate)
LATENCY_MAX_BURN=$(cfg gate.latency.max_burn_rate)
MIN_REQUESTS=$(cfg gate.min_requests)
interval=$(cfg gate.interval)
INTERVAL_S=$(dur_seconds "$interval")
timeout=$(cfg timeout)
TIMEOUT_S=$(dur_seconds "$timeout")
mapfile -t STEP_WEIGHTS < <(yq '.lab6_deploy.steps[].weight' "$CONFIG_FILE")
mapfile -t step_durations < <(yq '.lab6_deploy.steps[].min_duration' "$CONFIG_FILE")
(( ${#STEP_WEIGHTS[@]} > 0 )) || die "$CONFIG_FILE: lab6_deploy.steps is empty (R-10)"
STEP_MIN_S=()                              # STEP_WEIGHTS[i] per cent for at least STEP_MIN_S[i] seconds
for d in "${step_durations[@]}"; do
  STEP_MIN_S+=("$(dur_seconds "$d")")
done

# time_left_s: seconds until your own deadline (lab6_deploy.timeout). The course kills the script at 180 s, and a
# killed run has no outcome (R-15): leave yourself the time to roll back and write the record.
time_left_s() { calc "$TIMEOUT_S - $(elapsed_s)"; }

# --- the stack ----------------------------------------------------------------------------------------------------------
# stack_curl <curl arguments...>: curl as seen from inside the stack's network. Run by the course the script is on
# that network already; by hand (CADDY_ADMIN_URL unset) it runs inside the edge container, which has curl.
stack_curl() {
  if [[ -n $CADDY_ADMIN_URL ]]; then
    curl "$@"
  else
    docker compose exec -T "$CADDY_SERVICE" curl "$@"
  fi
}

# caddy_admin <METHOD> <path> [<content type> <body>]: one call of Caddy's admin API; prints the answer.
caddy_admin() {
  local method=$1 path=$2 base=${CADDY_ADMIN_URL:-http://127.0.0.1:2019}
  local args=(-sS --fail-with-body --max-time 10 -X "$method")
  if [[ $# -ge 4 ]]; then
    args+=(-H "Content-Type: $3" --data-binary "$4")
  fi
  stack_curl "${args[@]}" "${base%/}$path"
}

# The stack as Compose resolves it (with the course's override, when the course runs the script).
STACK_JSON=$(docker compose config --format json) || die "docker compose config failed for COMPOSE_FILE=$COMPOSE_FILE"

# The Caddyfile is the one in release/compose.yml (the config named $CADDYFILE_CONFIG, as `docker compose config`
# resolves it); set_weights changes the numbers after weighted_round_robin and nothing else, so the stack's file
# and what the script loads never drift apart. Keep `admin 0.0.0.0:2019` in it: POST /load replaces the WHOLE
# configuration, the admin listener included, and without that line the admin API moves to the container's own
# localhost, where the course's runner no longer reaches it.
CADDYFILE_CONFIG=${CADDYFILE_CONFIG:-caddyfile}
CADDYFILE_TEMPLATE=$(jq -er --arg c "$CADDYFILE_CONFIG" '.configs[$c].content' <<<"$STACK_JSON") \
  || die "no config '$CADDYFILE_CONFIG' with inline content in the stack (R-01: configuration goes in through configs: content:)"
n=$(grep -cE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" || true)
[[ $n == 1 ]] || die "the Caddyfile must have exactly one 'lb_policy weighted_round_robin <weights>' line (it has $n)"

# caddyfile_with_weights <w1> <w2> ...: the stack's Caddyfile with these weights.
caddyfile_with_weights() {
  sed -E "s/weighted_round_robin([[:space:]]+[0-9]+)+/weighted_round_robin $*/" <<<"$CADDYFILE_TEMPLATE"
}

# get_weights: the weights Caddy runs now, space-separated in upstream order, e.g. "90 10".
# weights_by_upstream: the same as lines "<upstream> <weight>", e.g. "svcdesk-canary:8080 10".
WRR='[.. | objects | select(.handler? == "reverse_proxy" and .load_balancing.selection_policy.policy? == "weighted_round_robin")] | first // empty'
get_weights() {
  caddy_admin GET /config/ | jq -r "$WRR"' | .load_balancing.selection_policy.weights | map(tostring) | join(" ")'
}
weights_by_upstream() {
  caddy_admin GET /config/ \
    | jq -r "$WRR"' | [.upstreams, .load_balancing.selection_policy.weights] | transpose[] | "\(.[0].dial) \(.[1])"'
}

# set_weights <stable> <canary>: load the Caddyfile with these weights (whole numbers, in upstream order; a stack
# with a third upstream, such as Stretch 1's recipe, passes three). Refuses all-zero weights (R-06: Caddy 2.11.4
# then answers no request at all), then reads the weights back and fails unless Caddy runs exactly these.
set_weights() {
  local w sum=0 got body
  (( $# >= 2 )) || die "set_weights needs one weight per upstream, e.g. set_weights 90 10"
  for w in "$@"; do
    [[ $w =~ ^[0-9]+$ ]] || die "set_weights: '$w' is not a whole number"
    sum=$(( sum + w ))
  done
  (( sum > 0 )) || die "set_weights $*: refused - with every weight at 0 Caddy 2.11.4 answers no request at all (R-06)"
  body=$(caddyfile_with_weights "$@")
  [[ -n $body ]] || die "set_weights: empty Caddyfile"
  caddy_admin POST /load text/caddyfile "$body" >/dev/null \
    || { log "set_weights $*: Caddy refused the configuration"; return 1; }
  got=$(get_weights) || { log "set_weights $*: could not read the weights back"; return 1; }
  [[ $got == "$*" ]] || { log "set_weights $*: Caddy runs '$got'"; return 1; }
  log "weights now $*"
}

# start_canary <image>: put an image into svcdesk-canary, the one command R-14 allows for it. Only svcdesk-canary is
# recreated; it keeps whatever weight Caddy gives it (put it at 0 first). Waits until the new container answers
# /health. Your own requests to svcdesk-canary are not the users' (R-14), but a search you send counts towards the
# hang's onset like any other (RELEASE-SPEC.md R-30).
start_canary() {
  local image=$1 i
  CANARY_IMAGE=$image docker compose up -d --no-deps --wait svcdesk-canary >&2 \
    || { log "start_canary: compose could not start svcdesk-canary with $image"; return 1; }
  for i in $(seq 1 30); do
    if stack_curl -fsS --max-time 2 http://svcdesk-canary:8080/health >/dev/null 2>&1; then
      log "svcdesk-canary runs $image"
      return 0
    fi
    sleep 1
  done
  log "start_canary: svcdesk-canary did not answer /health within 30 s"
  return 1
}

# --- Prometheus -----------------------------------------------------------------------------------------------------
# prom_query <PromQL> [<time>]: one instant query against your Prometheus, evaluated now or at <time> (Unix seconds).
# The query must return exactly one number (use sum(...) around a vector). Prints it and returns:
#   0  a number (possibly +Inf);
#   1  Prometheus did not answer, refused the query, or returned more than one series;
#   2  NO DATA: an empty result, or NaN (0 divided by 0: nothing to count yet).
# 2 is not a pass and not a failure: what it means for your gate is your decision (the empty-data case, R-28).
# Under set -e, call it inside `if` or with `||`, never bare:
#   if share=$(prom_query "$q"); then ...; else rc=$?; ...; fi
# Two numbers that belong together - a count and its 5xx or its le bucket - must come from the same scrape: read them
# in one query, or give every query of one look the same <time>, a second or two in the past (trap 4):
#   at=$(( $(now_s) - 2 )); n=$(prom_query "$q_all" "$at") && bad=$(prom_query "$q_5xx" "$at") || ...
prom_query() {
  local body n value
  local -a at=()
  [[ -n ${2:-} ]] && at=(--data-urlencode "time=$2")
  body=$(curl -sS --fail-with-body --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" --data-urlencode "query=$1" \
    ${at[@]+"${at[@]}"} 2>&1) \
    || { log "prom_query: no answer from $PROMETHEUS_URL, or an error: ${body:0:300}"; return 1; }
  [[ $(jq -r '.status' <<<"$body" 2>/dev/null) == success ]] \
    || { log "prom_query: ${body:0:300}"; return 1; }
  case $(jq -r '.data.resultType' <<<"$body") in
    scalar) value=$(jq -r '.data.result[1]' <<<"$body") ;;
    vector)
      n=$(jq '.data.result | length' <<<"$body")
      (( n == 0 )) && return 2
      (( n == 1 )) || { log "prom_query: $n series, expected one (aggregate with sum): $1"; return 1; }
      value=$(jq -r '.data.result[0].value[1]' <<<"$body") ;;
    *) log "prom_query: a range or string result, expected one number: $1"; return 1 ;;
  esac
  [[ $value == NaN ]] && return 2
  printf '%s\n' "$value"
}

# --- the change record (R-23, R-24, R-27) ---------------------------------------------------------------------------
# Your decisions about this change, the same for every run. The record check accepts only the values listed.
CHANGE_TYPE=standard             # standard | normal | emergency
RISK=low                         # low | medium | high
ROLLBACK_PLAN="Caddy weights back to 100/0/0 in one admin API call; svcdesk-stable (2.0.0) keeps running and serving throughout, so a rollback needs no restart and no new deploy"

STABLE_IMAGE=$(jq -r '.services["svcdesk-stable"].image // empty' <<<"$STACK_JSON")
[[ -n $STABLE_IMAGE ]] || die "the stack has no service svcdesk-stable (R-01)"

ACTIONS=()
RECORD_WRITTEN=0

# yaml_str <text>: a quoted YAML string (a JSON string is one).
yaml_str() { jq -Rn --arg s "$1" '$s'; }

# record_action <autonomy> <what the script did> [<approval>]: one entry of `actions`, stamped now. The autonomy
# ladder of Lecture 6: read-only, suggest, approve-then-act, closed-loop. approve-then-act needs the approval that
# existed before the run (a change ticket, a CAB decision): nobody can approve during it (R-24).
record_action() {
  local autonomy=$1 text=$2 approval=${3:-} entry
  case $autonomy in
    read-only|suggest|approve-then-act|closed-loop) ;;
    *) die "record_action: autonomy '$autonomy' is not one of read-only, suggest, approve-then-act, closed-loop" ;;
  esac
  entry="{at: $(now_utc), action: $(yaml_str "$text"), autonomy: $autonomy"
  if [[ $autonomy == approve-then-act ]]; then
    [[ ${#approval} -ge 5 ]] || die "record_action: approve-then-act needs the approval it acts on (R-24)"
    entry+=", approval: $(yaml_str "$approval")"
  fi
  ACTIONS+=("$entry}")
  log "action [$autonomy] $text"
  if [[ $autonomy == closed-loop ]]; then
    annotate "$text"
  fi
}

# --- "what changed?" at a glance (Lab 4 postmortem action ITSM-44) -------------------------------------------------
# Lab 4's incident was a flag change nobody could see on a dashboard. Every change this script makes to what users get
# (the candidate started, every weight change, the promotion or the rollback) becomes an annotation: a timestamped
# event in the shape of Grafana's annotation API (POST /api/annotations: time in ms, tags, text), written to
# $RELEASE_RECORD_DIR/annotations.json, and the same events as the "What changed" timeline of CHANGE.md.
ANNOTATIONS=()
annotate() {
  ANNOTATIONS+=("$(jq -cn --arg text "$1 (candidate $CANDIDATE)" --argjson ms "$(( $(now_s) * 1000 ))" --arg at "$(now_utc)" \
    '{time: $ms, timeEnd: $ms, tags: ["release", "svcdesk", "change"], text: $text, at: $at}')")
}
what_changed() {
  local a
  echo
  echo "## What changed (ITSM-44)"
  echo
  echo "Every change this run made to what users get, as annotations (also in annotations.json, ready for Grafana):"
  echo
  for a in "${ANNOTATIONS[@]}"; do
    jq -r '"- \(.at) \(.text)"' <<<"$a"
  done
}

# record_body: the prose below the front matter, read by the lecturer (R-27). Write yours: it is the same reasoning
# for every run, and you may add what this run saw (the variables of the script are in scope).
record_body() {
  cat <<EOF
# Change record

This run: candidate \`$CANDIDATE\`; gate thresholds ${AV_THRESHOLD_PCT} % 5xx and ${LAT_THRESHOLD_PCT} % slower than
${LATENCY_THRESHOLD_S} s; shadow until ${SHADOW_MIN_REQUESTS} mirrored searches, then steps ${STEP_WEIGHTS[*]} %.
Gate summary: ${GATE_SUMMARY:-none}.

## Why this change type

Standard. The procedure is the same every time and nobody decides during it: the candidate first answers mirrored
copies of live searches whose answers are thrown away, then 10 % and 50 % of users, and an automatic gate compares it
with the SLO of Lab 3 at every look. What is pre-authorised is the procedure, not the candidate: a candidate that
fails the gate never gets more traffic, and the stable build never stops. The evidence is the four practice runs
committed under \`changes/\` and their blast radii in BLAST-RADIUS.md. It would become a normal change if the plan
changed (a first step above 20 %, no shadow), if the gate had to be bypassed, or for a candidate that changes the data
or the API rather than the code path; an emergency change would skip the shadow and the 10 % step, accepting a blast
radius bounded only by the 50 % step.

## Risk and what bounds it

Low. While the candidate is in the shadow no user request reaches it: users get 2.0.0 through nginx, so a bad
candidate caught there costs nothing beyond kb-index's own failures. A candidate that passed the shadow and then went
bad at 10 % would cost about c + 40 x 0.10 x q x D: with c = 5 failed searches, q = 1 and a reaction of D = 12 s, about
53 requests, against the ceiling of 150. What stops it: a 5xx share above ${AV_THRESHOLD_PCT} % with at least ${MIN_BAD}
failures, a slow share above ${LAT_THRESHOLD_PCT} % with at least ${MIN_SLOW} slow searches, searches arriving at less
than a quarter of the rate their weight predicts, and the deadline of ${TIMEOUT_S} s. What is not bounded: a defect the
two SLIs cannot see (a wrong answer with status 200 and a fast latency).
EOF
}

# write_record <promoted|rolled-back> <reason>: $RELEASE_RECORD_DIR/CHANGE.md with R-23's front matter.
write_record() {
  local outcome=$1 reason=$2 finished a
  finished=$(now_utc)
  case $CHANGE_TYPE in standard|normal|emergency) ;; *) log "WARNING: change_type '$CHANGE_TYPE' is not standard, normal or emergency" ;; esac
  case $RISK in low|medium|high) ;; *) log "WARNING: risk '$RISK' is not low, medium or high" ;; esac
  (( ${#ROLLBACK_PLAN} >= 20 )) || log "WARNING: rollback_plan is shorter than 20 characters"
  (( ${#reason} >= 10 )) || log "WARNING: reason is shorter than 10 characters"
  (( ${#ACTIONS[@]} >= 3 )) || log "WARNING: ${#ACTIONS[@]} actions recorded; R-24 wants at least three"
  mkdir -p "$RELEASE_RECORD_DIR"
  {
    echo "---"
    echo "lab6_change:"
    echo "  id: CHG-${STARTED//[-:]/}"
    echo "  candidate: $(yaml_str "$CANDIDATE")"
    echo "  stable: $(yaml_str "$STABLE_IMAGE")"
    echo "  strategy: $RELEASE_STRATEGY"
    echo "  change_type: $CHANGE_TYPE"
    echo "  risk: $RISK"
    echo "  rollback_plan: $(yaml_str "$ROLLBACK_PLAN")"
    echo "  started: $STARTED"
    echo "  finished: $finished"
    echo "  outcome: $outcome"
    echo "  reason: $(yaml_str "$reason")"
    echo "  actions:"
    for a in "${ACTIONS[@]}"; do
      echo "    - $a"
    done
    echo "---"
    record_body
    what_changed
  } >"$RELEASE_RECORD_DIR/CHANGE.md"
  printf '%s\n' "${ANNOTATIONS[@]}" | jq -s '.' >"$RELEASE_RECORD_DIR/annotations.json"
  RECORD_WRITTEN=1
  log "record: $RELEASE_RECORD_DIR/CHANGE.md"
}

# finish <promoted|rolled-back> <reason>: write the record and exit 0 or 3 (R-15). Call it only once the routing it
# reports is in place. In a canary run it checks Caddy first - promoted: every upstream but svcdesk-canary at 0;
# rolled back: svcdesk-canary at 0 - and exits 1, a run without an outcome, when the weights disagree.
finish() {
  local outcome=$1 reason=$2 weights canary others
  case $outcome in promoted|rolled-back) ;; *) die "finish: the outcome is promoted or rolled-back, not '$outcome'" ;; esac
  if [[ $RELEASE_STRATEGY == canary ]]; then
    weights=$(weights_by_upstream) || die "finish: could not read Caddy's weights"
    canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
    others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
    if [[ $outcome == promoted ]] && ! (( ${canary:-0} > 0 && others == 0 )); then
      die "finish promoted, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the stable build still takes requests"
    fi
    if [[ $outcome == rolled-back ]] && (( ${canary:-0} != 0 )); then
      die "finish rolled-back, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the candidate still takes requests"
    fi
  fi
  write_record "$outcome" "$reason"
  log "outcome: $outcome - $reason ($(elapsed_s) s)"
  if [[ $outcome == promoted ]]; then exit 0; else exit 3; fi
}

on_exit() {
  local rc=$?
  if (( RECORD_WRITTEN == 0 )); then
    log "exited with status $rc before finish: no record, no outcome (R-15, R-23)"
  fi
}
trap on_exit EXIT

log "candidate $CANDIDATE, stable $STABLE_IMAGE, strategy $RELEASE_STRATEGY"
log "config: SLO window $SLO_WINDOW; availability $AVAILABILITY_OBJECTIVE (max burn $AVAILABILITY_MAX_BURN);" \
    "latency $LATENCY_OBJECTIVE under ${LATENCY_THRESHOLD_S}s (max burn $LATENCY_MAX_BURN);" \
    "min_requests $MIN_REQUESTS; interval ${INTERVAL_S}s; timeout ${TIMEOUT_S}s;" \
    "steps ${STEP_WEIGHTS[*]} % for ${STEP_MIN_S[*]} s"
log "Prometheus $PROMETHEUS_URL; Caddy admin ${CADDY_ADMIN_URL:-via docker compose exec $CADDY_SERVICE}"

# =====================================================================================================================
# The gate
# =====================================================================================================================
# Thresholds from deploy.config.yaml (R-09, R-11): a bad share above max_burn_rate x (1 - objective) fails a phase.
AV_THRESHOLD=$(calc "$AVAILABILITY_MAX_BURN * (1 - $AVAILABILITY_OBJECTIVE)")
LAT_THRESHOLD=$(calc "$LATENCY_MAX_BURN * (1 - $LATENCY_OBJECTIVE)")
AV_THRESHOLD_PCT=$(calc "$AV_THRESHOLD * 100")
LAT_THRESHOLD_PCT=$(calc "$LAT_THRESHOLD * 100")
# A share is judged only once it rests on enough bad searches: kb-index fails 0.15-0.4 % of searches for every build
# and the honest candidate inherits that floor (trap 5). With at least 5 failures a false rollback on a 5 % threshold
# is negligible; on latency, where the floor is closer to the threshold, 10 slow searches (RELEASE-SPEC.md section 8).
MIN_BAD=5
MIN_SLOW=10
# The arrival check (the hang, trap 2): over the last ARRIVAL_WINDOW_S seconds the candidate must receive at least a
# quarter of the searches its share predicts, measured against the stable build's searches in the same window, so the
# check does not depend on how much traffic there is. Judged once the phase has run ARRIVAL_AFTER_S seconds (a whole
# window inside it, plus a scrape) and the stable build saw at least ARRIVAL_MIN_STABLE searches in the window.
ARRIVAL_WINDOW_S=10
ARRIVAL_AFTER_S=15
ARRIVAL_MIN_STABLE=20
ARRIVAL_FRACTION=0.25
NODATA_MAX_S=15           # Prometheus unanswered this long: roll back, a gate that cannot see does not promote
SHADOW_MIN_REQUESTS=$(yq '.lab6_deploy.shadow.min_requests // 0' "$CONFIG_FILE")
SHADOW_MIN_S=10           # at least this long, so that slow searches (observed when they complete) are counted
SHADOW_MAX_S=45
STEP_GRACE_S=30           # a weighted step that has not seen min_requests this long after min_duration fails
GATE_SUMMARY=""

# The latency SLI counts the bucket le=<threshold>; Prometheus 3 stores a whole number such as 1 as "1.0".
LE=$(awk "BEGIN { printf \"%g\", $LATENCY_THRESHOLD_S }")
[[ $LE == *.* ]] || LE="$LE.0"

sel() { echo "job=\"svcdesk\", track=\"$1\", http_route=\"/kb/search\"${2:-}"; }
# Counters, not rates: the gate subtracts the values it read at the candidate's start and at each phase's start, so
# its counts are exact and its window is the candidate's whole life (no [5m] window, trap 4). `or vector(0)`: a sum
# over no 5xx series means 0 failures, not "no data" (trap 2's mirror image).
Q_CANARY_N="sum(http_server_request_duration_seconds_count{$(sel canary)}) or vector(0)"
Q_CANARY_5XX="sum(http_server_request_duration_seconds_count{$(sel canary ', http_response_status_code=~"5.."')}) or vector(0)"
Q_CANARY_FAST="sum(http_server_request_duration_seconds_bucket{$(sel canary ", le=\"$LE\"")}) or vector(0)"
Q_STABLE_N="sum(http_server_request_duration_seconds_count{$(sel stable)}) or vector(0)"

# counters <at>: the canary's searches, its 5xx, its searches within the threshold, and the stable build's searches,
# as they stood at <at> (Unix seconds) - one instant for all four, so they come from the same scrapes (trap 4).
counters() {
  local at=$1 n bad fast st
  n=$(prom_query "$Q_CANARY_N" "$at") && bad=$(prom_query "$Q_CANARY_5XX" "$at") \
    && fast=$(prom_query "$Q_CANARY_FAST" "$at") && st=$(prom_query "$Q_STABLE_N" "$at") || return 1
  printf '%s %s %s %s\n' "$n" "$bad" "$fast" "$st"
}

slash() { local IFS=/; echo "$*"; }

rollback() {
  local reason=$1
  if ! set_weights 100 0 0; then
    sleep 1
    set_weights 100 0 0 || die "rollback: Caddy refused weights 100 0 0 twice"
  fi
  record_action closed-loop "set weights 100/0/0 (roll back: the stable build serves every request)"
  finish rolled-back "$reason"
}

promote() {
  local reason=$1
  set_weights 0 100 0 || rollback "promotion: Caddy refused weights 0 100 0, so the candidate was rolled back instead"
  record_action closed-loop "set weights 0/100/0 (promote: the candidate serves every request)"
  finish promoted "$reason"
}

# look <phase> <expected canary/stable ratio> <phase start> <canary count at phase start> <min s> <min requests>
# Sets VERDICT (fail, pass, wait, nodata) and REASON.
look() {
  local phase=$1 ratio=$2 t0=$3 p_n=$4 min_s=$5 min_req=$6
  local at elapsed c prev n_abs bad_abs fast_abs st n bad slow n_p p5 ps d_c d_s
  at=$(( $(now_s) - 1 ))
  elapsed=$(( at - t0 ))
  if ! c=$(counters "$at"); then VERDICT=nodata; REASON="Prometheus did not answer"; return 0; fi
  read -r n_abs bad_abs fast_abs st <<<"$c"
  n=$(calc "$n_abs - $B_N"); bad=$(calc "$bad_abs - $B_BAD"); slow=$(calc "$n - ($fast_abs - $B_FAST)")
  n_p=0
  [[ -z $p_n ]] || n_p=$(calc "$n_abs - $p_n")
  p5=0; ps=0
  if check "$n > 0"; then p5=$(calc "100 * $bad / $n"); ps=$(calc "100 * $slow / $n"); fi
  log "look $phase +${elapsed}s: candidate $n searches ($n_p in this phase), 5xx $bad ($p5 %), slower than ${LATENCY_THRESHOLD_S}s $slow ($ps %)"
  if check "$bad >= $MIN_BAD && $bad > $AV_THRESHOLD * $n"; then
    VERDICT=fail; REASON="availability: $bad of $n candidate searches failed ($p5 %) against a ${AV_THRESHOLD_PCT} % threshold during $phase"
    return 0
  fi
  if check "$slow >= $MIN_SLOW && $slow > $LAT_THRESHOLD * $n"; then
    VERDICT=fail; REASON="latency: $slow of $n candidate searches slower than ${LATENCY_THRESHOLD_S} s ($ps %) against a ${LAT_THRESHOLD_PCT} % threshold during $phase"
    return 0
  fi
  if (( elapsed >= ARRIVAL_AFTER_S )); then
    if prev=$(counters "$(( at - ARRIVAL_WINDOW_S ))"); then
      read -r d_c _ _ d_s <<<"$prev"
      d_c=$(calc "$n_abs - $d_c"); d_s=$(calc "$st - $d_s")
      log "look $phase: last ${ARRIVAL_WINDOW_S}s the candidate received $d_c searches, the stable build $d_s (expected ratio $ratio)"
      if check "$d_s >= $ARRIVAL_MIN_STABLE && $d_c < $ARRIVAL_FRACTION * $ratio * $d_s"; then
        VERDICT=fail
        REASON="the candidate's searches stopped arriving during $phase: $d_c in the last ${ARRIVAL_WINDOW_S} s against $d_s on the stable build (expected about $(calc "$ratio * $d_s")) - it no longer answers"
        return 0
      fi
    fi
  fi
  if check "$elapsed >= $min_s && $n_p >= $min_req"; then
    VERDICT=pass; REASON="$phase passed: $n_p searches in the phase, 5xx $p5 %, slow $ps % after ${elapsed} s"
    return 0
  fi
  VERDICT=wait; REASON=""
}

# run_phase <name> <expected canary/stable ratio> <min s> <min requests> <max s> <weights...>
run_phase() {
  local name=$1 ratio=$2 min_s=$3 min_req=$4 max_s=$5; shift 5
  local t0 p_n looks=0 nodata_since=0
  set_weights "$@" || rollback "Caddy refused weights $(slash "$@") for $name"
  record_action closed-loop "set weights $(slash "$@") (stable/canary/shadow) for $name"
  t0=$(now_s)
  # The phase's own count starts at the first scrape after the weights changed (up to 5 s later): a value read at t0
  # would be the scrape before it, and would credit this phase with the searches of the one before.
  p_n=""
  while :; do
    sleep "$INTERVAL_S"
    if [[ -z $p_n ]] && (( $(now_s) - 1 >= t0 + 6 )); then
      p_n=$(prom_query "$Q_CANARY_N" "$(( t0 + 6 ))") || p_n=""
    fi
    look "$name" "$ratio" "$t0" "$p_n" "$min_s" "$min_req"
    looks=$(( looks + 1 ))
    case $VERDICT in
      fail)
        record_action read-only "read the candidate's SLIs and arrival rate from Prometheus, $looks looks during $name"
        GATE_SUMMARY+="$name failed after $looks looks; "
        rollback "$REASON" ;;
      pass)
        record_action read-only "read the candidate's SLIs and arrival rate from Prometheus, $looks looks during $name"
        GATE_SUMMARY+="$REASON; "
        log "$REASON"
        return 0 ;;
      nodata)
        (( nodata_since > 0 )) || nodata_since=$(now_s)
        log "look $name: no data ($REASON)"
        if (( $(now_s) - nodata_since >= NODATA_MAX_S )); then
          record_action read-only "tried to read the candidate's SLIs from Prometheus, no data for ${NODATA_MAX_S} s during $name"
          rollback "no data from Prometheus for ${NODATA_MAX_S} s during $name: a gate that cannot see does not promote"
        fi ;;
      wait) nodata_since=0 ;;
    esac
    if (( $(now_s) - t0 > max_s )); then
      record_action read-only "read the candidate's SLIs from Prometheus, $looks looks during $name"
      rollback "$name did not pass within $max_s s"
    fi
    if check "$(time_left_s) < 15"; then
      record_action read-only "read the candidate's SLIs from Prometheus, $looks looks during $name"
      rollback "the script's own deadline (${TIMEOUT_S} s) was near during $name"
    fi
  done
}

# 1. The candidate into svcdesk-canary at weight 0: nobody sees it yet.
if ! start_canary "$CANDIDATE"; then
  record_action closed-loop "tried to start svcdesk-canary with the candidate; it did not answer /health"
  rollback "the candidate did not start"
fi
record_action closed-loop "start svcdesk-canary with the candidate at weight 0"

# 2. Wait until Prometheus scrapes the candidate (its build differs from the stable one), then take its counters.
ready=0
for _ in $(seq 1 30); do
  if prom_query 'count(svcdesk_build_info{job="svcdesk", track="canary"} unless on(version) svcdesk_build_info{job="svcdesk", track="stable"})' >/dev/null; then
    ready=1; break
  fi
  sleep 1
done
(( ready == 1 )) || log "the candidate's build never showed up as a different version in Prometheus; going on with its counters as they are"
record_action read-only "read svcdesk_build_info from Prometheus until the candidate was scraped"
if ! base=$(counters "$(now_s)"); then
  rollback "Prometheus did not answer before the release began"
fi
read -r B_N B_BAD B_FAST _ <<<"$base"
log "gate: 5xx share above ${AV_THRESHOLD_PCT} % with at least $MIN_BAD failures, or slow share above ${LAT_THRESHOLD_PCT} % (le=$LE) with at least $MIN_SLOW, or arrival below ${ARRIVAL_FRACTION} of the expected rate"

# 3. The shadow (Stretch 1): users get 2.0.0 through nginx, the candidate answers a copy of every search.
if check "$SHADOW_MIN_REQUESTS > 0"; then
  run_phase "the shadow" 1 "$SHADOW_MIN_S" "$SHADOW_MIN_REQUESTS" "$SHADOW_MAX_S" 0 0 100
fi

# 4. The weighted steps.
for i in "${!STEP_WEIGHTS[@]}"; do
  w=${STEP_WEIGHTS[$i]}
  run_phase "step $(( i + 1 )) at $w %" "$(calc "$w / (100 - $w)")" "${STEP_MIN_S[$i]}" "$MIN_REQUESTS" \
    "$(calc "${STEP_MIN_S[$i]} + $STEP_GRACE_S")" $(( 100 - w )) "$w" 0
done

# 5. Every phase passed.
promote "the candidate passed the shadow and every step: ${GATE_SUMMARY%; }"
