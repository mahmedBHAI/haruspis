# Haruspis

Adversarial research verification pipeline that orchestrates multiple AI CLI tools (Claude, Gemini) to research, verify, and stress-test answers to complex questions.

## Prerequisites

Install the following CLI tools:

- [Claude Code](https://docs.anthropic.com/en/docs/claude-code) — `claude`
- [Gemini CLI](https://github.com/google-gemini/gemini-cli) — `gemini`
Both must be on your `$PATH` and authenticated.

## Usage

```bash
./haruspis.sh "What is the current state of quantum computing?"
```

### Model overrides

Each phase defaults to a specific model, but you can override any of them:

```bash
./haruspis.sh \
  --verify-model claude \
  --adversarial-model gemini \
  "Your research question here"
```

Valid model values: `opus`, `sonnet`, `haiku`, `claude`, `claude-*`, `gemini`

| Value | CLI binary | `--model` flag |
|-------|-----------|----------------|
| `opus` | `claude` | `--model opus` |
| `sonnet` | `claude` | `--model sonnet` |
| `haiku` | `claude` | `--model haiku` |
| `claude` | `claude` | *(none — CLI default)* |
| `claude-*` | `claude` | `--model claude-sonnet-4-6` etc. |
| `gemini` | `gemini` | *(none)* |

Example with tiered models:

```bash
# Use Haiku for cheap scoping, Sonnet for research, Opus for final synthesis
./haruspis.sh \
  --scope-model haiku \
  --research-model sonnet \
  --reconcile-model opus \
  "Your research question here"
```

### Reference documents

Attach context files to ground the research in specific documents:

```bash
./haruspis.sh \
  --context report.pdf \
  --context data.csv \
  "What trends are emerging from this data?"
```

The `--context` flag is repeatable. File contents are injected into all phase prompts.

### Web search

Web search is **enabled by default** for all models that support it:
- **Claude**: Uses `WebSearch` and `WebFetch` tools
- **Gemini**: Uses built-in search grounding
Disable with `--no-search` if you want models to rely only on training data.

### Timeout

Set per-phase timeout (default 600s):

```bash
HARUSPIS_TIMEOUT=600 ./haruspis.sh "Your question"
```

### Resume

If a run fails partway through, resume it:

```bash
./haruspis.sh --resume runs/2026-02-13_14-30-00
```

Completed phases are skipped automatically. An `INCOMPLETE` marker file is written on failure with the resume command.

### Re-research threshold

If the verification phase rates research reliability below a threshold, the pipeline automatically re-runs the research phase with corrections. Default threshold is 5/10:

```bash
HARUSPIS_VERIFY_THRESHOLD=6 ./haruspis.sh "Your question"
```

## Pipeline Phases

| Phase | Default Model | Description |
|-------|--------------|-------------|
| 1. Scope | Sonnet | Breaks the question into sub-questions and defines research boundaries |
| 2. Research | Sonnet | Deep research addressing each sub-question with confidence ratings |
| 3. Verify | Gemini | Fact-checks the research findings claim-by-claim |
| 4. Adversarial | Sonnet | Challenges conclusions, finds biases and logical weaknesses |
| 5. Reconcile | Opus | Synthesizes all perspectives into a final balanced report |

Phases 3 and 4 run **in parallel**. If verification scores below the threshold, phases 2 and 3 re-run before reconciliation.

## Output

Each run creates a timestamped directory under `runs/`:

```
runs/2026-02-13_14-30-00/
├── query.txt                  # Original question
├── run.json                   # Run metadata (models, durations, status)
├── 01-scope.md
├── 02-research.md
├── 03-verify.md
├── 04-adversarial.md
├── 05-reconcile.md            # Final report
├── 01-scope.stderr.log
├── 02-research.stderr.log
├── 03-verify.stderr.log
├── 04-adversarial.stderr.log
├── 05-reconcile.stderr.log
├── 02-research-v1.md          # (if re-research triggered) original research
├── 02-research-v2.md          # (if re-research triggered) improved research
├── 03-verify-v1.md            # (if re-research triggered) original verification
├── 03-verify-v2.md            # (if re-research triggered) re-verification
└── INCOMPLETE                 # (only if pipeline didn't finish)
```

The final reconciled report is in `05-reconcile.md`.

### run.json

Tracks per-run metadata:

```json
{
  "query": "...",
  "status": "complete",
  "web_search": true,
  "context_files": ["report.pdf"],
  "models": {
    "scope": "sonnet",
    "research": "sonnet",
    "verify": "gemini",
    "adversarial": "sonnet",
    "reconcile": "opus"
  },
  "started_at": "2026-02-13T14:30:00Z",
  "completed_at": "2026-02-13T14:45:00Z",
  "reliability_rating": 7,
  "phases": {
    "01-scope": { "status": "done", "model": "sonnet", "duration_seconds": 45, "output_bytes": 4263 },
    "02-research": { "status": "done", "model": "sonnet", "duration_seconds": 120, "output_bytes": 9511 }
  }
}
```
