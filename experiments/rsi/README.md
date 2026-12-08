# RSI experiment

A fixed, offline, reproducible evaluation of the RSI contrastive harness pass.

## What it measures

`zh run --rsi` proposes two harness patches, probes each on the task, asks a
judge which probe (if any) beat the baseline, and applies the winner to the
real run. This experiment checks that pipeline end to end:

- the patch is applied only when the judge keeps it;
- the judge can withhold it (`--verdict baseline`);
- the instruction-only ablation still applies its patch.

It does **not** measure real model uplift: the default transport is a
scripted mock (`mock_llm.py`) that keys on the `RSI-PATCH` marker. That is
the point - the numbers are reproducible in CI with no network or API key.

## Run

```bash
zig build
python3 experiments/rsi/run.py
```

Writes `report.json` and `report.md`. Modes:

| Mode | RSI | Judge | Expected |
|---|---|---|---|
| `baseline` | off | - | fail |
| `rsi` | on | picks a | pass |
| `rsi_instruction` | on (instruction-only candidates) | picks a | pass |
| `rsi_no_judge` | on | baseline | fail |

Snapshot (mock): `baseline 0/6`, `rsi 6/6`, `rsi_instruction 6/6`,
`rsi_no_judge 0/6`.

## Regression gate

`run.py --expect "baseline=0:6,rsi=6:6,rsi_instruction=6:6,rsi_no_judge=0:6"`
exits non-zero when the matrix drifts; CI runs exactly that.

## Real provider

```bash
ZHARNESS_API_KEY=... python3 experiments/rsi/run.py --real \
  --provider deepseek --model <model>
```

The harness does not read `.env`; export the key first, e.g.
`set -a; . ./.env; set +a; export ZHARNESS_API_KEY="$DEEPSEEK_KEY"`.

The tasks are trivial, so a live model is expected to pass the baseline too;
swap in a harder task set to measure real uplift.

Snapshot (2026-12-08, `deepseek-v4-flash`, six tasks): baseline 6/6, rsi 6/6.
The RSI arm kept a winning `append_instruction` patch (`meta.jsonl` outcome
`win`), so propose -> probe -> judge -> apply works against a live model, but
the tasks are too easy to separate the arms. RSI cost ~2.5-3x wall time per
task. See `report.real.md`.

## Files

- `tasks.json` - fixed task set (`TASK-<id>` marker plus a file check).
- `mock_llm.py` - scripted OpenAI-compatible server (ollama endpoint).
- `run.py` - runner and report writer.
- `.work/` - per-task temp workspaces (gitignored).
