#!/bin/bash
set -e

echo "=== Clopus Watcher (Cloud Run) Starting ==="
echo "Target project: $GCP_PROJECT"
echo "Target region: $GCP_REGION"
echo "SQLite path: $SQLITE_PATH"

# === WATCHER MODE ===
WATCHER_MODE="${WATCHER_MODE:-autonomous}"
echo "Watcher mode: $WATCHER_MODE"

# === AUTHENTICATION SETUP ===
AUTH_MODE="${AUTH_MODE:-api-key}"
echo "Auth mode: $AUTH_MODE"

if [ "$AUTH_MODE" = "credentials" ]; then
    if [ -f "$HOME/.claude/.credentials.json" ]; then
        echo "Using mounted credentials.json for Claude"
    elif [ -f /secrets/credentials.json ]; then
        echo "Copying credentials from /secrets/"
        mkdir -p "$HOME/.claude"
        cp /secrets/credentials.json "$HOME/.claude/.credentials.json"
    else
        echo "ERROR: AUTH_MODE=credentials but no credentials.json found"
        exit 1
    fi
elif [ "$AUTH_MODE" = "api-key" ]; then
    if [ -z "$ANTHROPIC_API_KEY" ]; then
        echo "ERROR: AUTH_MODE=api-key but ANTHROPIC_API_KEY not set"
        exit 1
    fi
    echo "Using API key authentication for Claude"
else
    echo "ERROR: Invalid AUTH_MODE: $AUTH_MODE (use 'api-key' or 'credentials')"
    exit 1
fi

# === GCP AUTHENTICATION ===
if [ -n "$GOOGLE_APPLICATION_CREDENTIALS" ] && [ -f "$GOOGLE_APPLICATION_CREDENTIALS" ]; then
    echo "Authenticating with GCP service account..."
    gcloud auth activate-service-account --key-file="$GOOGLE_APPLICATION_CREDENTIALS"
elif [ -f /secrets/gcp-credentials.json ]; then
    echo "Authenticating with mounted GCP credentials..."
    gcloud auth activate-service-account --key-file=/secrets/gcp-credentials.json
else
    echo "Using default GCP credentials (metadata service or ADC)"
fi

# Set GCP project
if [ -n "$GCP_PROJECT" ]; then
    gcloud config set project "$GCP_PROJECT"
fi

# Validate gcloud is working
echo "Validating GCP access..."
if ! gcloud run services list --region="$GCP_REGION" --limit=1 >/dev/null 2>&1; then
    echo "ERROR: Cannot access Cloud Run services. Check GCP credentials and permissions."
    exit 1
fi
echo "GCP access validated"

# === DATABASE SETUP ===
# Create runs table with service-agnostic schema
sqlite3 "$SQLITE_PATH" "CREATE TABLE IF NOT EXISTS runs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    started_at TEXT NOT NULL,
    ended_at TEXT,
    namespace TEXT NOT NULL,
    mode TEXT NOT NULL DEFAULT 'autonomous',
    status TEXT NOT NULL DEFAULT 'running',
    pod_count INTEGER DEFAULT 0,
    error_count INTEGER DEFAULT 0,
    fix_count INTEGER DEFAULT 0,
    report TEXT,
    log TEXT
);"

# Create fixes table (pod_name is used for service_name in Cloud Run context)
sqlite3 "$SQLITE_PATH" "CREATE TABLE IF NOT EXISTS fixes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id INTEGER,
    timestamp TEXT NOT NULL,
    namespace TEXT NOT NULL,
    pod_name TEXT NOT NULL,
    error_type TEXT NOT NULL,
    error_message TEXT,
    fix_applied TEXT,
    status TEXT DEFAULT 'pending',
    FOREIGN KEY (run_id) REFERENCES runs(id)
);"

# Add run_id column if missing (migration)
sqlite3 "$SQLITE_PATH" "ALTER TABLE fixes ADD COLUMN run_id INTEGER;" 2>/dev/null || true

echo "Database initialized"

# === CREATE RUN RECORD ===
# Use project/region as the "namespace" identifier
TARGET_IDENTIFIER="${GCP_PROJECT}/${GCP_REGION}"
RUN_ID=$(sqlite3 "$SQLITE_PATH" "INSERT INTO runs (started_at, namespace, mode, status) VALUES (datetime('now'), '$TARGET_IDENTIFIER', '$WATCHER_MODE', 'running'); SELECT last_insert_rowid();")
echo "Created run #$RUN_ID"

# === GET LAST RUN TIME ===
LAST_RUN_TIME=$(sqlite3 "$SQLITE_PATH" "SELECT COALESCE(MAX(ended_at), '') FROM runs WHERE namespace = '$TARGET_IDENTIFIER' AND status != 'running' AND id != $RUN_ID;")
echo "Last run time: ${LAST_RUN_TIME:-'(first run)'}"

# === SELECT PROMPT ===
if [ "$WATCHER_MODE" = "report" ]; then
    PROMPT_FILE="/app/master-prompt-report-cloudrun.md"
else
    PROMPT_FILE="/app/master-prompt-autonomous-cloudrun.md"
fi

if [ ! -f "$PROMPT_FILE" ]; then
    echo "ERROR: Prompt file not found: $PROMPT_FILE"
    sqlite3 "$SQLITE_PATH" "UPDATE runs SET ended_at = datetime('now'), status = 'failed', report = 'Prompt file not found' WHERE id = $RUN_ID;"
    exit 1
fi

PROMPT=$(cat "$PROMPT_FILE")

# Replace environment variables in prompt
PROMPT=$(echo "$PROMPT" | sed "s|\$GCP_PROJECT|$GCP_PROJECT|g")
PROMPT=$(echo "$PROMPT" | sed "s|\$GCP_REGION|$GCP_REGION|g")
PROMPT=$(echo "$PROMPT" | sed "s|\$SQLITE_PATH|$SQLITE_PATH|g")
PROMPT=$(echo "$PROMPT" | sed "s|\$RUN_ID|$RUN_ID|g")
PROMPT=$(echo "$PROMPT" | sed "s|\$LAST_RUN_TIME|$LAST_RUN_TIME|g")
PROMPT=$(echo "$PROMPT" | sed "s|\$TARGET_IDENTIFIER|$TARGET_IDENTIFIER|g")

# === RUN CLAUDE ===
echo "Starting Claude Code..."

LOG_FILE="/data/watcher.log"
echo "=== Run #$RUN_ID started at $(date -Iseconds) ===" > "$LOG_FILE"
echo "Mode: $WATCHER_MODE | Project: $GCP_PROJECT | Region: $GCP_REGION" >> "$LOG_FILE"
echo "----------------------------------------" >> "$LOG_FILE"

# Capture output
OUTPUT_FILE="/tmp/claude_output_$RUN_ID.txt"
claude --dangerously-skip-permissions --verbose -p "$PROMPT" 2>&1 | tee -a "$LOG_FILE" | tee "$OUTPUT_FILE"

echo "=== Run #$RUN_ID Complete ===" | tee -a "$LOG_FILE"

# === PARSE REPORT ===
REPORT=""
if grep -q "===REPORT_START===" "$OUTPUT_FILE" 2>/dev/null; then
    REPORT=$(sed -n '/===REPORT_START===/,/===REPORT_END===/p' "$OUTPUT_FILE" | grep -v "===REPORT" | tr -d '\n' | tr -s ' ')
    echo "Parsed report: $REPORT"
fi

# Extract values from report with defaults
# Note: For Cloud Run, pod_count represents service_count
POD_COUNT=0
ERROR_COUNT=0
FIX_COUNT=0
STATUS="ok"

if [ -n "$REPORT" ]; then
    # Parse service_count (or pod_count for compatibility)
    PARSED=$(echo "$REPORT" | grep -o '"service_count"[[:space:]]*:[[:space:]]*[0-9]*' | grep -o '[0-9]*$')
    [ -z "$PARSED" ] && PARSED=$(echo "$REPORT" | grep -o '"pod_count"[[:space:]]*:[[:space:]]*[0-9]*' | grep -o '[0-9]*$')
    [ -n "$PARSED" ] && POD_COUNT=$PARSED

    # Parse error_count
    PARSED=$(echo "$REPORT" | grep -o '"error_count"[[:space:]]*:[[:space:]]*[0-9]*' | grep -o '[0-9]*$')
    [ -n "$PARSED" ] && ERROR_COUNT=$PARSED

    # Parse fix_count
    PARSED=$(echo "$REPORT" | grep -o '"fix_count"[[:space:]]*:[[:space:]]*[0-9]*' | grep -o '[0-9]*$')
    [ -n "$PARSED" ] && FIX_COUNT=$PARSED

    # Parse status
    PARSED=$(echo "$REPORT" | grep -o '"status"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')
    [ -n "$PARSED" ] && STATUS=$PARSED
fi

# Validate status is one of expected values
case "$STATUS" in
    ok|fixed|failed|issues_found|running) ;;
    *) STATUS="ok" ;;
esac

echo "Final values: services=$POD_COUNT errors=$ERROR_COUNT fixes=$FIX_COUNT status=$STATUS"

# Read full log (limit size to prevent issues)
FULL_LOG=$(head -c 100000 "$LOG_FILE" | sed "s/'/''/g")

# Escape report for SQL
REPORT_ESCAPED=$(echo "$REPORT" | sed "s/'/''/g")

# === UPDATE RUN RECORD ===
sqlite3 "$SQLITE_PATH" "UPDATE runs SET
    ended_at = datetime('now'),
    status = '$STATUS',
    pod_count = $POD_COUNT,
    error_count = $ERROR_COUNT,
    fix_count = $FIX_COUNT,
    report = '$REPORT_ESCAPED',
    log = '$FULL_LOG'
WHERE id = $RUN_ID;"

echo "Run #$RUN_ID completed with status: $STATUS"

# Cleanup
rm -f "$OUTPUT_FILE"
