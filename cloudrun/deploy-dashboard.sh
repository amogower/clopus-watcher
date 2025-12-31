#!/bin/bash
set -e

# Deploy Clopus Watcher Dashboard as a Cloud Run Service
# The dashboard provides a web UI to view watcher runs and fixes

# Configuration (override these with environment variables)
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project)}"
REGION="${REGION:-us-central1}"
SERVICE_NAME="${SERVICE_NAME:-clopus-watcher-dashboard}"
IMAGE_NAME="${IMAGE_NAME:-gcr.io/${PROJECT_ID}/clopus-watcher-dashboard}"
ALLOW_UNAUTHENTICATED="${ALLOW_UNAUTHENTICATED:-false}"

echo "=== Clopus Watcher Dashboard Deployment ==="
echo "Project: $PROJECT_ID"
echo "Region: $REGION"
echo "Service: $SERVICE_NAME"
echo "Allow Unauthenticated: $ALLOW_UNAUTHENTICATED"
echo ""

# Enable required APIs
echo "Enabling required APIs..."
gcloud services enable run.googleapis.com --project="$PROJECT_ID"
gcloud services enable cloudbuild.googleapis.com --project="$PROJECT_ID"

# Create Cloud Storage bucket for SQLite database (shared with watcher)
BUCKET_NAME="${PROJECT_ID}-clopus-watcher-data"
echo "Using Cloud Storage bucket: $BUCKET_NAME"
if ! gsutil ls "gs://$BUCKET_NAME" >/dev/null 2>&1; then
    echo "Creating bucket..."
    gsutil mb -l "$REGION" "gs://$BUCKET_NAME"
fi

# Build and push the Docker image
echo "Building and pushing Docker image..."
cd "$(dirname "$0")/.."
gcloud builds submit \
    --tag "$IMAGE_NAME" \
    --project="$PROJECT_ID" \
    -f Dockerfile.dashboard \
    .

# Create service account for the dashboard
SA_NAME="clopus-dashboard-sa"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
echo "Setting up service account: $SA_EMAIL"

if ! gcloud iam service-accounts describe "$SA_EMAIL" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$SA_NAME" \
        --display-name="Clopus Dashboard Service Account" \
        --project="$PROJECT_ID"
fi

# Grant Storage access for reading SQLite database
gsutil iam ch "serviceAccount:${SA_EMAIL}:objectViewer" "gs://$BUCKET_NAME"

# Deploy the Cloud Run Service
echo "Deploying Cloud Run Service..."
gcloud run deploy "$SERVICE_NAME" \
    --image="$IMAGE_NAME" \
    --region="$REGION" \
    --project="$PROJECT_ID" \
    --service-account="$SA_EMAIL" \
    --set-env-vars="SQLITE_PATH=/data/watcher.db,PORT=8080" \
    --memory="256Mi" \
    --cpu="1" \
    --min-instances=0 \
    --max-instances=2 \
    --port=8080 \
    --allow-unauthenticated=$ALLOW_UNAUTHENTICATED

# Get the service URL
SERVICE_URL=$(gcloud run services describe "$SERVICE_NAME" --region="$REGION" --project="$PROJECT_ID" --format='value(status.url)')

echo ""
echo "=== Deployment Complete ==="
echo ""
echo "Dashboard URL: $SERVICE_URL"
echo ""
if [ "$ALLOW_UNAUTHENTICATED" = "false" ]; then
    echo "NOTE: The dashboard requires authentication. To access it:"
    echo "  1. Use 'gcloud run services proxy $SERVICE_NAME --region=$REGION' for local access"
    echo "  2. Or grant 'roles/run.invoker' to users who need access"
    echo ""
fi
echo "To view service details:"
echo "  gcloud run services describe $SERVICE_NAME --region=$REGION --project=$PROJECT_ID"
