# Clopus Watcher

A Claude Code-powered watcher that monitors services, detects errors, and applies hotfixes directly, or just writes a report on its findings.

**Supports both Kubernetes and Google Cloud Run.**

## Overview

Clopus Watcher runs as a CronJob that:
1. Monitors pods in a target namespace
2. Detects degraded pods (CrashLoopBackOff, Error, etc.)
3. Reads logs to understand the error
4. Execs into the pod, explores and applies a hotfix
5. Records the fix to SQLite & provides a report

A separate Dashboard deployment provides a web UI to view all detected errors and applied fixes.

## Prerequisites

**Cluster:**

- Kubernetes cluster
- Sealed Secrets (for API key / Claude Code Credentials file)

**Local (to build the images):**

- podman / docker / etc.
- kubectl
- container registry access

## Configuration

| Environment Variable | Description | Default |
|---------------------|-------------|---------|
| `TARGET_NAMESPACE` | Namespace to monitor | `default` |
| `AUTH_MODE` | Auth method: `api-key` or `credentials` | `api-key` |
| `WATCHER_MODE` | Watcher mode: `autonomous` or `watcher` | `autonomous` |
| `ANTHROPIC_API_KEY` | Claude API key (if AUTH_MODE=api-key) | - |
| `SQLITE_PATH` | Path to SQLite database | `/data/watcher.db` |

## Deployment

### Option 1: API Key (Recommended)

```bash
# 1. Create namespace
kubectl create namespace clopus-watcher

# 2. Create secret with API key
kubectl create secret generic claude-auth \
  --namespace clopus-watcher \
  --from-literal=api-key=sk-ant-xxxxx

# 3. Ensure AUTH_MODE=api-key in k8s/cronjob.yaml (default)

# 4. Deploy
./scripts/deploy.sh
```

### Option 2: Credentials File (OAuth)

```bash
# 1. Create namespace
kubectl create namespace clopus-watcher

# 2. Create secret from credentials file
kubectl create secret generic claude-credentials \
  --namespace clopus-watcher \
  --from-file=credentials.json=$HOME/.claude/.credentials.json

# 3. Edit k8s/cronjob.yaml:
#    - Set AUTH_MODE=credentials
#    - Uncomment claude-credentials volume and volumeMount

# 4. Deploy
./scripts/deploy.sh
```

---

## Cloud Run Deployment

Clopus Watcher can also monitor Google Cloud Run services. Instead of Kubernetes pods, it monitors Cloud Run services, revisions, and instances.

### What Cloud Run Watcher Does

1. Lists all Cloud Run services in a region
2. Checks service and revision health status
3. Reads Cloud Logging for errors (startup failures, OOM, timeouts)
4. In autonomous mode: rolls back to healthy revisions or updates configuration
5. Records all findings to SQLite & provides a report

### Prerequisites (Cloud Run)

- Google Cloud project with Cloud Run services
- `gcloud` CLI installed and authenticated
- Anthropic API key

### Quick Start (Cloud Run)

```bash
# Set your project and API key
export PROJECT_ID="your-gcp-project"
export ANTHROPIC_API_KEY="sk-ant-xxxxx"

# Optional: customize region and mode
export REGION="us-central1"
export WATCHER_MODE="report"  # or "autonomous"

# Deploy the watcher as a Cloud Run Job
./cloudrun/deploy-watcher.sh

# Deploy the dashboard (optional)
./cloudrun/deploy-dashboard.sh
```

### Cloud Run Configuration

| Environment Variable | Description | Default |
|---------------------|-------------|---------|
| `GCP_PROJECT` | GCP project to monitor | Current gcloud project |
| `GCP_REGION` | Region to monitor | `us-central1` |
| `WATCHER_MODE` | Mode: `autonomous` or `report` | `report` |
| `ANTHROPIC_API_KEY` | Claude API key | - |
| `SQLITE_PATH` | Path to SQLite database | `/data/watcher.db` |

### Cloud Run Watcher Modes

**Report Mode** (recommended for production):
- Detects issues but does NOT apply fixes
- Records findings with recommendations
- Safe for any environment

**Autonomous Mode** (use with caution):
- Detects issues AND applies fixes
- Can rollback to healthy revisions
- Can update service configuration (memory, timeout, concurrency)
- Requires `roles/run.developer` permission

### Building Images Locally

```bash
# Build watcher image (Cloud Run version)
docker build -f Dockerfile.watcher-cloudrun -t clopus-watcher-cloudrun .

# Build dashboard image
docker build -f Dockerfile.dashboard -t clopus-watcher-dashboard .
```

### Running the Watcher Manually

```bash
# Execute the Cloud Run Job manually
gcloud run jobs execute clopus-watcher --region=$REGION --project=$PROJECT_ID

# View execution logs
gcloud logging read "resource.type=cloud_run_job AND resource.labels.job_name=clopus-watcher" \
  --limit=100 --project=$PROJECT_ID
```

### Cloud Run Issues Detected

The watcher can detect and report on:

- Container startup failures
- Port configuration issues
- Memory limit exceeded (OOMKilled)
- Request timeouts
- Cold start problems
- Secret/environment variable issues
- Image pull failures
- VPC connector issues
- Scaling and concurrency problems

### IAM Permissions Required

The watcher service account needs these roles:

| Role | Purpose |
|------|---------|
| `roles/run.viewer` | List and describe Cloud Run services |
| `roles/run.developer` | Update services (autonomous mode only) |
| `roles/logging.viewer` | Read Cloud Logging |
| `roles/secretmanager.secretAccessor` | Access Anthropic API key |

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│  Kubernetes Cluster / GCP Cloud Run                            │
├─────────────────────────────────────────────────────────────────┤
│                                                                 │
│  ┌──────────────────────┐         ┌──────────────────────────┐ │
│  │  Watcher             │         │  Dashboard               │ │
│  │  (CronJob / Job)     │         │  (Deployment / Service)  │ │
│  │                      │         │                          │ │
│  │  • Check services    │         │  • HTTP Server           │ │
│  │  • Read logs         │         │  • View runs & fixes     │ │
│  │  • Apply fixes       │         │  • HTMX live updates     │ │
│  │  • Claude Code       │         │                          │ │
│  └──────────┬───────────┘         └──────────┬───────────────┘ │
│             │                                 │                 │
│             └────────────┬────────────────────┘                 │
│                          │                                      │
│                  ┌───────▼─────────┐                           │
│                  │   SQLite DB     │                           │
│                  │   (PVC/GCS)     │                           │
│                  └─────────────────┘                           │
│                                                                 │
└─────────────────────────────────────────────────────────────────┘
```
