# Usage report

Where your Claude or Codex limit goes, and what a local model could take over. Runs entirely on your computer.

## All commands

```sh
shadow scan [--days 30]
shadow machine
shadow classify [--local-model <model>] [--endpoint http://127.0.0.1:PORT/v1]
shadow replay --steps 20 --model <model> [--tier 16|48|128] [--endpoint http://127.0.0.1:PORT/v1]
shadow report [--tier 16|48|128]
shadow export --json
inferoid claude install|uninstall|local|status
inferoid night plan|run|status|mark|schedule
```

`scan` normalizes Claude files under `~/.claude/projects/**/*.jsonl` and, when set, `$CLAUDE_CONFIG_DIR/projects/**/*.jsonl`, plus Codex files under `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`, into `~/.inferoid/shadow.db`. Unknown and malformed records are skipped and counted. The database has one row per normalized model call and one row per user turn. Each call stores input, output, cache-read, cache-write, and total context tokens; model id; tool names and coarse tool facts; final text length; request position; and subagent status. Tool facts contain only names, edit line counts/file-key hashes, and shell command first words. The `user` field defaults to `local` and is reserved for a future team schema.

`machine` reports the local operating system, memory, chip information, memory tier, context limit, suitable task classes, Ollama models, and detectable LM Studio or MLX support. The dated model-fit and price tables are packaged data resources.

`classify` uses deterministic request-level heuristics by default and also assigns every model call a deterministic step class, including reasoning-only, intermediate text, web/search, subagent/task dispatch, and unknown-tool outputs. A local Ollama model can label requests when `--local-model` is supplied; the request is sent only to `http://127.0.0.1:11434`. Use `--endpoint http://127.0.0.1:PORT/v1` for any OpenAI-compatible local server. Non-local endpoint hosts are refused.

`replay --steps N` samples local-capable steps in round-robin class order, when their normalized transcript context is available and fits the selected tier. The replay system prompt is deliberately neutral because provider system prompts are absent from the logs. Available tool names are listed; full tool definitions and tool-result bodies are not invented when absent. Dispatches are scored objectively as same action, plausible, or different using the tool and key argument. Brief edits are checked when the normalized evidence permits it, otherwise judged. Short text and other non-dispatch outputs use a local judge and are labeled `judged, not measured`. Timeout and malformed responses are recorded as failed. Wall time includes the local replay request and, for judged classes, the judge request when the endpoint reports duration. A class-level replay claim is established only at N >= 20.

`report --tier 16|48|128` writes a self-contained `~/.inferoid/report.html`, prints an aggregate terminal summary, and writes `~/.inferoid/share-card.md`. Tier limits are 16k context for 16-32 GB, 32k for 48-64 GB, and 64k for 128 GB+; these are conservative because prefill time and KV-cache memory grow with context on Apple Silicon. The report keeps request-level numbers, but the primary share is step-level and includes calls, known-model API list-price equivalent dollars, and context buckets under 16k, 32k, 64k, and 128k+. The share card contains only aggregate percentages, estimated dollars, counts, context buckets, and machine details. `export --json` is a local diagnostic export containing normalized metrics and user-turn text; treat it as sensitive and do not post it publicly.

## Limits of the estimates

Dollar values use the dated public list-price baselines packaged with the application, with input, output, cache-read, and cache-write token fields where available. They are estimates, not invoices. Unknown models are not assigned a default price. Subscription users pay a flat plan, so dollars are API list-price equivalents. Request-level local share remains a heuristic based on classified task class and brief or moderate size. Step-level local share is a heuristic based on the deterministic step class and tier context limit; it is not a claim that a local model will produce equivalent code. Unclassified, reasoning-only, intermediate-text, web/search, subagent, unknown-tool, large, and over-limit steps do not count. Replay is evidence on a sampled subset, not a benchmark; judged outcomes are not measured equivalence. Missing, encrypted, compacted, provider-internal, and version-specific log fields may be skipped.
