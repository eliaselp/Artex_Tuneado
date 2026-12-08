# Planner prompt cache and WebFetch hardening

## Context

The planner system prompt used to interpolate the task objective:

```text
Task objective: {{.Goal}}
```

near the start of the system prompt. Every task changes that value, so llama.cpp
could not reuse the prompt prefix. On a hybrid model the server can only resume
from a context checkpoint, and checkpoints are created at user-message
boundaries; a goal inside the system prompt forces a full prefill.

## Change

- The planner system prompt is now static. It points to
  `graph_overview.task.goal` instead of interpolating the objective.
- `plannerTaskObjective` injects the task objective at the start of each
  planning round's user input.
- The previous stock planner prompt is canonicalized by SHA-256 in
  `legacyPromptDefaults`, so existing installations apply the new template
  without editing the database and keep their translations.
- The Korean, Spanish, Japanese, Simplified Chinese and Traditional Chinese
  planner prompts were updated with the static objective sentence.
- Regression tests assert that the planner system prompt is identical for
  different goals and that the objective travels in the user input.

The worker already used the same pattern: its intent lives in the user message,
not the system prompt.

## A/B evidence

Measured with the real llama.cpp tokenizer and chat template through
`/apply-template` and `/tokenize`; no generation slot was used.

```text
Before (goal in system):
  tokens A=1876  B=1874
  common prefix = 69 tokens (3.7%)

After (static system, goal in user):
  tokens A=1900  B=1898
  common prefix = 1874 tokens (98.6%)

Improvement: +1805 cacheable tokens (27.2x)
```

At the measured CPU prefill rate (~30 tokens/s), this removes about one minute
of reprocessing per planner round before the graph delta is considered.

## WebFetch hardening

`third_party/norma/tool/webfetch.go` previously used a fixed 30-second context.
Tor and slow targets often exceed that, producing:

```text
Error fetching URL: Get "https://...": context deadline exceeded
```

The tool now:

- Uses 90 seconds per attempt, configurable with
  `WEBFETCH_TIMEOUT_SECONDS` (10–300).
- Retries once (2-second backoff) on timeout, reset, EOF and similar transient
  network errors.
- Retries once on HTTP 502/503/504.
- Uses separate connection (15 s), TLS handshake (20 s) and response-header
  (75 s by default) timeouts.
- Keeps the no-proxy fallback when the recording/MITM proxy causes the failure.

## Operational notes

- Keep llama.cpp at `-np 1`; the planner and worker states fit in the 4 GiB
  prompt cache and two simultaneous prefills reduce throughput on CPU.
- Keep the client at one worker for cache locality.
- Do not add `cache_prompt` to the client: llama.cpp defaults it to `true`.
- Do not put dates, counters, IDs or other volatile values at the start of a
  system prompt.
- The existing database prompt does not need editing: the legacy hash mapping
  applies the new built-in template at render time, preserving translations.

## Verification

```bash
go test ./agent -count=1
go test ./... -count=1
(cd third_party/norma && go test ./... -count=1)
```

After deployment, verify:

```bash
curl -sk https://127.0.0.1:8080/slots   # n_prompt_tokens_cache > 0 after the first round
curl -sk https://127.0.0.1:8080/metrics | grep prompt_tokens
```
