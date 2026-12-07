# RSI experiment report

Fixed task set, scripted transport. The mock applies the proposed
patch only when the judge keeps it, so this measures the RSI
pipeline (propose -> probe -> judge -> apply), not model uplift.

| Mode | Passed | Total | Rate |
|---|---:|---:|---:|
| baseline | 0 | 6 | 0% |
| rsi | 6 | 6 | 100% |
| rsi_instruction | 6 | 6 | 100% |
| rsi_no_judge | 0 | 6 | 0% |

| Task | baseline | rsi | rsi_instruction | rsi_no_judge |
|---|---|---|---|---|
| t1 | fail | pass | pass | fail |
| t2 | fail | pass | pass | fail |
| t3 | fail | pass | pass | fail |
| t4 | fail | pass | pass | fail |
| t5 | fail | pass | pass | fail |
| t6 | fail | pass | pass | fail |
