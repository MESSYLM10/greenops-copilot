#!/usr/bin/env bash
###############################################################################
# GreenOps Copilot — bootstrap.sh
#
# Run this ONCE from GCP Cloud Shell before triggering Cloud Build.
# It creates the resources that Cloud Build depends on:
#   - tfstate GCS bucket
#   - Artifact Registry repo (so Cloud Build can push images)
#   - Build artifacts bucket
#   - Required APIs
#   - Cloud Build SA IAM permissions
#
# Usage (Cloud Shell):
#   export PROJECT_ID=your-gcp-project-id
#   bash scripts/bootstrap.sh
###############################################################################

set -euo pipefail

PROJECT_ID="${PROJECT_ID:?ERROR: set PROJECT_ID first — export PROJECT_ID=your-project-id}"
REGION="${REGION:-us-central1}"
TFSTATE_BUCKET="${PROJECT_ID}-tfstate"
ARTIFACTS_BUCKET="${PROJECT_ID}-build-artifacts"

GREEN='\033[1;32m'; BLUE='\033[1;34m'; YELLOW='\033[1;33m'; RED='\033[1;31m'; NC='\033[0m'
step()  { echo -e "\n${BLUE}▶ $*${NC}"; }
ok()    { echo -e "  ${GREEN}✔ $*${NC}"; }
warn()  { echo -e "  ${YELLOW}⚠ $*${NC}"; }

###############################################################################
step "1/7 — Verifying authentication"
###############################################################################
gcloud auth list --filter=status:ACTIVE --format="value(account)" | head -1 || {
  echo -e "${RED}Not authenticated. Run: gcloud auth login${NC}"
  exit 1
}
gcloud config set project "$PROJECT_ID" --quiet
ok "Authenticated. Project set to: $PROJECT_ID"

###############################################################################
step "2/7 — Enabling required APIs (~3 min on first run)"
###############################################################################
APIS=(
  cloudresourcemanager.googleapis.com
  iam.googleapis.com
  artifactregistry.googleapis.com
  storage.googleapis.com
  cloudbuild.googleapis.com
  run.googleapis.com
  bigquery.googleapis.com
  firestore.googleapis.com
  pubsub.googleapis.com
  cloudscheduler.googleapis.com
  monitoring.googleapis.com
  secretmanager.googleapis.com
  generativelanguage.googleapis.com
  aiplatform.googleapis.com
)

gcloud services enable "${APIS[@]}" --project="$PROJECT_ID" --quiet
ok "APIs enabled."

###############################################################################
step "3/7 — Creating Terraform state bucket"
###############################################################################
if gsutil ls "gs://${TFSTATE_BUCKET}" >/dev/null 2>&1; then
  ok "State bucket already exists: gs://${TFSTATE_BUCKET}"
else
  gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://${TFSTATE_BUCKET}"
  gsutil versioning set on "gs://${TFSTATE_BUCKET}"
  ok "Created: gs://${TFSTATE_BUCKET} (versioning on)"
fi

###############################################################################
step "4/7 — Creating build artifacts bucket"
###############################################################################
if gsutil ls "gs://${ARTIFACTS_BUCKET}" >/dev/null 2>&1; then
  ok "Artifacts bucket already exists."
else
  gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://${ARTIFACTS_BUCKET}"
  ok "Created: gs://${ARTIFACTS_BUCKET}"
fi

###############################################################################
step "5/7 — Creating Artifact Registry repository"
###############################################################################
if gcloud artifacts repositories describe greenops-copilot \
     --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  ok "Artifact Registry repo already exists."
else
  gcloud artifacts repositories create greenops-copilot \
    --repository-format=docker \
    --location="$REGION" \
    --description="GreenOps Copilot container images" \
    --project="$PROJECT_ID"
  ok "Created Artifact Registry repo: greenops-copilot"
fi

###############################################################################
step "6/7 — Granting Cloud Build service account permissions"
###############################################################################

# Get the default Cloud Build SA
CB_SA="$(gcloud projects describe "$PROJECT_ID" \
  --format='value(projectNumber)')@cloudbuild.gserviceaccount.com"

echo "  Cloud Build SA: $CB_SA"

ROLES=(
  roles/run.admin
  roles/artifactregistry.writer
  roles/iam.serviceAccountUser
  roles/secretmanager.secretAccessor
  roles/logging.logWriter
  roles/storage.objectAdmin
  roles/bigquery.admin
  roles/datastore.owner
  roles/pubsub.admin
  roles/cloudscheduler.admin
  roles/monitoring.admin
)

for ROLE in "${ROLES[@]}"; do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:$CB_SA" \
    --role="$ROLE" \
    --quiet 2>/dev/null
  echo "    + $ROLE"
done

# Also allow Cloud Build to act as the orchestrator SA (created by Terraform)
# We pre-create it here so Cloud Build can impersonate it
if ! gcloud iam service-accounts describe \
     "greenops-orchestrator@${PROJECT_ID}.iam.gserviceaccount.com" \
     --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud iam service-accounts create greenops-orchestrator \
    --display-name="GreenOps ADK Orchestrator" \
    --project="$PROJECT_ID"
  ok "Pre-created orchestrator SA (Terraform will manage its roles)."
fi

gcloud iam service-accounts add-iam-policy-binding \
  "greenops-orchestrator@${PROJECT_ID}.iam.gserviceaccount.com" \
  --member="serviceAccount:$CB_SA" \
  --role="roles/iam.serviceAccountUser" \
  --project="$PROJECT_ID" --quiet

ok "Cloud Build SA permissions granted."

###############################################################################
step "7/7 — Storing API keys in Secret Manager"
###############################################################################

echo ""
echo -e "  ${YELLOW}You need two API keys:${NC}"
echo "  • Electricity Maps API key — free tier at https://www.electricitymaps.com/free-tier-api"
echo "  • Gemini API key — from https://aistudio.google.com/app/apikey"
echo ""

store_secret() {
  local SECRET_ID="$1"
  local PROMPT="$2"

  # Check if secret already has a version
  if gcloud secrets versions list "$SECRET_ID" \
       --project="$PROJECT_ID" --format="value(name)" 2>/dev/null | grep -q .; then
    warn "Secret '$SECRET_ID' already has a version — skipping. Run 'gcloud secrets versions add $SECRET_ID --data-file=-' to update."
    return
  fi

  # Create secret if it doesn't exist
  if ! gcloud secrets describe "$SECRET_ID" \
       --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud secrets create "$SECRET_ID" \
      --replication-policy=automatic \
      --project="$PROJECT_ID"
  fi

  read -r -s -p "  $PROMPT (input hidden): " KEY_VALUE
  echo ""
  if [ -n "$KEY_VALUE" ]; then
    printf '%s' "$KEY_VALUE" | \
      gcloud secrets versions add "$SECRET_ID" \
        --data-file=- \
        --project="$PROJECT_ID"
    ok "Stored secret: $SECRET_ID"
  else
    warn "Empty value — skipping $SECRET_ID. You must add it manually before Cloud Build runs."
  fi
}

store_secret "electricity-maps-api-key" "Paste your Electricity Maps API key"
store_secret "gemini-api-key"           "Paste your Gemini API key"

###############################################################################
echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}  Bootstrap complete.${NC}"
echo ""
echo -e "  Next step — push code to GitHub, then run:"
echo ""
echo -e "  ${BLUE}gcloud builds submit . \\${NC}"
echo -e "  ${BLUE}  --config=cloudbuild.yaml \\${NC}"
echo -e "  ${BLUE}  --substitutions=SHORT_SHA=\$(git rev-parse --short HEAD),_REGION=${REGION}${NC}"
echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
