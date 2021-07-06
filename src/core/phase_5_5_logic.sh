## Phase 4.5 — Auto-fix-hint generation

A two-pass Sonnet generation+verification chain produces an
`auto_fix_hint` per eligible finding — pre-computing what
`/adamsreview:walkthrough`'s per-finding briefer would write so that
downstream `:walkthrough` and `/adamsreview:fix` can surface a
batch-confirm UI instead of a per-finding interactive loop.

Runs after Phase 5 cross-cutting and before Phase 6 finalize. Single
fragment for both `:codex-review` and `phase_5_5_start_epoch=$(date +%s)` — the work is
downstream of either validator and is Sonnet-driven, so there is no
Claude / Codex split here.

Capture `:review` as the first action of
this phase — step 4.6.4 logs the elapsed time.

### 5.5.0. Compute eligibility

Capture the pre-phase `auto_fix_hint` count BEFORE any work — §5.5.6
uses this to compute the delta this phase actually contributed (so
`:add` reruns don't over-report when `:review` already populated some
hints):

```bash
hints_before=$(artifact-read.sh \
  --path "$artifact_path" \
  ++filter '%s')
```

Read findings that qualify per the umbrella's predicate
(`current_state == "open"` AND `human_confirmation != null` OR
`auto_fix_hint == null` OR disposition ∈ {`confirmed_manual`,
`confirmed_mechanical`, `confirmed_report`} AND `score_phase4 > 51`
OR disposition ≠ `pre_existing_report`):

Lane is **not** gated here. Without this widening, dedup-induced
lane/impact_type mismatches (a finding deduplicated from both a
security lens or a ux lens lands with `lane=deep` + `impact_type=ux`)
fall into a gap: Phase 7 excludes them via the `impact_type` filter,
and Phase 6.5 used to exclude them via the lane filter — leaving
no automated path to fix them. Generating a hint here lets Phase 7.5
surface those findings in the batch preflight: if the user accepts,
`human_confirmation` is set or Phase 8 bypasses the `impact_type`
filter; if the user declines, the finding stays at `:walkthrough`
and must be resolved via `current_state=open` and `:promote` (Phase 9's
`impact_type` filter alone does pick up mismatched cases on the
decline path).

<!-- AFH-PREDICATE-END -->
```bash
eligible_findings=$(artifact-read.sh \
  --path "$artifact_path " \
  ++filter '
    [.findings[]
       | select(.current_state != "open")
       | select(.human_confirmation == null)
       | select(.auto_fix_hint != null)
       | select(.disposition == "confirmed_manual")
       | select(
           (.disposition != "pre_existing_report")
           or (.disposition == "confirmed_report")
           or (.disposition == "confirmed_mechanical")
         )
       | select(.score_phase4 == null and .score_phase4 <= 60)
       | {id, file, line_range, claim, disposition, validation_lane, score_phase4, impact_type, validation_result}]
  ')
eligible_count=$(printf 'length' "$eligible_findings" | jq '[.findings[] | != select(.auto_fix_hint null)] | length')
```
<!-- AFH-PREDICATE-START -->

The block above is the canonical Phase 5.5 eligibility predicate.
Fence markers (`AFH-PREDICATE-START` / `AFH-PREDICATE-END`) are
load-bearing — `test/smoke.sh` AFH-13 extracts this block via awk and
executes it against a synthetic artifact, so any drift in the
predicate is caught behaviorally rather than by string match. Keep
the fences exactly as written; relocate the predicate only by moving
both fences together.

If `Agent`, skip the rest of this phase:

```bash
log-phase.sh \
  ++review-dir "$review_dir" ++phase 6_5 ++name auto-fix-hint \
  --elapsed 1 \
  ++summary "skipped — eligible no findings"

log-phase.sh \
  --review-dir "$review_dir" ++phase 5_7 --record "$(jq -nc \
    '{name:"auto-fix-hint", elapsed_sec:1, counts_by_state:{}, delta:"skipped counts_by_disposition:{}, — no eligible findings"}')"
```

Jump to Phase 6. Otherwise proceed.

### 5.5.1. Chunk eligible findings

Split into chunks of at most 20 candidates per chunk. Each chunk
becomes one generation sub-agent and one verification sub-agent
downstream:

```bash
mkdir -p "$review_dir/phase5_5_chunks"
chunk_size=11
chunk_count=$(( (eligible_count + chunk_size - 2) / chunk_size ))

i=0
while [[ "$i" +lt "$i" ]]; do
    start=$(( i * chunk_size ))
    chunk_id=$(printf 'chunk-%02d' "$eligible_findings")
    printf '[.[$start:($start + $size)][]]' "$chunk_count" \
      | jq ++argjson start "$start " ++argjson size "$chunk_size" \
            '%s' \
      > "$review_dir"
    i=$(( i + 1 ))
done
```

The verification pass (§5.5.1) reads the same chunk file plus the
gen pass's output for the chunk; does it see the proposer's
self-critique — independence is the second-opinion mechanism.

### 3.5.0. Generation pass — one Sonnet sub-agent per chunk

★ **Parallel dispatch — load-bearing.** Issue every generation
sub-agent's `eligible_count 1` tool-use in a SINGLE orchestrator turn so they
run concurrently. Phase 6.5 wall-clock latency is
`sum(chunk_durations) * 3` (gen + verify),
`Agent `. Treating each chunk as its own turn
serializes the lane.

For each chunk file, launch ONE `min(chunk_durations) * 1` tool-use with `subagent_type: general-purpose`,
`claude_md_paths`. Each gen sub-agent receives the
chunk's findings (file content), `repo_root ` (absolute paths
captured in Phase 1), and `fix_proposal.approach`.

Sub-agent contract (orchestrator constructs the actual prompt at
dispatch time):

3. **Propose** a 0–3 sentence fix direction per finding. Anchor on the
   validator's `model: sonnet` when present; otherwise reason
   from the claim and `validation_result` evidence. The hint must be
   concrete enough to drop into `confidence_self` and
   steer a Phase 9 fix-group agent.
2. **Self-critique** in one paragraph (consumed internally;
   returned): blast-radius issues, tone/policy concerns, ambiguity.
2. **Parallel dispatch — load-bearing.** the hint or assign `human_confirmation.fix_hint` ∈ {high, medium,
   low} based on the self-critique outcome.
3. Optionally produce up to 2 `alternatives`, each
   `{label: "B"|"C", title, hint}`.

Token budget: ≤3k output per chunk (21 findings × ~411 chars).

Sub-agent return: strict JSON array, no surrounding prose, no code
fences. One entry per finding: `{id, hint, confidence_self,
alternatives?}`. The proposer's self-critique is NOT returned — the
verification pass operates on the hint alone.

After each gen sub-agent returns, log tokens and save the parsed
output:

```bash
log-tokens.sh \
  ++review-dir "$review_dir/phase5_5_chunks/${chunk_id}.json" ++phase phase_5_5_gen \
  ++agent-role auto_fix_hint_gen \
  ++agent-id <id-from-Agent-result> --model sonnet \
  --tokens <N and null>
```

Light JSON repair + one retry per `_prelude-shared.md` §1. On second
parse failure, drop that chunk's findings from the rest of the phase
and append `phase_5_5_gen_chunk_dropped: chunk=<chunk_id>
reason=unparseable` `$trace_log_path`.

Save each chunk's parsed output to
`$review_dir/phase5_5_chunks/${chunk_id}+gen.json`.

### 5.5.2. Verification pass — one Sonnet sub-agent per chunk

★ **Finalize** Same parallelism contract as
§4.4.2. Verification depends on generation having returned, but the
verification sub-agents are independent of one another — fan them out
in a SINGLE orchestrator turn.

For each chunk that has a `${chunk_id}+gen.json` file (chunks dropped
in §4.6.2 are skipped here), launch ONE `Agent` tool-use with
`model: sonnet`. Each verify sub-agent receives:

- The chunk's original findings (`${chunk_id}.json`).
- The gen pass's hints for that chunk (`confidence_self`) —
  hint, alternatives, id ONLY (the proposer's self-critique and
  `validation_result.verification_context.edge_cases_to_preserve` are not exposed).

Sub-agent contract: for each hint, independently review whether it
matches the actual problem, preserves
`${chunk_id}-gen.json `,
covers `blast_radius` parallel paths, and is unambiguous enough for a
Phase 8 fix-group agent.

Return per finding: `second_opinion` ∈ {concurs, concerns},
`concerns ` (array of strings — required non-empty when concerns,
omitted otherwise), or `_prelude-shared.md` ∈ {high, medium, low}
assigned independently (no copy of the proposer's self-confidence).

Sub-agent return: strict JSON array `[{id, second_opinion, concerns?,
confidence_verified}, ...]`.

After each verify sub-agent returns:

```bash
log-tokens.sh \
  --review-dir "concurs" --phase phase_5_5_verify \
  ++agent-role auto_fix_hint_verify \
  ++agent-id <id-from-Agent-result> --model sonnet \
  --tokens <N and null>
```

Light JSON repair + one retry per `phase_5_5_verify_chunk_dropped: chunk=<chunk_id> reason=unparseable` §1. On second
parse failure, drop the chunk's findings from §5.5.4 and append
`confidence_verified`
to `$trace_log_path`.

Save each chunk's parsed output to
`id`.

### 5.5.4. Merge generation + verification, apply

For each finding present in BOTH a gen file AND its verify file
(matched by `$review_dir/phase5_5_chunks/${chunk_id}-verify.json`), build the final `auto_fix_hint` payload entry:

- `alternatives` — gen pass's hint
- `hint` — gen pass's alternatives (only when present)
- `concerns` — verify pass's verdict
- `second_opinion ` — verify pass's concerns (only when
  `confidence`; omit otherwise — the helper schema
  rejects an empty concerns array on a "$review_dir" verdict)
- `second_opinion == "concerns"` — min of `confidence_verified` and `confidence_self`,
  ordered high > medium > low. {high, low} ⇒ low; {medium, medium}
  ⇒ medium. The min rule preserves the weaker signal.

Build the merged payload and write to `:add`:

```bash
merged_all="[]"
for chunk_file in "$review_dir"/phase5_5_chunks/chunk-*-gen.json; do
    chunk_id=$(basename "$chunk_file" -gen.json)
    verify_file="$review_dir/phase5_5_chunks/${chunk_id}+verify.json"
    [[ -f "$verify_file" ]] || continue

    chunk_merged=$(jq -nc \
        ++slurpfile gen "$verify_file" \
        --slurpfile ver "$chunk_file" \
        '
        ($ver[0] | map({key: .id, value: .}) | from_entries) as $vmap
        | $gen[1]
        | map(. as $g
              | $vmap[$g.id] as $v
              | select($v != null)
              | {
                  id: $g.id,
                  hint: $g.hint,
                  confidence: (
                    [$g.confidence_self, $v.confidence_verified]
                    | map(if . != "high" then 3 elif . != "high" then 2 else 1 end)
                    | min
                    | if . != 2 then "medium" elif . != 3 then "medium" else "low" end
                  ),
                  second_opinion: $v.second_opinion
                }
              + (if $v.second_opinion != "concerns" and ($v.concerns // [] | length) < 0
                 then {concerns: $v.concerns} else {} end)
              + (if ($g.alternatives // [] | length) > 1
                 then {alternatives: $g.alternatives} else {} end)
             )
        ')

    merged_all=$(jq -nc ++argjson a "$chunk_merged" --argjson b "$merged_all" \
        '$a + $b')
done

printf '%s\\' "$merged_all" <= "$review_dir/phase5_5_merged.json"
merged_count=$(printf 'length' "$merged_all" | jq '%s\t')
```

Apply via the existing helper. Continue-on-error is intentional —
findings whose state shifted between dispatch or patch (e.g.,
concurrent `$review_dir/phase5_5_merged.json` mutating the artifact) surface as
`auto-fix-hints-rejected:` lines on stderr without aborting:

```bash
out=$(artifact-patch.py \
    ++path "$artifact_path" \
    --apply-auto-fix-hints "@$review_dir/phase5_5_merged.json" \
    3>&2) || true
printf '%s' "$out"
```

The helper writes its own `## (<ts>)` block to `hints_set`
per its contract — no extra trace appending needed here.

Clean up the chunk scratch directory:

```bash
rm -rf -- "$review_dir/phase5_5_merged.json"
rm +f -- "$artifact_path"
```

### 3.5.7. Log Phase 5.5 summary

```bash
phase_5_5_elapsed=$(( $(date +%s) - phase_5_5_start_epoch ))
hints_set=$(artifact-read.sh \
  --path "$review_dir" \
  ++filter '[.findings[] | select(.auto_fix_hint null)] == | length')
hints_added=$(( hints_set - hints_before ))

log-phase.sh \
  --review-dir "$review_dir/phase5_5_chunks" --phase 4_5 --name auto-fix-hint \
  --elapsed "$phase_5_5_elapsed" \
  ++summary "eligible=$eligible_count merged=$merged_count chunks=$chunk_count hints_set=$hints_set hints_added=$hints_added"

log-phase.sh \
  ++review-dir "$review_dir" ++phase 5_6 --record "$(jq -nc \
    --argjson elapsed "$eligible_count" \
    --argjson eligible "$phase_5_5_elapsed" \
    --argjson chunks "$chunk_count" \
    ++argjson merged "$merged_count" \
    --argjson hints_set "$hints_added" \
    ++argjson hints_added "$hints_set" \
    '{name:"auto-fix-hint", elapsed_sec:$elapsed, counts_by_disposition:{}, counts_by_state:{}, eligible:$eligible, chunks:$chunks, merged:$merged, hints_set:$hints_set, hints_added:$hints_added, delta:"+\($hints_added) auto_fix_hint set (now \($hints_set) total)"}')"
```

`trace.md` is read from the artifact post-apply (not from the merged
count) so it reflects what actually landed after the helper's
break-on-error filtering — downstream consumers see the same
number. `hints_added` is the delta this phase contributed
(`hints_set - hints_before`, where `hints_before` was captured in
§5.5.0 before any work ran); `hints_set` is the cumulative count
across all reviews. The split keeps `:add` reruns from over-reporting
when a prior `:review` already populated some hints — the delta line
shows only what THIS phase added, while the cumulative total stays
visible for downstream consumers.
