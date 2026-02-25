#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES_DIR="$SCRIPT_DIR/templates"
RUNS_DIR="$SCRIPT_DIR/runs"
TIMEOUT="${HARUSPIS_TIMEOUT:-600}"
VERIFY_THRESHOLD="${HARUSPIS_VERIFY_THRESHOLD:-5}"

# Default model assignments per phase
SCOPE_MODEL="sonnet"
RESEARCH_MODEL="sonnet"
VERIFY_MODEL="gemini"
ADVERSARIAL_MODEL="sonnet"
RECONCILE_MODEL="opus"

usage() {
    cat >&2 <<EOF
Usage: haruspis.sh [OPTIONS] "RESEARCH QUESTION"

Adversarial research verification pipeline using multiple AI models.

Options:
  --scope-model MODEL        Model for scoping phase (default: sonnet)
  --research-model MODEL     Model for research phase (default: sonnet)
  --verify-model MODEL       Model for verification phase (default: gemini)
  --adversarial-model MODEL  Model for adversarial phase (default: sonnet)
  --reconcile-model MODEL    Model for reconciliation phase (default: opus)
  --context FILE             Reference document to include (repeatable)
  --no-search                Disable web search for all models
  --resume DIR               Resume a partial run from the given run directory
  -h, --help                 Show this help message

MODEL must be one of: opus, sonnet, haiku, claude, claude-*, gemini
  opus/sonnet/haiku  — Claude CLI with --model tier selection
  claude             — Claude CLI with default model
  claude-*           — Claude CLI with explicit model ID (e.g. claude-sonnet-4-6)
  gemini             — Gemini CLI

Environment variables:
  HARUSPIS_TIMEOUT           Per-phase timeout in seconds (default: 600)
  HARUSPIS_VERIFY_THRESHOLD  Reliability rating below which re-research triggers (default: 5)
EOF
    exit 1
}

# --- Argument parsing ---

QUERY=""
RESUME_DIR=""
CONTEXT_FILES=()
WEB_SEARCH=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --scope-model)       SCOPE_MODEL="$2"; shift 2 ;;
        --research-model)    RESEARCH_MODEL="$2"; shift 2 ;;
        --verify-model)      VERIFY_MODEL="$2"; shift 2 ;;
        --adversarial-model) ADVERSARIAL_MODEL="$2"; shift 2 ;;
        --reconcile-model)   RECONCILE_MODEL="$2"; shift 2 ;;
        --context)
            if [[ ! -f "$2" ]]; then
                echo "Error: Context file not found: $2" >&2
                exit 1
            fi
            CONTEXT_FILES+=("$2")
            shift 2
            ;;
        --no-search)         WEB_SEARCH=0; shift ;;
        --resume)            RESUME_DIR="$2"; shift 2 ;;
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

if [[ -n "$RESUME_DIR" && -z "$QUERY" ]]; then
    # Recover query from the previous run
    if [[ -f "$RESUME_DIR/query.txt" ]]; then
        QUERY="$(cat "$RESUME_DIR/query.txt")"
    else
        echo "Error: --resume directory has no query.txt" >&2
        exit 1
    fi
fi

if [[ -z "$QUERY" ]]; then
    echo "Error: No research question provided." >&2
    usage
fi

# --- Build context block from reference documents ---

CONTEXT_BLOCK=""
if [[ ${#CONTEXT_FILES[@]} -gt 0 ]]; then
    CONTEXT_BLOCK=$'\n## Reference Documents\n'
    for ctx_file in "${CONTEXT_FILES[@]}"; do
        local_name="$(basename "$ctx_file")"
        CONTEXT_BLOCK+=$'\n### '"$local_name"$'\n```\n'
        CONTEXT_BLOCK+="$(cat "$ctx_file")"
        CONTEXT_BLOCK+=$'\n```\n'
    done
    echo "Loaded ${#CONTEXT_FILES[@]} context file(s)" >&2
fi

# --- Model resolution helpers ---

# Maps a model name to the CLI binary (claude or gemini)
resolve_model_binary() {
    case "$1" in
        claude|opus|sonnet|haiku|claude-*) echo "claude" ;;
        gemini) echo "gemini" ;;
    esac
}

# Maps a model name to the --model flag value (empty = use CLI default)
resolve_model_flag() {
    case "$1" in
        opus|sonnet|haiku) echo "$1" ;;
        claude-*)          echo "$1" ;;
        *)                 echo ""   ;;  # bare "claude" or "gemini"
    esac
}

# --- Validate model names ---

validate_model() {
    local model="$1" phase="$2"
    case "$model" in
        claude|opus|sonnet|haiku|claude-*|gemini) ;;
        *) echo "Error: Invalid model '$model' for $phase. Must be opus, sonnet, haiku, claude, claude-*, or gemini." >&2; exit 1 ;;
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
        local binary
        binary="$(resolve_model_binary "$model")"
        case "$checked" in
            *" $binary "*) continue ;;
        esac
        checked="$checked$binary "
        if ! command -v "$binary" &>/dev/null; then
            missing+=("$binary")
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

if [[ -n "$RESUME_DIR" ]]; then
    RUN_DIR="$RESUME_DIR"
    # Remove stale INCOMPLETE marker on resume
    rm -f "$RUN_DIR/INCOMPLETE"
    echo "=== Haruspis Research Pipeline (RESUMING) ===" >&2
else
    RUN_DIR="$RUNS_DIR/$(date +%Y-%m-%d_%H-%M-%S)"
    mkdir -p "$RUN_DIR"
    echo "$QUERY" > "$RUN_DIR/query.txt"
    echo "=== Haruspis Research Pipeline ===" >&2
fi

echo "Question: $(echo "$QUERY" | head -1)..." >&2
echo "Run directory: $RUN_DIR" >&2
if [[ "$WEB_SEARCH" -eq 1 ]]; then
    echo "Web search: enabled" >&2
else
    echo "Web search: disabled" >&2
fi
echo "" >&2

# --- Cleanup & incomplete marker ---

PIPELINE_COMPLETE=0
TEMP_FILES=()
TICKER_PID=""

register_temp() { TEMP_FILES+=("$1"); }

cleanup() {
    local exit_code=$?
    # Stop ticker if running
    if [[ -n "$TICKER_PID" ]]; then
        kill "$TICKER_PID" 2>/dev/null || true
        wait "$TICKER_PID" 2>/dev/null || true
        TICKER_PID=""
    fi
    # Kill any lingering background jobs
    jobs -p 2>/dev/null | while read -r pid; do
        kill "$pid" 2>/dev/null || true
    done
    # Remove temp files
    for f in "${TEMP_FILES[@]}"; do
        rm -f "$f" 2>/dev/null
    done
    # Mark incomplete if pipeline didn't finish
    if [[ "$PIPELINE_COMPLETE" -ne 1 && -d "$RUN_DIR" ]]; then
        echo "INCOMPLETE — pipeline exited with code $exit_code at $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$RUN_DIR/INCOMPLETE"
        update_run_json "status" "incomplete"
        echo "" >&2
        echo "Pipeline incomplete. Marker written to $RUN_DIR/INCOMPLETE" >&2
        echo "Resume with: ./haruspis.sh --resume \"$RUN_DIR\"" >&2
    fi
}
trap cleanup EXIT INT TERM

# --- run.json status tracking ---

init_run_json() {
    cat > "$RUN_DIR/run.json" <<ENDJSON
{
  "query": $(printf '%s' "$QUERY" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))'),
  "status": "running",
  "web_search": $([ "$WEB_SEARCH" -eq 1 ] && echo "true" || echo "false"),
  "context_files": $(printf '%s\n' "${CONTEXT_FILES[@]:-}" | python3 -c 'import sys,json; lines=[l.strip() for l in sys.stdin if l.strip()]; print(json.dumps(lines))'),
  "models": {
    "scope": "$SCOPE_MODEL",
    "research": "$RESEARCH_MODEL",
    "verify": "$VERIFY_MODEL",
    "adversarial": "$ADVERSARIAL_MODEL",
    "reconcile": "$RECONCILE_MODEL"
  },
  "started_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "phases": {}
}
ENDJSON
}

update_run_json() {
    local key="$1" value="$2"
    python3 -c "
import json, sys
with open('$RUN_DIR/run.json', 'r') as f:
    d = json.load(f)
keys = '$key'.split('.')
obj = d
for k in keys[:-1]:
    obj = obj.setdefault(k, {})
try:
    obj[keys[-1]] = json.loads('$value')
except (json.JSONDecodeError, ValueError):
    obj[keys[-1]] = '$value'
with open('$RUN_DIR/run.json', 'w') as f:
    json.dump(d, f, indent=2)
" 2>/dev/null || true
}

init_run_json

# --- Utility functions ---

strip_ansi() {
    sed $'s/\x1b\\[[0-9;]*[a-zA-Z]//g' | tr -d '\r'
}

# Progress ticker — prints elapsed time every 15s while a phase runs
start_ticker() {
    local phase_label="$1"
    (
        local elapsed=0
        while true; do
            sleep 15
            elapsed=$((elapsed + 15))
            local mins=$((elapsed / 60))
            local secs=$((elapsed % 60))
            printf "  ... %s still running (%dm%02ds)\n" "$phase_label" "$mins" "$secs" >&2
        done
    ) &
    TICKER_PID=$!
}

stop_ticker() {
    if [[ -n "$TICKER_PID" ]]; then
        kill "$TICKER_PID" 2>/dev/null || true
        wait "$TICKER_PID" 2>/dev/null || true
        TICKER_PID=""
    fi
}

# expand_template: reads a template file and replaces {PLACEHOLDER} tokens
# with values. Uses perl for multiline-safe replacement.
# Args: template_file PLACEHOLDER1 value1 PLACEHOLDER2 value2 ...
expand_template() {
    local template_file="$1"
    shift

    local content_file
    content_file="$(mktemp)"
    register_temp "$content_file"
    cp "$template_file" "$content_file"

    while [[ $# -ge 2 ]]; do
        local placeholder="$1"
        local value_file
        value_file="$(mktemp)"
        register_temp "$value_file"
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
    register_temp "$tmpfile"

    local binary flag
    binary="$(resolve_model_binary "$model")"
    flag="$(resolve_model_flag "$model")"

    # Build the model command with web search flags
    local cmd
    case "$binary" in
        claude)
            local model_arg=""
            if [[ -n "$flag" ]]; then
                model_arg=" --model $flag"
            fi
            if [[ "$WEB_SEARCH" -eq 1 ]]; then
                cmd="claude -p${model_arg} --allowedTools 'WebSearch,WebFetch' < \"$prompt_file\" > \"$tmpfile\" 2>\"$stderr_log\""
            else
                cmd="claude -p${model_arg} < \"$prompt_file\" > \"$tmpfile\" 2>\"$stderr_log\""
            fi
            ;;
        gemini)
            # Gemini: -p "" for headless mode, stdin provides the prompt
            # Gemini models have built-in search grounding
            if [[ "$WEB_SEARCH" -eq 1 ]]; then
                cmd="gemini -y -p '' < \"$prompt_file\" > \"$tmpfile\" 2>\"$stderr_log\""
            else
                cmd="gemini -y -p '' < \"$prompt_file\" > \"$tmpfile\" 2>\"$stderr_log\""
            fi
            ;;
    esac

    # Portable timeout: run in background with watchdog
    bash -c "$cmd" &
    local pid=$!
    ( sleep "$TIMEOUT" && kill "$pid" 2>/dev/null ) &
    local watchdog=$!

    local exit_code=0
    wait "$pid" 2>/dev/null || exit_code=$?
    kill "$watchdog" 2>/dev/null
    wait "$watchdog" 2>/dev/null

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
    strip_ansi < "$tmpfile"
    rm -f "$tmpfile"
}

run_phase() {
    local phase_num="$1"
    local phase_name="$2"
    local model="$3"
    local prompt_file="$4"
    local output_file="$RUN_DIR/$phase_num-$phase_name.md"
    local stderr_log="$RUN_DIR/$phase_num-$phase_name.stderr.log"

    local prompt_bytes
    prompt_bytes="$(wc -c < "$prompt_file" | tr -d ' ')"
    echo "[${phase_num}/5] ${phase_name} (${model}) — prompt: ${prompt_bytes} bytes" >&2

    local phase_start
    phase_start="$(date +%s)"
    update_run_json "phases.${phase_num}-${phase_name}.status" "running"
    update_run_json "phases.${phase_num}-${phase_name}.model" "$model"
    update_run_json "phases.${phase_num}-${phase_name}.started_at" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    # Start progress ticker (only in foreground phases — not inside subshells)
    local use_ticker=0
    if [[ -z "${IN_SUBSHELL:-}" ]]; then
        start_ticker "$phase_name"
        use_ticker=1
    fi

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
            [[ "$use_ticker" -eq 1 ]] && stop_ticker
            local phase_end
            phase_end="$(date +%s)"
            update_run_json "phases.${phase_num}-${phase_name}.status" "failed"
            update_run_json "phases.${phase_num}-${phase_name}.duration_seconds" "$((phase_end - phase_start))"
            echo "  Error: Phase $phase_num ($phase_name) failed after 2 attempts." >&2
            echo "  Check $stderr_log for details." >&2
            exit 1
        fi
    done

    [[ "$use_ticker" -eq 1 ]] && stop_ticker

    printf '%s\n' "$output" > "$output_file"

    local phase_end
    phase_end="$(date +%s)"
    local duration=$((phase_end - phase_start))
    local output_bytes
    output_bytes="$(wc -c < "$output_file" | tr -d ' ')"

    update_run_json "phases.${phase_num}-${phase_name}.status" "done"
    update_run_json "phases.${phase_num}-${phase_name}.duration_seconds" "$duration"
    update_run_json "phases.${phase_num}-${phase_name}.output_bytes" "$output_bytes"

    echo "  Done (${output_bytes} bytes, ${duration}s)" >&2
}

# --- Resume helper ---

# Returns 0 (true) if a phase output file already exists and is non-trivial.
phase_done() {
    local file="$1"
    [[ -f "$file" ]] && [[ "$(wc -c < "$file" | tr -d ' ')" -ge 10 ]]
}

# --- Extract verify reliability rating ---

extract_reliability_rating() {
    local verify_file="$1"
    # Look for "Overall Reliability Rating: X/10" or similar patterns
    local rating
    rating=$(grep -ioE '(overall reliability|reliability rating)[^0-9]*([0-9]+)' "$verify_file" 2>/dev/null \
        | grep -oE '[0-9]+' | tail -1) || true
    if [[ -n "$rating" && "$rating" -ge 1 && "$rating" -le 10 ]] 2>/dev/null; then
        echo "$rating"
    else
        echo ""
    fi
}

# --- Execute pipeline ---

# Phase 1: Scope
if phase_done "$RUN_DIR/01-scope.md"; then
    echo "[01/5] scope — skipped (output exists)" >&2
else
    PROMPT_FILE="$(mktemp)"
    register_temp "$PROMPT_FILE"
    expand_template "$TEMPLATES_DIR/01-scope.md" \
        "QUERY" "$QUERY" \
        "CONTEXT" "$CONTEXT_BLOCK" > "$PROMPT_FILE"
    run_phase "01" "scope" "$SCOPE_MODEL" "$PROMPT_FILE"
    rm -f "$PROMPT_FILE"
fi

# Phase 2: Research
if phase_done "$RUN_DIR/02-research.md"; then
    echo "[02/5] research — skipped (output exists)" >&2
else
    PROMPT_FILE="$(mktemp)"
    register_temp "$PROMPT_FILE"
    expand_template "$TEMPLATES_DIR/02-research.md" \
        "QUERY" "$QUERY" \
        "CONTEXT" "$CONTEXT_BLOCK" \
        "SCOPE_OUTPUT" "$(cat "$RUN_DIR/01-scope.md")" > "$PROMPT_FILE"
    run_phase "02" "research" "$RESEARCH_MODEL" "$PROMPT_FILE"
    rm -f "$PROMPT_FILE"
fi

# Phases 3 & 4 run in parallel (adversarial doesn't depend on verify output)
VERIFY_PID=""
ADVERSARIAL_PID=""

# Phase 3: Verify (background)
if phase_done "$RUN_DIR/03-verify.md"; then
    echo "[03/5] verify — skipped (output exists)" >&2
else
    (
        export IN_SUBSHELL=1
        PROMPT_FILE="$(mktemp)"
        expand_template "$TEMPLATES_DIR/03-verify.md" \
            "QUERY" "$QUERY" \
            "CONTEXT" "$CONTEXT_BLOCK" \
            "RESEARCH_OUTPUT" "$(cat "$RUN_DIR/02-research.md")" > "$PROMPT_FILE"
        run_phase "03" "verify" "$VERIFY_MODEL" "$PROMPT_FILE"
        rm -f "$PROMPT_FILE"
    ) &
    VERIFY_PID=$!
fi

# Phase 4: Adversarial (background)
if phase_done "$RUN_DIR/04-adversarial.md"; then
    echo "[04/5] adversarial — skipped (output exists)" >&2
else
    (
        export IN_SUBSHELL=1
        PROMPT_FILE="$(mktemp)"
        expand_template "$TEMPLATES_DIR/04-adversarial.md" \
            "QUERY" "$QUERY" \
            "CONTEXT" "$CONTEXT_BLOCK" \
            "RESEARCH_OUTPUT" "$(cat "$RUN_DIR/02-research.md")" > "$PROMPT_FILE"
        run_phase "04" "adversarial" "$ADVERSARIAL_MODEL" "$PROMPT_FILE"
        rm -f "$PROMPT_FILE"
    ) &
    ADVERSARIAL_PID=$!
fi

# Progress ticker for parallel phases
if [[ -n "$VERIFY_PID" || -n "$ADVERSARIAL_PID" ]]; then
    start_ticker "verify+adversarial"
fi

# Wait for both parallel phases
PARALLEL_FAILED=0
if [[ -n "$VERIFY_PID" ]]; then
    if ! wait "$VERIFY_PID"; then
        echo "Error: Verify phase failed." >&2
        PARALLEL_FAILED=1
    fi
fi
if [[ -n "$ADVERSARIAL_PID" ]]; then
    if ! wait "$ADVERSARIAL_PID"; then
        echo "Error: Adversarial phase failed." >&2
        PARALLEL_FAILED=1
    fi
fi

stop_ticker

if [[ "$PARALLEL_FAILED" -ne 0 ]]; then
    echo "One or more parallel phases failed. Aborting." >&2
    exit 1
fi

# --- Conditional re-research loop ---
# If the verify phase gave a low reliability rating, re-run research with corrections.

RERESEARCH_DONE=0
if [[ -f "$RUN_DIR/03-verify.md" ]]; then
    RELIABILITY_RATING="$(extract_reliability_rating "$RUN_DIR/03-verify.md")"
    if [[ -n "$RELIABILITY_RATING" ]]; then
        echo "" >&2
        echo "Verification reliability rating: ${RELIABILITY_RATING}/10 (threshold: ${VERIFY_THRESHOLD})" >&2
        update_run_json "reliability_rating" "$RELIABILITY_RATING"

        if [[ "$RELIABILITY_RATING" -lt "$VERIFY_THRESHOLD" ]]; then
            echo "Rating below threshold — triggering re-research with corrections..." >&2

            if phase_done "$RUN_DIR/02-research-v2.md"; then
                echo "[02b/5] re-research — skipped (output exists)" >&2
            else
                PROMPT_FILE="$(mktemp)"
                register_temp "$PROMPT_FILE"
                expand_template "$TEMPLATES_DIR/02-research.md" \
                    "QUERY" "$QUERY" \
                    "CONTEXT" "$CONTEXT_BLOCK" \
                    "SCOPE_OUTPUT" "$(cat "$RUN_DIR/01-scope.md")" > "$PROMPT_FILE"

                # Append verification corrections to the prompt
                cat >> "$PROMPT_FILE" <<'RERESEARCH'

## IMPORTANT: Corrections From Prior Verification

A previous research attempt was rated poorly by an independent verifier. Below are the verification results with corrections. Address each correction in your revised research. Do NOT repeat the same errors.

RERESEARCH
                cat "$RUN_DIR/03-verify.md" >> "$PROMPT_FILE"

                run_phase "02b" "research-v2" "$RESEARCH_MODEL" "$PROMPT_FILE"
                rm -f "$PROMPT_FILE"
            fi

            # Swap in the improved research for reconciliation
            cp "$RUN_DIR/02-research.md" "$RUN_DIR/02-research-v1.md"
            cp "$RUN_DIR/02-research-v2.md" "$RUN_DIR/02-research.md"
            RERESEARCH_DONE=1
            echo "  Re-research complete. Original saved as 02-research-v1.md" >&2

            # Re-run verify on the improved research
            if ! phase_done "$RUN_DIR/03-verify-v2.md"; then
                echo "" >&2
                echo "Re-verifying improved research..." >&2
                PROMPT_FILE="$(mktemp)"
                register_temp "$PROMPT_FILE"
                expand_template "$TEMPLATES_DIR/03-verify.md" \
                    "QUERY" "$QUERY" \
                    "CONTEXT" "$CONTEXT_BLOCK" \
                    "RESEARCH_OUTPUT" "$(cat "$RUN_DIR/02-research.md")" > "$PROMPT_FILE"
                run_phase "03b" "verify-v2" "$VERIFY_MODEL" "$PROMPT_FILE"
                rm -f "$PROMPT_FILE"

                # Use the new verify for reconciliation
                cp "$RUN_DIR/03-verify.md" "$RUN_DIR/03-verify-v1.md"
                cp "$RUN_DIR/03-verify-v2.md" "$RUN_DIR/03-verify.md"
            fi
        else
            echo "Rating OK — no re-research needed." >&2
        fi
    else
        echo "" >&2
        echo "Could not extract reliability rating from verify output — skipping re-research check." >&2
    fi
fi

# Phase 5: Reconcile
if phase_done "$RUN_DIR/05-reconcile.md"; then
    echo "[05/5] reconcile — skipped (output exists)" >&2
else
    PROMPT_FILE="$(mktemp)"
    register_temp "$PROMPT_FILE"
    expand_template "$TEMPLATES_DIR/05-reconcile.md" \
        "QUERY" "$QUERY" \
        "CONTEXT" "$CONTEXT_BLOCK" \
        "SCOPE_OUTPUT" "$(cat "$RUN_DIR/01-scope.md")" \
        "RESEARCH_OUTPUT" "$(cat "$RUN_DIR/02-research.md")" \
        "VERIFY_OUTPUT" "$(cat "$RUN_DIR/03-verify.md")" \
        "ADVERSARIAL_OUTPUT" "$(cat "$RUN_DIR/04-adversarial.md")" > "$PROMPT_FILE"
    run_phase "05" "reconcile" "$RECONCILE_MODEL" "$PROMPT_FILE"
    rm -f "$PROMPT_FILE"
fi

# --- Finalize ---

PIPELINE_COMPLETE=1
rm -f "$RUN_DIR/INCOMPLETE"
update_run_json "status" "complete"
update_run_json "completed_at" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [[ "$RERESEARCH_DONE" -eq 1 ]]; then
    update_run_json "reresearch_triggered" "true"
fi

echo "" >&2
echo "=== Pipeline complete ===" >&2
echo "Results: $RUN_DIR/" >&2
echo "Final report: $RUN_DIR/05-reconcile.md" >&2
echo "Run metadata: $RUN_DIR/run.json" >&2
