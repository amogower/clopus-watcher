#!/bin/bash
set -e

# Deploy Clopus Watcher as a Cloud Run Job
# This script sets up the watcher to monitor Cloud Run services in your project

# Configuration (override these with environment variables)
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project)}"
REGION="${REGION:-us-central1}"
JOB_NAME="${JOB_NAME:-clopus-watcher}"
WATCHER_MODE="${WATCHER_MODE:-report}"  # 'autonomous' or 'report'
SCHEDULE="${SCHEDULE:-*/5 * * * *}"     # Every 5 minutes
IMAGE_NAME="${IMAGE_NAME:-gcr.io/${PROJECT_ID}/clopus-watcher-cloudrun}"

echo "=== Clopus Watcher Cloud Run Deployment ==="
echo "Project: $PROJECT_ID"
echo "Region: $REGION"
echo "Job Name: $JOB_NAME"
echo "Mode: $WATCHER_MODE"
echo "Schedule: $SCHEDULE"
echo ""

# Check for required secrets
if [ -z "$ANTHROPIC_API_KEY" ]; then
    echo "ERROR: ANTHROPIC_API_KEY environment variable is required"
    echo "Set it with: export ANTHROPIC_API_KEY=sk-ant-..."
    exit 1
fi

# Enable required APIs
echo "Enabling required APIs..."
gcloud services enable run.googleapis.com --project="$PROJECT_ID"
gcloud services enable cloudscheduler.googleapis.com --project="$PROJECT_ID"
gcloud services enable secretmanager.googleapis.com --project="$PROJECT_ID"
gcloud services enable cloudbuild.googleapis.com --project="$PROJECT_ID"

# Create secret for Anthropic API key if it doesn't exist
echo "Setting up Anthropic API key secret..."
if ! gcloud secrets describe anthropic-api-key --project="$PROJECT_ID" >/dev/null 2>&1; then
    echo "$ANTHROPIC_API_KEY" | gcloud secrets create anthropic-api-key \
        --data-file=- \
        --project="$PROJECT_ID"
else
    echo "$ANTHROPIC_API_KEY" | gcloud secrets versions add anthropic-api-key \
        --data-file=- \
        --project="$PROJECT_ID"
fi

# Create Cloud Storage bucket for SQLite database (shared state)
BUCKET_NAME="${PROJECT_ID}-clopus-watcher-data"
echo "Setting up Cloud Storage bucket: $BUCKET_NAME"
if ! gsutil ls "gs://$BUCKET_NAME" >/dev/null 2>&1; then
    gsutil mb -l "$REGION" "gs://$BUCKET_NAME"
fi

# Build and push the Docker image
echo "Building and pushing Docker image..."
cd "$(dirname "$0")/.."
gcloud builds submit \
    --tag "$IMAGE_NAME" \
    --project="$PROJECT_ID" \
    -f Dockerfile.watcher-cloudrun \
    .

# Create service account for the watcher
SA_NAME="clopus-watcher-sa"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
echo "Setting up service account: $SA_EMAIL"

if ! gcloud iam service-accounts describe "$SA_EMAIL" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$SA_NAME" \
        --display-name="Clopus Watcher Service Account" \
        --project="$PROJECT_ID"
fi

# Grant required permissions
echo "Granting permissions to service account..."
# Cloud Run Viewer - to list and describe services
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:$SA_EMAIL" \
    --role="roles/run.viewer" \
    --quiet

# Cloud Run Developer - to update services (autonomous mode only)
if [ "$WATCHER_MODE" = "autonomous" ]; then
    gcloud projects add-iam-policy-binding "$PROJECT_ID" \
        --member="serviceAccount:$SA_EMAIL" \
        --role="roles/run.developer" \
        --quiet
fi

# Logs Viewer - to read Cloud Logging
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:$SA_EMAIL" \
    --role="roles/logging.viewer" \
    --quiet

# Secret Accessor - to read API key
gcloud secrets add-iam-policy-binding anthropic-api-key \
    --member="serviceAccount:$SA_EMAIL" \
    --role="roles/secretmanager.secretAccessor" \
    --project="$PROJECT_ID" \
    --quiet

# Storage Object Admin - for SQLite database bucket
gsutil iam ch "serviceAccount:${SA_EMAIL}:objectAdmin" "gs://$BUCKET_NAME"

# Create/Update the Cloud Run Job
echo "Deploying Cloud Run Job..."
gcloud run jobs create "$JOB_NAME" \
    --image="$IMAGE_NAME" \
    --region="$REGION" \
    --project="$PROJECT_ID" \
    --service-account="$SA_EMAIL" \
    --set-env-vars="GCP_PROJECT=$PROJECT_ID,GCP_REGION=$REGION,WATCHER_MODE=$WATCHER_MODE,SQLITE_PATH=/data/watcher.db" \
    --set-secrets="ANTHROPIC_API_KEY=anthropic-api-key:latest" \
    --memory="1Gi" \
    --cpu="1" \
    --max-retries=0 \
    --task-timeout="10m" \
    --execute-now=false \
    2>/dev/null || \
gcloud run jobs update "$JOB_NAME" \
    --image="$IMAGE_NAME" \
    --region="$REGION" \
    --project="$PROJECT_ID" \
    --service-account="$SA_EMAIL" \
    --set-env-vars="GCP_PROJECT=$PROJECT_ID,GCP_REGION=$REGION,WATCHER_MODE=$WATCHER_MODE,SQLITE_PATH=/data/watcher.db" \
    --set-secrets="ANTHROPIC_API_KEY=anthropic-api-key:latest" \
    --memory="1Gi" \
    --cpu="1" \
    --max-retries=0 \
    --task-timeout="10m"

# Create Cloud Scheduler job
SCHEDULER_JOB_NAME="${JOB_NAME}-scheduler"
echo "Setting up Cloud Scheduler: $SCHEDULER_JOB_NAME"

# Get the Cloud Run Job URI
JOB_URI="https://${REGION}-run.googleapis.com/apis/run.googleapis.com/v1/namespaces/${PROJECT_ID}/jobs/${JOB_NAME}:run"

# Create scheduler service account if needed
SCHEDULER_SA="clopus-scheduler-sa"
SCHEDULER_SA_EMAIL="${SCHEDULER_SA}@${PROJECT_ID}.iam.gserviceaccount.com"
if ! gcloud iam service-accounts describe "$SCHEDULER_SA_EMAIL" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$SCHEDULER_SA" \
        --display-name="Clopus Watcher Scheduler" \
        --project="$PROJECT_ID"
fi

# Grant Cloud Run Invoker role
gcloud run jobs add-iam-policy-binding "$JOB_NAME" \
    --member="serviceAccount:$SCHEDULER_SA_EMAIL" \
    --role="roles/run.invoker" \
    --region="$REGION" \
    --project="$PROJECT_ID" \
    --quiet

# Create or update the scheduler job
gcloud scheduler jobs create http "$SCHEDULER_JOB_NAME" \
    --location="$REGION" \
    --schedule="$SCHEDULE" \
    --uri="$JOB_URI" \
    --http-method=POST \
    --oauth-service-account-email="$SCHEDULER_SA_EMAIL" \
    --project="$PROJECT_ID" \
    2>/dev/null || \
gcloud scheduler jobs update http "$SCHEDULER_JOB_NAME" \
    --location="$REGION" \
    --schedule="$SCHEDULE" \
    --uri="$JOB_URI" \
    --http-method=POST \
    --oauth-service-account-email="$SCHEDULER_SA_EMAIL" \
    --project="$PROJECT_ID"

echo ""
echo "=== Deployment Complete ==="
echo ""
echo "Watcher Job: https://console.cloud.google.com/run/jobs/details/${REGION}/${JOB_NAME}/executions?project=${PROJECT_ID}"
echo "Scheduler: https://console.cloud.google.com/cloudscheduler?project=${PROJECT_ID}"
echo ""
echo "To run the watcher manually:"
echo "  gcloud run jobs execute $JOB_NAME --region=$REGION --project=$PROJECT_ID"
echo ""
echo "To view logs:"
echo "  gcloud logging read 'resource.type=cloud_run_job AND resource.labels.job_name=$JOB_NAME' --limit=100 --project=$PROJECT_ID"
