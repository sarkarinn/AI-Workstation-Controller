# Reliability harness

Measures how often a model gets real Godot work right, by running each task many times and grading every run automatically. It answers "what can I trust the local model with?" with a pass rate and a confidence range, not a feeling.

## How it keeps every model to the same rules

- **Same instructions.** Every model gets `rules.md` as its system prompt (its hash is saved with each result, so results from different rule versions are never mixed up).
- **Same tools.** `list_files`, `read_file`, `write_file`, `run_tests` (headless Godot 4.7.2) and `finish`. Nothing else.
- **Same limits.** Each task sets a step limit and a time limit.
- **Same grading.** Each task has a hidden Godot test (`grade.gd`, never shown to the model) that decides pass or fail. A question task is graded on the facts the answer must contain and the made-up names it must not.
- **A watchdog** stops and labels the usual ways a run gets stuck: `loop` (the same call three times running), `no-action` (talks without using a tool, or says it is done without changing anything), `step-limit`, `time-limit` and `engine-error`. `wrong` means it finished but the grade failed.

Model-written code only runs inside the `awc-harness-godot` container, with no network and only that run's copy of the project mounted.

## Running it

Needs Docker Desktop and Python 3 on Windows (standard library only).

```powershell
docker build -t awc-harness-godot:1.0 harness\godot          # once
python -I harness\run.py --runs 20                            # all tasks, local model (llama-swap on 11435)
python -I harness\run.py --task fix-health --runs 5           # one task
python -I harness\run.py --url https://<provider>/v1 --model <name> --key-env HARNESS_API_KEY --label cloud
```

Any OpenAI-style endpoint works, so a cloud model can be measured under exactly the same rules. Put its key in an environment variable and pass the variable's name; the key is never written to the results.

Results go to `runtime\harness\<time>-<label>\`: `summary.md` (pass rate and 95% range per task, and how the failures broke down), `results.jsonl` (one line per run) and `transcripts\` (every step of every run).

## Reading the numbers

The 95% range (a Wilson score interval) is the honest part: 18 passes out of 20 means the true rate is very likely between 70% and 97%. More runs narrow it. About 20 runs separate "usually works" from "often fails"; telling 90% from 95% apart needs a few hundred.

## Tasks

Each task is a folder in `tasks\`: `task.json` (the request and limits), `project\` (the Godot project the model starts from, with its visible tests), `grade.gd` (the hidden grade) and `solution\` (a known-good answer, used to check the grader itself: the starting project must fail the grade and the solution must pass).

| Task | Kind |
|---|---|
| `explain-scene` | Answer a question from a scene and scripts, without inventing names |
| `fix-health` | Fix two bugs in a health component without changing how it is used |
| `port-godot3` | Port a Godot 3 script to Godot 4 |
| `write-inventory` | Build a stacking inventory from a written spec |
| `write-inventory-steps` | The same inventory cut into three prepared steps, each with its own check and one retry |

A staged task lists `stages` in `task.json` (a prompt and a check from `steps\` for each) and `retries`. When the model says a step is done, the harness runs that step's check; a failure goes back to the model until its retries are used up, then the next step starts. The hidden grade still decides the result.

## Through Aider

`aider_run.py` runs the unstaged tasks through [Aider](https://aider.chat) and grades them the same way (build `harness\aider` first). Aider uses its own instructions, and its container has network access so it can reach the model. It was tried in December 2026 and did no better than the harness's own loop; see `docs/HISTORY-2026-12.md`, item 45.
