# tools/

Helper scripts that work on run folders. The main ones live in the `hwil`
package so they are importable from tests:

- `hwil run` / `hwil reproduce` / `hwil validate` (`hwil/cli.py`)
- plots and `report.html` (`hwil/report.py`)
- STL grading of any `log.csv` (`hwil/requirements.py`)

- `hwil suite` and `hwil montecarlo` for many runs at once (`hwil/suite.py`,
  `hwil/montecarlo.py`)

- `hwil anomaly fit` / `hwil anomaly score` for log anomaly detection
  (`hwil/anomaly.py`, see [docs/anomaly.md](../docs/anomaly.md))

Scripts here:

- `fit_anomaly_baseline.sh` regenerates `models/anomaly/baseline_builtin.json`
  from nominal runs.

Real-time host scripts in `rt/` (see [docs/rt-kernel.md](../docs/rt-kernel.md)):

- `rt/build_rt_kernel.sh` builds a mainline PREEMPT_RT kernel as RPMs or .debs.
- `rt/tune_host.sh` isolates a core and tunes the host (dry run unless `--apply`).
- `rt/check_rt.sh` reports whether the machine is ready for real-time runs.
- `rt/baseline.sh` runs cyclictest idle and under load and writes `summary.json`.
