#!/usr/bin/env bash
# levelup_2.sh — promote the :level_2 image to the live dinoquest Cloud Run
# service and shift 100% traffic to it.
#
# Project is hardcoded to io26-keynote-demo-starter (the starter project
# where level_2 is promoted on the live Cloud Run service).
#
# This script does NOT delete old revisions — the previous revision stays
# around so you can roll back during the demo. Use reset-starter.sh for cleanup.
#
# Set DRY_RUN=1 to print intended commands without executing destructive ones.

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────
PROJECT_ID="io26-keynote-demo-starter"
REGION="${REGION:-us-central1}"
AR_REPO="${AR_REPO:-dinoquest}"
IMAGE_NAME="${IMAGE_NAME:-app}"
TAG="${TAG:-level_2}"
SERVICE_NAME="${SERVICE_NAME:-dinoquest}"
DRY_RUN="${DRY_RUN:-0}"

IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}/${IMAGE_NAME}:${TAG}"

# ── Helpers ───────────────────────────────────────────────────────────────────
run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY] %s\n' "$*"
  else
    printf '+ %s\n' "$*"
    "$@"
  fi
}

confirm() {
  local prompt="$1"
  read -rp "$prompt [y/N] " ans
  [[ "$ans" =~ ^[Yy] ]] || { echo "Aborted."; exit 1; }
}

require() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: '$1' not found in PATH" >&2; exit 1; }
}

check_auth() {
  local failed=0

  echo "→ Checking gcloud auth"
  local active_account
  active_account=$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null || true)
  if [[ -z "$active_account" ]]; then
    cat >&2 <<EOF
ERROR: gcloud has no active account.
  Fix it with:  gcloud auth login
  Then verify:  gcloud auth list
EOF
    failed=1
  fi

  echo "→ Checking gcloud project access ($PROJECT_ID)"
  if ! gcloud projects describe "$PROJECT_ID" >/dev/null 2>&1; then
    cat >&2 <<EOF
ERROR: cannot read project '$PROJECT_ID' as $active_account.
  Either the project doesn't exist, or this account lacks access.
  Fix it with:  gcloud config set project $PROJECT_ID
                gcloud auth login   # if you need a different identity
EOF
    failed=1
  fi

  [[ "$failed" == "0" ]] || exit 1
}

verify_image() {
  echo "→ Verifying $IMAGE exists"
  if ! gcloud artifacts docker images describe "$IMAGE" \
        --project="$PROJECT_ID" >/dev/null 2>&1; then
    cat >&2 <<EOF
ERROR: image $IMAGE not found.
  The :$TAG tag may not have been built yet, or the AR repo / image name
  differs from the defaults. Override via env vars if needed:
    AR_REPO=... IMAGE_NAME=... TAG=... ./levelup_2.sh
EOF
    exit 1
  fi
}

# ── Main step: deploy + shift traffic ─────────────────────────────────────────
deploy_and_promote() {
  echo
  echo "=== Deploy $IMAGE to $SERVICE_NAME and shift 100% traffic ==="

  echo "→ Deploying $IMAGE"
  run gcloud run deploy "$SERVICE_NAME" \
    --image="$IMAGE" \
    --region="$REGION" \
    --project="$PROJECT_ID" \
    --quiet

  echo "→ Shifting 100% traffic to the new revision"
  run gcloud run services update-traffic "$SERVICE_NAME" \
    --to-latest \
    --region="$REGION" --project="$PROJECT_ID" \
    --quiet

  echo "→ Active revision after promotion:"
  gcloud run services describe "$SERVICE_NAME" \
    --region="$REGION" --project="$PROJECT_ID" \
    --format='value(status.latestReadyRevisionName)'
}

# ── Main ──────────────────────────────────────────────────────────────────────
require gcloud
check_auth
verify_image

cat <<EOF

Level 2 promotion
  Project:        $PROJECT_ID
  Region:         $REGION
  Cloud Run svc:  $SERVICE_NAME
  Image:          $IMAGE
  DRY_RUN:        $DRY_RUN

EOF

if [[ "$DRY_RUN" != "1" ]]; then
  confirm "Deploy $TAG image and shift 100% traffic to it on $SERVICE_NAME?"
fi

deploy_and_promote

echo
echo "✓ Level 2 is now live on $SERVICE_NAME."
