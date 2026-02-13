#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES_DIR="$SCRIPT_DIR/templates"
RUNS_DIR="$SCRIPT_DIR/runs"
TIMEOUT="${HARUSPIS_TIMEOUT:-300}"

# Default model assignments per phase
SCOPE_MODEL="claude"
RESEARCH_MODEL="claude"
VERIFY_MODEL="gemini"
ADVERSARIAL_MODEL="codex"
RECONCILE_MODEL="claude"

usage() {
    cat >&2 <<EOF
Usage: haruspis.sh [OPTIONS] "RESEARCH QUESTION"

Adversarial research verification pipeline using multiple AI models.

Options:
  --scope-model MODEL        Model for scoping phase (default: claude)
  --research-model MODEL     Model for research phase (default: claude)
  --verify-model MODEL       Model for verification phase (default: gemini)
  --adversarial-model MODEL  Model for adversarial phase (default: codex)
  --reconcile-model MODEL    Model for reconciliation phase (default: claude)
  -h, --help                 Show this help message

MODEL must be one of: claude, gemini, codex

Environment variables:
  HARUSPIS_TIMEOUT  Per-phase timeout in seconds (default: 300)
EOF
    exit 1
}

# --- Argument parsing ---

QUERY=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --scope-model)       SCOPE_MODEL="$2"; shift 2 ;;
        --research-model)    RESEARCH_MODEL="$2"; shift 2 ;;
        --verify-model)      VERIFY_MODEL="$2"; shift 2 ;;
        --adversarial-model) ADVERSARIAL_MODEL="$2"; shift 2 ;;
        --reconcile-model)   RECONCILE_MODEL="$2"; shift 2 ;;
        -h|--help)           usage ;;
        -*)                  echo "Unknown option: $1" >&2; usage ;;
        *)
            if [[ -z "$QUERY" ]]; then
                QUERY="$1"
            else
                echo "Error: Multiple positional arguments provided. Wrap your question in quotes." >&2
                exit 1
            fi
            shift
            ;;
    esac
done

if [[ -z "$QUERY" ]]; then
    echo "Error: No research question provided." >&2
    usage
fi

# --- Validate model names ---

validate_model() {
    local model="$1" phase="$2"
    case "$model" in
        claude|gemini|codex) ;;
        *) echo "Error: Invalid model '$model' for $phase. Must be claude, gemini, or codex." >&2; exit 1 ;;
    esac
}

validate_model "$SCOPE_MODEL" "scope"
validate_model "$RESEARCH_MODEL" "research"
validate_model "$VERIFY_MODEL" "verify"
validate_model "$ADVERSARIAL_MODEL" "adversarial"
validate_model "$RECONCILE_MODEL" "reconcile"

# --- Prerequisite checks ---

check_models_needed() {
    local missing=()
    local checked=" "
    for model in "$SCOPE_MODEL" "$RESEARCH_MODEL" "$VERIFY_MODEL" "$ADVERSARIAL_MODEL" "$RECONCILE_MODEL"; do
        case "$checked" in
            *" $model "*) continue ;;
        esac
        checked="$checked$model "
        if ! command -v "$model" &>/dev/null; then
            missing+=("$model")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Error: Required CLI tools not found: ${missing[*]}" >&2
        echo "Install them before running haruspis." >&2
        exit 1
    fi
}

check_models_needed

# --- Setup run directory ---

RUN_DIR="$RUNS_DIR/$(date +%Y-%m-%d_%H-%M-%S)"
mkdir -p "$RUN_DIR"
echo "$QUERY" > "$RUN_DIR/query.txt"

echo "=== Haruspis Research Pipeline ===" >&2
echo "Question: $(echo "$QUERY" | head -1)..." >&2
echo "Run directory: $RUN_DIR" >&2
echo "" >&2

# --- Utility functions ---

strip_ansi() {
    sed $'s/\x1b\\[[0-9;]*[a-zA-Z]//g' | tr -d '\r'
}

# expand_template: reads a template file and replaces {PLACEHOLDER} tokens
# with values. Uses perl for multiline-safe replacement.
# Args: template_file PLACEHOLDER1 value1 PLACEHOLDER2 value2 ...
expand_template() {
    local template_file="$1"
    shift

    local content_file
    content_file="$(mktemp)"
    cp "$template_file" "$content_file"

    while [[ $# -ge 2 ]]; do
        local placeholder="$1"
        local value_file
        value_file="$(mktemp)"
        printf '%s' "$2" > "$value_file"
        shift 2

        # Use perl for safe multiline replacement
        perl -i -0777 -pe "
            BEGIN {
                open(my \$fh, '<', '$value_file') or die;
                local \$/;
                \$rep = <\$fh>;
                close(\$fh);
            }
            s/\{$placeholder\}/\$rep/g;
        " "$content_file"

        rm -f "$value_file"
    done

    cat "$content_file"
    rm -f "$content_file"
}

run_model() {
    local model="$1"
    local prompt_file="$2"
    local stderr_log="$3"
    local tmpfile
    tmpfile="$(mktemp)"

    # Build a wrapper script for the model call so we can background it cleanly
    local wrapper
    wrapper="$(mktemp)"
    case "$model" in
        claude)
            cat > "$wrapper" <<WRAPPER
#!/bin/bash
claude -p < "$prompt_file" > "$tmpfile" 2>"$stderr_log"
WRAPPER
            ;;
        gemini)
            cat > "$wrapper" <<WRAPPER
#!/bin/bash
gemini < "$prompt_file" > "$tmpfile" 2>"$stderr_log"
WRAPPER
            ;;
        codex)
            cat > "$wrapper" <<WRAPPER
#!/bin/bash
codex exec - --full-auto < "$prompt_file" > "$tmpfile" 2>"$stderr_log"
WRAPPER
            ;;
    esac
    chmod +x "$wrapper"

    # Run with portable timeout
    bash "$wrapper" &
    local pid=$!
    (sleep "$TIMEOUT" && kill "$pid" 2>/dev/null) &
    local watchdog=$!

    local exit_code=0
    wait "$pid" 2>/dev/null || exit_code=$?
    kill "$watchdog" 2>/dev/null
    wait "$watchdog" 2>/dev/null
    rm -f "$wrapper"

    if [[ $exit_code -eq 143 || $exit_code -eq 137 ]]; then
        echo "Error: $model timed out after ${TIMEOUT}s" >&2
        rm -f "$tmpfile"
        return 1
    elif [[ $exit_code -ne 0 ]]; then
        echo "Error: $model exited with code $exit_code (see $stderr_log)" >&2
        rm -f "$tmpfile"
        return 1
    fi

    # Strip ANSI and output
    cat "$tmpfile" | strip_ansi
    rm -f "$tmpfile"
}

run_phase() {
    local phase_num="$1"
    local phase_name="$2"
    local model="$3"
    local prompt_file="$4"
    local output_file="$RUN_DIR/$phase_num-$phase_name.md"
    local stderr_log="$RUN_DIR/$phase_num-$phase_name.stderr.log"

    echo "[${phase_num}/5] ${phase_name} (${model})..." >&2

    local output=""
    local attempt

    for attempt in 1 2; do
        if output="$(run_model "$model" "$prompt_file" "$stderr_log")"; then
            # Validate non-empty
            if [[ -n "$output" && ${#output} -ge 10 ]]; then
                break
            fi
            echo "  Warning: Empty or too-short output (${#output} chars)" >&2
        fi

        if [[ $attempt -eq 1 ]]; then
            echo "  Attempt 1 failed, retrying..." >&2
            sleep 2
        else
            echo "  Error: Phase $phase_num ($phase_name) failed after 2 attempts." >&2
            echo "  Check $stderr_log for details." >&2
            exit 1
        fi
    done

    printf '%s\n' "$output" > "$output_file"
    echo "  Done ($(wc -c < "$output_file" | tr -d ' ') bytes)" >&2
}

# --- Execute pipeline ---

# Write prompts to temp files to avoid argument-size and stdin issues.
# Each phase reads the previous phase's output from the run directory.

# Phase 1: Scope
PROMPT_FILE="$(mktemp)"
expand_template "$TEMPLATES_DIR/01-scope.md" "QUERY" "$QUERY" > "$PROMPT_FILE"
run_phase "01" "scope" "$SCOPE_MODEL" "$PROMPT_FILE"
rm -f "$PROMPT_FILE"

# Phase 2: Research
PROMPT_FILE="$(mktemp)"
expand_template "$TEMPLATES_DIR/02-research.md" \
    "QUERY" "$QUERY" \
    "SCOPE_OUTPUT" "$(cat "$RUN_DIR/01-scope.md")" > "$PROMPT_FILE"
run_phase "02" "research" "$RESEARCH_MODEL" "$PROMPT_FILE"
rm -f "$PROMPT_FILE"

# Phase 3: Verify
PROMPT_FILE="$(mktemp)"
expand_template "$TEMPLATES_DIR/03-verify.md" \
    "QUERY" "$QUERY" \
    "SCOPE_OUTPUT" "$(cat "$RUN_DIR/01-scope.md")" \
    "RESEARCH_OUTPUT" "$(cat "$RUN_DIR/02-research.md")" > "$PROMPT_FILE"
run_phase "03" "verify" "$VERIFY_MODEL" "$PROMPT_FILE"
rm -f "$PROMPT_FILE"

# Phase 4: Adversarial
PROMPT_FILE="$(mktemp)"
expand_template "$TEMPLATES_DIR/04-adversarial.md" \
    "QUERY" "$QUERY" \
    "SCOPE_OUTPUT" "$(cat "$RUN_DIR/01-scope.md")" \
    "RESEARCH_OUTPUT" "$(cat "$RUN_DIR/02-research.md")" \
    "VERIFY_OUTPUT" "$(cat "$RUN_DIR/03-verify.md")" > "$PROMPT_FILE"
run_phase "04" "adversarial" "$ADVERSARIAL_MODEL" "$PROMPT_FILE"
rm -f "$PROMPT_FILE"

# Phase 5: Reconcile
PROMPT_FILE="$(mktemp)"
expand_template "$TEMPLATES_DIR/05-reconcile.md" \
    "QUERY" "$QUERY" \
    "RESEARCH_OUTPUT" "$(cat "$RUN_DIR/02-research.md")" \
    "VERIFY_OUTPUT" "$(cat "$RUN_DIR/03-verify.md")" \
    "ADVERSARIAL_OUTPUT" "$(cat "$RUN_DIR/04-adversarial.md")" > "$PROMPT_FILE"
run_phase "05" "reconcile" "$RECONCILE_MODEL" "$PROMPT_FILE"
rm -f "$PROMPT_FILE"

echo "" >&2
echo "=== Pipeline complete ===" >&2
echo "Results: $RUN_DIR/" >&2
echo "Final report: $RUN_DIR/05-reconcile.md" >&2
