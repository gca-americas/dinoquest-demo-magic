#!/usr/bin/env bash
# reset-demo.sh — return the DinoQuest demo to a clean baseline.
#
# Usage:
#   ./reset-demo.sh            # full reset of io26-keynote-demo (steps 1–4)
#   ./reset-demo.sh starter    # io26-keynote-demo-starter, deploy-only (steps 2–3)
#
# Steps:
#   1. Close all open GitHub PRs and delete every branch except those in KEEP_BRANCHES.
#   2. Re-point Artifact Registry tag :latest at the same digest as :original.
#   3. Deploy :latest to the Cloud Run service and delete every non-active revision.
#   4. Flush RemediationAgent's dedup cache so the next test run isn't suppressed
#      (POST /flush-dedup; see RemediationAgent/README.md "Resetting dedup").
#
# In `starter` mode only steps 2–3 run: the starter project has no PRs to close
# and no RemediationAgent service to flush.
#
# Other values (REGION, AR_REPO, SERVICE_NAME, etc.) can be overridden via env vars.
#
# Set DRY_RUN=1 to print intended commands without executing destructive ones.
#
# Requirements: gh (logged in), gcloud (logged in with the right project access).

set -euo pipefail

# ── Mode ──────────────────────────────────────────────────────────────────────
MODE="${1:-full}"
case "$MODE" in
  full)
    PROJECT_ID="io26-keynote-demo"
    ;;
  starter)
    PROJECT_ID="io26-keynote-demo-starter"
    ;;
  *)
    echo "Usage: $0 [full|starter]" >&2
    exit 1
    ;;
esac

# ── Config (override via env) ─────────────────────────────────────────────────
REGION="${REGION:-us-central1}"
AR_REPO="${AR_REPO:-dinoquest}"
IMAGE_NAME="${IMAGE_NAME:-app}"
SERVICE_NAME="${SERVICE_NAME:-dinoquest}"
REMEDIATION_SERVICE="${REMEDIATION_SERVICE:-remediation-agent}"
GITHUB_REPO="${GITHUB_REPO:-weimeilin79/dinoquest}"
KEEP_BRANCHES=("main" "level_2")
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

contains() {
  local needle="$1"; shift
  for x in "$@"; do [[ "$x" == "$needle" ]] && return 0; done
  return 1
}

require() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: '$1' not found in PATH" >&2; exit 1; }
}

check_auth() {
  local failed=0

  echo "→ Checking gh auth"
  if ! gh auth status >/dev/null 2>&1; then
    cat >&2 <<EOF
ERROR: gh is not logged in.
  Fix it with:  gh auth login
  Then verify:  gh auth status
EOF
    failed=1
  fi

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

# ── Step 1: GitHub cleanup ────────────────────────────────────────────────────
github_cleanup() {
  echo
  echo "=== Step 1: GitHub cleanup ($GITHUB_REPO) ==="

  echo "→ Closing open PRs"
  # gh pr list defaults to --limit 30; bump it so we don't silently miss PRs
  # in repos with a backlog. 1000 is the gh CLI hard cap.
  local prs
  prs=$(gh pr list --repo "$GITHUB_REPO" --state open --limit 1000 \
        --json number --jq '.[].number' || true)
  if [[ -z "$prs" ]]; then
    echo "  (no open PRs)"
  else
    local count closed=0 failed=()
    count=$(echo "$prs" | wc -l | tr -d ' ')
    echo "  found $count open PR(s)"
    while IFS= read -r pr; do
      [[ -z "$pr" ]] && continue
      if [[ "$DRY_RUN" == "1" ]]; then
        printf '[DRY] gh pr close %s --repo %s\n' "$pr" "$GITHUB_REPO"
        continue
      fi
      # Try without --comment first (fewer permissions needed than commenting),
      # capture stderr so we see why if it fails. Retry once after 1s on failure.
      local err
      if err=$(gh pr close "$pr" --repo "$GITHUB_REPO" 2>&1); then
        printf '+ closed PR #%s\n' "$pr"
        ((closed++))
      else
        sleep 1
        if err=$(gh pr close "$pr" --repo "$GITHUB_REPO" 2>&1); then
          printf '+ closed PR #%s (retry)\n' "$pr"
          ((closed++))
        else
          printf '  WARN: PR #%s — %s\n' "$pr" "$err"
          failed+=("$pr")
        fi
      fi
    done <<< "$prs"

    if [[ "$DRY_RUN" != "1" ]]; then
      echo "  closed: $closed / $count"
      if [[ ${#failed[@]} -gt 0 ]]; then
        echo "  failed: ${failed[*]}"
      fi
      # Verify nothing slipped through (e.g. PRs opened mid-run or that gh missed).
      local remaining
      remaining=$(gh pr list --repo "$GITHUB_REPO" --state open --limit 1000 \
                    --json number --jq '.[].number' || true)
      if [[ -n "$remaining" ]]; then
        echo "  WARN: PRs still open after close pass: $(echo "$remaining" | tr '\n' ' ')"
        echo "        Common causes: gh token lacks 'repo' scope (run 'gh auth refresh -s repo'),"
        echo "        or the PR is on a fork you can't close as a non-maintainer."
      fi
    fi
  fi

  echo "→ Deleting branches except: ${KEEP_BRANCHES[*]}"
  local branches
  branches=$(gh api --paginate "repos/$GITHUB_REPO/branches" --jq '.[].name' || true)
  if [[ -z "$branches" ]]; then
    echo "  (no branches found — check repo access)"
    return
  fi
  while IFS= read -r b; do
    [[ -z "$b" ]] && continue
    if contains "$b" "${KEEP_BRANCHES[@]}"; then
      echo "  keep: $b"
    else
      run gh api -X DELETE "repos/$GITHUB_REPO/git/refs/heads/$b" || \
        echo "  WARN: failed to delete branch $b (may be protected)"
    fi
  done <<< "$branches"
}

# ── Step 2: Artifact Registry retag ───────────────────────────────────────────
ar_retag() {
  echo
  echo "=== Step 2: Artifact Registry retag ($IMAGE_BASE) ==="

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

# ── Step 3: Deploy + clean revisions ──────────────────────────────────────────
deploy_and_clean() {
  echo
  echo "=== Step 3: Deploy $SERVICE_NAME and prune old revisions ==="

  echo "→ Deploying ${IMAGE_BASE}:latest"
  run gcloud run deploy "$SERVICE_NAME" \
    --image="${IMAGE_BASE}:latest" \
    --region="$REGION" \
    --project="$PROJECT_ID" \
    --memory=256Mi \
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

# ── Step 4: Flush RemediationAgent dedup ──────────────────────────────────────
flush_dedup() {
  echo
  echo "=== Step 4: Flush RemediationAgent dedup ($REMEDIATION_SERVICE) ==="

  echo "→ Looking up $REMEDIATION_SERVICE URL"
  local url
  url=$(gcloud run services describe "$REMEDIATION_SERVICE" \
    --region="$REGION" --project="$PROJECT_ID" \
    --format='value(status.url)' 2>/dev/null || true)
  if [[ -z "$url" ]]; then
    echo "  WARN: $REMEDIATION_SERVICE not found in $PROJECT_ID/$REGION — skipping"
    return
  fi
  echo "  url: $url"

  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY] curl -X POST %s/flush-dedup -H "Authorization: Bearer <id-token>"\n' "$url"
    return
  fi

  echo "→ POST $url/flush-dedup"
  local token
  token=$(gcloud auth print-identity-token 2>/dev/null || true)
  if [[ -z "$token" ]]; then
    echo "  WARN: gcloud auth print-identity-token failed — skipping flush"
    return
  fi

  local resp
  resp=$(curl -sS -X POST "${url}/flush-dedup" \
            -H "Authorization: Bearer ${token}" 2>&1) || {
    echo "  WARN: curl failed: $resp"
    return
  }
  echo "  response: $resp"
}

# ── Main ──────────────────────────────────────────────────────────────────────
require gh
require gcloud
require curl
check_auth

cat <<EOF

DinoQuest demo reset
  Mode:           $MODE
  Project:        $PROJECT_ID
  Region:         $REGION
  GitHub repo:    $GITHUB_REPO
  Cloud Run svc:  $SERVICE_NAME
  Image:          $IMAGE_BASE
  Keep branches:  ${KEEP_BRANCHES[*]}
  DRY_RUN:        $DRY_RUN

EOF

if [[ "$DRY_RUN" != "1" ]]; then
  if [[ "$MODE" == "starter" ]]; then
    confirm "This retags :latest and redeploys $SERVICE_NAME in $PROJECT_ID. Continue?"
  else
    confirm "This closes PRs, deletes branches, retags :latest, and deletes Cloud Run revisions. Continue?"
  fi
fi

if [[ "$MODE" != "starter" ]]; then
  github_cleanup
fi
ar_retag
deploy_and_clean
if [[ "$MODE" != "starter" ]]; then
  flush_dedup
fi

echo
echo "✓ Reset complete."
