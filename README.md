# Haruspis

Adversarial research verification pipeline that orchestrates multiple AI CLI tools (Claude, Gemini, Codex) to research, verify, and stress-test answers to complex questions.

## Prerequisites

Install the following CLI tools:

- [Claude Code](https://docs.anthropic.com/en/docs/claude-code) — `claude`
- [Gemini CLI](https://github.com/google-gemini/gemini-cli) — `gemini`
- [Codex CLI](https://github.com/openai/codex) — `codex`

All three must be on your `$PATH` and authenticated.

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

Valid model values: `claude`, `gemini`, `codex`

### Timeout

Set per-phase timeout (default 300s):

```bash
HARUSPIS_TIMEOUT=600 ./haruspis.sh "Your question"
```

## Pipeline Phases

| Phase | Default Model | Description |
|-------|--------------|-------------|
| 1. Scope | Claude | Breaks the question into sub-questions and defines research boundaries |
| 2. Research | Claude | Deep research addressing each sub-question with confidence ratings |
| 3. Verify | Gemini | Fact-checks the research findings claim-by-claim |
| 4. Adversarial | Codex | Challenges conclusions, finds biases and logical weaknesses |
| 5. Reconcile | Claude | Synthesizes all perspectives into a final balanced report |

## Output

Each run creates a timestamped directory under `runs/`:

```
runs/2026-02-13_14-30-00/
├── query.txt
├── 01-scope.md
├── 02-research.md
├── 03-verify.md
├── 04-adversarial.md
├── 05-reconcile.md
├── 01-scope.stderr.log
├── 02-research.stderr.log
├── 03-verify.stderr.log
├── 04-adversarial.stderr.log
└── 05-reconcile.stderr.log
```

The final reconciled report is in `05-reconcile.md`.
