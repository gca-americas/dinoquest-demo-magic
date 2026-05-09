#!/usr/bin/env bash
# reset-starter.sh — return the io26-keynote-demo-starter Cloud Run service
# to a clean baseline.
#
# Steps:
#   1. Re-point Artifact Registry tag :latest at the same digest as :original.
#   2. Deploy :latest to the Cloud Run service and delete every non-active revision.
#
# Project is hardcoded to io26-keynote-demo-starter; other values can be
# overridden via env vars, e.g.:
#   SERVICE_NAME=other ./reset-starter.sh
#
# Set DRY_RUN=1 to print intended commands without executing destructive ones.
#
# Requirements: gcloud (logged in with access to io26-keynote-demo-starter).

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────
PROJECT_ID="io26-keynote-demo-starter"   # hardcoded — this script only resets the starter project
REGION="${REGION:-us-central1}"
AR_REPO="${AR_REPO:-dinoquest}"
IMAGE_NAME="${IMAGE_NAME:-app}"
SERVICE_NAME="${SERVICE_NAME:-dinoquest}"
DRY_RUN="${DRY_RUN:-0}"

IMAGE_BASE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}/${IMAGE_NAME}"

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

# ── Step 1: Artifact Registry retag ───────────────────────────────────────────
ar_retag() {
  echo
  echo "=== Step 1: Artifact Registry retag ($IMAGE_BASE) ==="

  echo "→ Resolving digest of $IMAGE_BASE:original"
  local digest
  digest=$(gcloud artifacts docker images describe "$IMAGE_BASE:original" \
    --project="$PROJECT_ID" \
    --format='value(image_summary.digest)' 2>/dev/null || true)
  if [[ -z "$digest" ]]; then
    echo "ERROR: $IMAGE_BASE:original not found in $PROJECT_ID" >&2
    exit 1
  fi
  echo "  digest: $digest"

  echo "→ Tagging that digest as :latest"
  run gcloud artifacts docker tags add \
    "${IMAGE_BASE}@${digest}" \
    "${IMAGE_BASE}:latest" \
    --project="$PROJECT_ID"
}

# ── Step 2: Deploy + clean revisions ──────────────────────────────────────────
deploy_and_clean() {
  echo
  echo "=== Step 2: Deploy $SERVICE_NAME and prune old revisions ==="

  echo "→ Deploying ${IMAGE_BASE}:latest"
  run gcloud run deploy "$SERVICE_NAME" \
    --image="${IMAGE_BASE}:latest" \
    --region="$REGION" \
    --project="$PROJECT_ID" \
    --quiet

  # Previous canary runs may have left traffic pinned to an old revision; force
  # 100% to the newly-deployed one so we have a single serving revision before
  # we start deleting things.
  echo "→ Shifting 100% traffic to the latest revision"
  run gcloud run services update-traffic "$SERVICE_NAME" \
    --to-latest \
    --region="$REGION" --project="$PROJECT_ID" \
    --quiet

  # latestReadyRevisionName is the newest ready revision regardless of traffic
  # split — and Cloud Run refuses to delete the latest-created revision anyway,
  # so this is the one we MUST keep.
  echo "→ Looking up latest ready revision"
  local keep_rev
  keep_rev=$(gcloud run services describe "$SERVICE_NAME" \
    --region="$REGION" --project="$PROJECT_ID" \
    --format='value(status.latestReadyRevisionName)')
  if [[ -z "$keep_rev" ]]; then
    echo "ERROR: could not determine latest ready revision for $SERVICE_NAME" >&2
    exit 1
  fi
  echo "  keep: $keep_rev"

  echo "→ Deleting all other revisions"
  local revs
  revs=$(gcloud run revisions list \
    --service="$SERVICE_NAME" \
    --region="$REGION" --project="$PROJECT_ID" \
    --format='value(metadata.name)')
  while IFS= read -r rev; do
    [[ -z "$rev" ]] && continue
    if [[ "$rev" == "$keep_rev" ]]; then
      echo "  skip: $rev (latest ready)"
    else
      run gcloud run revisions delete "$rev" \
        --region="$REGION" --project="$PROJECT_ID" --quiet \
        || echo "  WARN: failed to delete $rev (may still be receiving traffic or be the latest created)"
    fi
  done <<< "$revs"
}

# ── Main ──────────────────────────────────────────────────────────────────────
require gcloud
check_auth

cat <<EOF

DinoQuest STARTER reset
  Project:        $PROJECT_ID
  Region:         $REGION
  Cloud Run svc:  $SERVICE_NAME
  Image:          $IMAGE_BASE
  DRY_RUN:        $DRY_RUN

EOF

if [[ "$DRY_RUN" != "1" ]]; then
  confirm "This retags :latest and deletes Cloud Run revisions in $PROJECT_ID. Continue?"
fi

ar_retag
deploy_and_clean

echo
echo "✓ Starter reset complete."
