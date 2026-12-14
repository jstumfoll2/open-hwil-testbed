# Open HWIL Testbed

A small, fully open-source, **unclassified hardware-in-the-loop (HWIL) testbed**
for a home bench: a fixed-rate simulation on Linux (JSBSim 6-DOF flight model,
sensor models, fault injection) with a real flight controller in the loop over
MAVLink, plus automated, requirement-style tests graded with signal temporal
logic (RTAMT).

The vehicle is a small, generic, civilian quadcopter (the public JSBSim F450
model). The flight controller is PX4: PX4 SITL first, then a real Pixhawk in
HITL mode.

> **Status:** M0 to M3 are done. 13 scenarios with 50 STL requirements
> pass with both the builtin controller and PX4 v1.15.4 SITL in lockstep
> through the MAVLink HIL bridge, and Monte Carlo batches map where they stop
> passing (for example, below 43 % thrust on one motor). All
> software-only milestones come before the hardware ones; see
> [Milestones](#milestones).

## Ground rules

These are non-negotiable for every file, issue and pull request in this repo.

- **Civilian and generic.** The vehicle is a small fixed-wing UAV or quadcopter
  using public models. No weapons, guidance-to-target, seeker or engagement
  content.
- **No employer material.** No code, data, models, documents or know-how
  specific to any employer or program. Everything comes from public sources and
  is written fresh.
- **Public by design.** Assume everything here is published. Contributors get
  any employer outside-activity or public-release approval they need before
  contributing.
- **Export control.** Stay with public, general-purpose material. When in
  doubt, leave it out.
- **Not for flight.** This is a test and learning bench. It is not certified,
  not safety-critical, and not for flying real aircraft.

## Quick start (software in the loop, no hardware)

Needs Linux (or macOS) and **Python 3.10 to 3.12** (RTAMT does not run on 3.13 yet).

```bash
git clone https://github.com/jstumfoll2/open-hwil-testbed
cd open-hwil-testbed
python3.12 -m venv .venv && . .venv/bin/activate
pip install -e ".[dev]"

hwil run scenarios/takeoff_hold_land.yaml     # one scenario, about 4 s of wall time
hwil suite scenarios/*.yaml --jobs 4          # all 13, with a suite report
hwil montecarlo montecarlo/motor_loss_sweep.yaml --runs 40 --jobs 4   # dispersed batch
pytest                                        # about 2 min; PX4 tests skip without PX4
hwil timing runs/<run A> runs/<run B>         # side-by-side frame timing report
hwil anomaly score runs/<run>                 # flag odd stretches against nominal flights
hwil draft "your test idea"                   # Claude drafts a scenario for review (needs .[ai] and a key)
```

To use the compiled executive (`hwil run --executive cpp`), build it first by
following [executive/README.md](executive/README.md).

`hwil run` prints a summary and writes a run folder under `runs/`:

| File | What it holds |
|---|---|
| `manifest.json` | git commit and dirty flag, config hash, seed, package versions, kernel and PREEMPT_RT flag, the fully resolved scenario, results, SHA-256 of every output |
| `log.csv` | one row per frame: state, commanded altitude, motor commands, wind, sensor values |
| `timing.csv` | per-frame lateness, compute time, controller I/O wait, overrun flag |
| `flight.png`, `track.png`, `motors.png`, `timing.png` | plots |
| `report.html` | summary, requirement results with robustness margins, plots, manifest |

Re-run any run from its manifest alone and check that it matches:

```bash
hwil reproduce runs/<run>/manifest.json
```

Builtin-controller runs in the default `afap` clock are deterministic, so the
re-run's log is bit-identical (the SHA-256 in the manifest must match).

## With PX4 SITL in the loop

Build PX4 once (see [docs/setup.md](docs/setup.md)), then:

```bash
PX4_DIR=~/src/PX4-Autopilot ci/run_px4_sitl.sh > px4.log 2>&1 &
hwil run scenarios/takeoff_hold_land.yaml --controller px4
```

The testbed listens on TCP 4560. PX4 connects, receives `HIL_SENSOR` and
`HIL_GPS`, and answers with `HIL_ACTUATOR_CONTROLS`. Arm, takeoff and land are
sent as normal MAVLink commands on UDP 14540. The same scenario and the same
requirements grade both controllers. To include PX4 in the test suite:

```bash
HWIL_PX4_DIR=~/src/PX4-Autopilot pytest -m px4
```

## How it fits together

```mermaid
flowchart LR
    subgraph HOST[Linux PC, PREEMPT_RT later]
        EXEC[Fixed-rate executive<br/>hwil.executive]
        FDM[JSBSim 6-DOF<br/>F450 quad]
        SENS[Sensor models<br/>IMU, GPS, baro, mag]
        FAULT[Fault injection]
        LOG[Logger + run manifest]
        EXEC --> FDM --> SENS
        EXEC --> FAULT
        EXEC --> LOG
    end
    subgraph FC[Flight controller]
        PX4[PX4 SITL now<br/>Pixhawk HITL in M8]
        BI[Builtin reference<br/>autopilot]
    end
    SENS -->|MAVLink HIL_SENSOR / HIL_GPS| PX4
    PX4 -->|HIL_ACTUATOR_CONTROLS| EXEC
    SENS -.-> BI -.-> EXEC
    subgraph TEST[Test and analysis]
        PYT[pytest + scenario YAML]
        STL[RTAMT STL requirements]
        REP[HTML report, timing stats]
    end
    PYT --> EXEC
    LOG --> STL --> REP
```

More in [docs/architecture.md](docs/architecture.md).

## Scenarios and requirements

A scenario is one YAML file with initial conditions, wind and turbulence,
sensor noise, a mission (`takeoff`, `goto`, `hold`, `land`), timed faults
(motor efficiency loss, GPS dropout, baro bias) and requirements written in STL:

```yaml
requirements:
  - id: REQ-ALT-001
    text: After 30 s, altitude stays within 5 m of the commanded loiter altitude while loitering.
    stl: "eventually[30s,30s](always((loiter > 0) -> (abs(alt_m - alt_cmd_m) <= 5.0)))"
```

Each requirement passes when its robustness is positive, and the robustness is
the margin in the spec's units. Format details: [docs/scenarios.md](docs/scenarios.md).

| Scenario | What it exercises |
|---|---|
| `takeoff_hold_land` | M1 reference: 20 m loiter in a light breeze |
| `altitude_steps` | climbs and descents between 10, 30 and 15 m |
| `waypoint_square` | four 30 m legs with pauses at the corners |
| `out_and_back_fast` | 80 m transit at 7 m/s and back |
| `crosswind_hold` | position hold in a steady 5 m/s crosswind |
| `long_hold_60m` | two-minute loiter at 60 m |
| `high_elevation_home` | home at 1650 m, facing east, local magnetic field |
| `motor_degraded` | one motor drops to 75 % efficiency in flight |
| `gps_dropout_hold` | 10 s GPS outage while holding |
| `baro_bias_step` | baro reads about 5 m low from mid-hold |
| `imu_bias` | constant accelerometer and gyro biases |
| `noisy_sensors` | four times the default noise on every sensor |
| `hold_with_faults` | motor loss, GPS dropout and baro step in one flight |

## Known limitations

- The builtin controller reads true state, not the sensor models. It tests the
  simulation plumbing; PX4 is the controller that exercises the sensors.
- The F450 model's landing gear is simplified. With PX4 in the loop, a takeoff
  in a steady wind above about 6 m/s with moderate turbulence can tip the
  vehicle over on the ground before liftoff, and the run aborts with
  "simulation diverged". Airborne, both controllers handle stronger wind.
- Drag is one isotropic term; there is no rotor drag, ground effect or
  propeller inflow model yet.
- HITL over serial is wired into the bridge but not yet tested on a Pixhawk.
- Frame timing on a stock (non-RT) kernel shows occasional overruns from VM
  stalls. In a 4-minute realtime soak on a shared cloud VM, the C++ executive had
  35 overruns of 62,727 frames and the Python executive had 87. The C++
  executive's compute p99 was 113 us, against 787 us for Python. See
  [docs/timing.md](docs/timing.md). Removing the overruns is the M7 goal on
  PREEMPT_RT.
- The C++ executive runs the builtin controller only and has no sensor models
  yet (see [executive/README.md](executive/README.md)).

## Repo layout

```
open-hwil-testbed/
  README.md          goals, ground rules, quick start
  LICENSE            Apache-2.0
  docs/              brief, architecture, setup, scenarios, Monte Carlo, timing,
                     anomaly detection, AI in test
  hwil/              Python package: executive, JSBSim wrapper, sensors,
                     builtin controller, MAVLink bridge (hwil/bridge),
                     manifest, requirements grading, reports, CLI
  executive/         C++ fixed-rate executive hwil_exec (M4); Trick later (M6)
  models/            JSBSim model overlays (F450 drag), anomaly baselines
  scenarios/         YAML scenario files (drafts/ holds unreviewed LLM drafts)
  montecarlo/        Monte Carlo batch definitions (dispersions over a scenario)
  tests/             pytest suite, including RTAMT-graded scenario tests
  tools/             helper scripts (anomaly baseline refit)
  ci/                scripts used by CI and the bench (PX4 SITL launcher)
  .github/workflows/ GitHub Actions (SIL tests on every push)
```

## Milestones

Reordered on 2026-11-09: everything that needs no hardware comes first
(M2 to M6), so the project keeps moving before the bench exists. The hardware
milestones (M7, M8) reuse all of it unchanged.

| # | Milestone | Needs hardware | Done when | Status |
|---|---|---|---|---|
| M0 | Repo, license, README, ground rules | no | Public repo exists with the brief | done |
| M1 | SIL loop: JSBSim + PX4 SITL, scripted takeoff/loiter/land | no | One command runs a scenario and produces plots | done |
| M2 | Test harness | no | 10+ scenarios with STL-graded requirements, an HTML report per run and a suite report, for both builtin and PX4 SITL | done: 13 scenarios, 50 requirements, all pass with both |
| M3 | Monte Carlo in SIL | no | Batch runs over wind, sensor-noise and fault dispersions, in parallel, with pass-rate and margin statistics | done: see [docs/montecarlo.md](docs/montecarlo.md) |
| M4 | Compiled executive and timing tooling | no | C++ fixed-rate loop with JSBSim, same scenarios and logs as Python; jitter and overrun report on a stock kernel; bridge latency measured in SITL | done: see [docs/timing.md](docs/timing.md) |
| M5 | AI-in-test add-on | no | Anomaly detection over run logs, plus LLM-drafted test cases reviewed by a human | done: see [docs/ai-in-test.md](docs/ai-in-test.md) |
| M6 | NASA Trick executive (optional) | no | Trick runs the loop with Monte Carlo of wind and sensor-noise cases in SIL | |
| M7 | Real-time baseline on PREEMPT_RT | Linux PC | cyclictest and in-loop jitter report; no overruns in a 30-minute run | overrun counter and timing log in place; bench PC guide and scripts in [docs/rt-kernel.md](docs/rt-kernel.md) |
| M8 | HITL with a real Pixhawk | Pixhawk | Same scenarios pass in SIL and HITL within stated tolerances; end-to-end latency measured | serial-link option in the bridge, untested |
| M9 | Write-up | no | Blog post or paper draft on lab engineering lessons | |

The full project brief is in [docs/brief.md](docs/brief.md).

## License

Apache License 2.0, see [LICENSE](LICENSE). JSBSim and its aircraft data
(LGPL-2.1), PX4 (BSD-3-Clause), pymavlink (LGPL-3.0) and RTAMT (BSD-3-Clause)
are used as external dependencies under their own licenses and are not copied
into this repo.
