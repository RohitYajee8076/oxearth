# Benchmarks

## Local engine overhead

**OxEarth 0.3.0 · macOS · arm64 · Python 3.12.16 · 25 runs per metric · 2026-12-17 UTC**

This run used synthetic inputs and a real loopback WebSocket. It didn't read `.env`, call a model, capture the screen, or drive an app or browser. These numbers aren't end-to-end task latency or a comparison with another product.

| Metric | p50 (ms) | p95 (ms) | max (ms) |
|---|---:|---:|---:|
| `grammar_stream_guard` | 0.029 | 0.034 | 0.041 |
| `safety_gate` | 0.075 | 0.098 | 0.194 |
| `frame_settle_wakeup` | 0.021 | 0.033 | 0.034 |
| `habit_memory_lookup` | 0.023 | 0.026 | 0.037 |
| `endpoint_ms` | 1 | 1 | 1 |
| `feedback_ms` | 1 | 1 | 1 |
| `pointer_ms` | 1 | 1 | 1 |
| `action_ms` | 1 | 1 | 1 |
| `answer_ms` | 2 | 2 | 3 |
| `done_ms` | 3 | 3 | 7 |

[Raw samples and summary](benchmarks/local-runtime.json). The p50 is the median; the p95 uses nearest rank (`ceil(0.95 × N)`). All runs are included.

### What ran

- **Grammar:** Assemble a five-line plan from seven-character chunks and parse each complete line.
- **Safety:** Classify three actions: navigation without DNS, an external Send, and the protected `Command + Q` shortcut.
- **Frame settle:** Measure from a changed frame entering the ring to its waiter's return. The quiet period is disabled; this doesn't time screen capture or full post-action settle.
- **Habit memory:** Retrieve hints from 30 synthetic patterns. Seeding and reloading the patterns are outside the timed lookup.
- **Orbit:** Authenticate both ends of a loopback WebSocket, submit a task, and confirm the engine dispatches a resolved Accessibility action before the fixture finishes streaming. The client returns a synthetic verified result. The harness checks the six clocks against the saved orbit.

The four standalone tests use a high-resolution monotonic timer. The orbit clocks are **cumulative milestones** from orbit creation, after `task.run` reaches the engine. They exclude connection setup and authentication and are recorded as whole milliseconds, with a minimum of 1 ms. Don't add them together.

| Clock | Milestone |
|---|---|
| `endpoint_ms` | First planner line reaches the producer, before parsing. |
| `feedback_ms` | First nonempty `say` line is processed, before the `working` update. |
| `pointer_ms` | A native action has its target rectangle or coordinates. This doesn't time an on-screen highlight. |
| `action_ms` | First action is about to execute or dispatch; it hasn't been verified yet. |
| `answer_ms` | Planner's `done` line is processed. |
| `done_ms` | Orbit reaches a terminal state, before final persistence and `task.done`. |

### Reproduce

From the checkout after `make venv`:

```sh
.venv/bin/python scripts/bench_clocks.py --runs 25 --out benchmarks/local-runtime.json
```

`make bench` runs a separate offline browser/workflow benchmark.

## Pointer coordinate mapping

`make bench-pointer` sends Accessibility points through the production screenshot-pixel transform and back. The largest error was **0.835432 pt** (0.84 pt rounded) across four simulated display layouts, including a display with a negative origin. The test limit is 1 pt. This is coordinate quantization error, not a measure of how well a model identifies a control.
