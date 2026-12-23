#!/usr/bin/env bash
# =============================================================================
# sign-attest.sh — stable-channel image signing + attestation for the platform.
#
# Implements: create-signature-payload -> kms asymmetric-sign (EXPLICIT
# version) -> attestations create (with the public-key ID of the EXACT key
# version that signed) -> attestations list.
#
# All commands verified against gcloud 567.0.0 (GA channel):
#   gcloud container binauthz create-signature-payload   (GA)
#   gcloud kms asymmetric-sign                --version  (GA; note: --version,
#                                              NOT --key-version)
#   gcloud container binauthz attestations create        (GA)
#   gcloud container binauthz attestations list          (GA)
#
# Key-version input: pass KEY_VERSION (from `terraform output
# signing_key_version`) — asymmetric keys have NO primary version.
#
# Public-key-ID selection: the signing version's public key PEM is fetched
# from KMS and matched against the attestor's publicKeys list. This works
# during rotation when TWO public keys are retained — publicKeys[0] is NOT
# assumed to be the signing key.
#
# Prerequisites: docker (for build/push), gcloud (authenticated), python3,
# openssl. Reads only — creates attestations; modifies no Terraform-managed
# resources.
# =============================================================================
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 --project PROJECT --region REGION --image-path IMAGE_PATH \\
         [--image-digest DIGEST | --build-context DIR --image-tag TAG] \\
         --attestor ATTESTOR_NAME --key KEY_NAME --keyring KEYRING_NAME \\
         --key-version VERSION [--location LOCATION] [--validate]

Example:
  $0 --project cycleft-517515 --region us-central1 \\
     --image-path us-central1-docker.pkg.dev/cycleft-517515/mesh-platform/app \\
     --image-tag 1.0.0 \\
     --attestor mesh-platform-attestor \\
     --key mesh-image-signer --keyring mesh-attestors \\
     --key-version 1
EOF
  exit 1
}

PROJECT="" REGION="us-central1" IMAGE_PATH="" IMAGE_DIGEST="" IMAGE_TAG=""
BUILD_CONTEXT="" ATTESTOR="" KEY="" KEYRING="" KEY_VERSION="" LOCATION="us-central1"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --image-path) IMAGE_PATH="$2"; shift 2 ;;
    --image-digest) IMAGE_DIGEST="$2"; shift 2 ;;
    --image-tag) IMAGE_TAG="$2"; shift 2 ;;
    --build-context) BUILD_CONTEXT="$2"; shift 2 ;;
    --attestor) ATTESTOR="$2"; shift 2 ;;
    --key) KEY="$2"; shift 2 ;;
    --keyring) KEYRING="$2"; shift 2 ;;
    --key-version) KEY_VERSION="$2"; shift 2 ;;
    --location) LOCATION="$2"; shift 2 ;;
    *) echo "Unknown argument: $1"; usage ;;
  esac
done

[[ -n "$PROJECT" && -n "$IMAGE_PATH" && -n "$ATTESTOR" && -n "$KEY" && -n "$KEYRING" && -n "$KEY_VERSION" ]] || usage
[[ -n "$IMAGE_DIGEST" || -n "$IMAGE_TAG" ]] || usage
command -v gcloud >/dev/null || { echo "ERROR: gcloud not found"; exit 1; }
command -v python3 >/dev/null || { echo "ERROR: python3 not found"; exit 1; }
command -v openssl >/dev/null || { echo "ERROR: openssl not found"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- 1. Build + push (skipped when a digest is supplied) -----------------------
if [[ -z "$IMAGE_DIGEST" ]]; then
  [[ -n "$BUILD_CONTEXT" ]] || { echo "ERROR: need --image-digest or --build-context"; usage; }
  FULL_TAG="${IMAGE_PATH}:${IMAGE_TAG}"
  echo "==> Building and pushing ${FULL_TAG}"
  docker build -t "$FULL_TAG" "$BUILD_CONTEXT"
  docker push "$FULL_TAG"
  # Digest of the pushed manifest (tags are immutable; digests are canonical).
  IMAGE_DIGEST=$(docker inspect --format='{{index .RepoDigests 0}}' "$FULL_TAG" | cut -d@ -f2)
fi
IMAGE_TO_ATTEST="${IMAGE_PATH}@${IMAGE_DIGEST}"
echo "==> Attesting ${IMAGE_TO_ATTEST} with key version ${KEY_VERSION}"

# --- 2. Signature payload (GA) --------------------------------------------------
gcloud container binauthz create-signature-payload \
  --artifact-url="$IMAGE_TO_ATTEST" > "${WORK}/payload.json"

# --- 3. Sign with the EXPLICIT key version (GA; flag is --version) --------------
gcloud kms asymmetric-sign \
  --location="$LOCATION" --keyring="$KEYRING" --key="$KEY" \
  --version="$KEY_VERSION" \
  --digest-algorithm=sha256 \
  --input-file="${WORK}/payload.json" \
  --signature-file="${WORK}/signature.sig"

# --- 4. Public-key-ID selection: match the signing version's PEM ----------------
# Asymmetric keys have no primary version and the attestor may hold several
# public keys during rotation — match by PEM, never by array position.
SIGNING_PEM=$(gcloud kms keys versions get-public-key "$KEY_VERSION" \
  --key="$KEY" --keyring="$KEYRING" --location="$LOCATION" \
  --project="$PROJECT")
export SIGNING_PEM

PUBLIC_KEY_ID=$(gcloud container binauthz attestors describe "$ATTESTOR" \
  --project="$PROJECT" --format=json | python3 -c '
import json, os, sys

def normalize(pem: str) -> str:
    return "".join(pem.split())

signing = normalize(os.environ["SIGNING_PEM"])
keys = json.load(sys.stdin).get("userOwnedGrafeasNote", {}).get("publicKeys", [])
for entry in keys:
    pem = entry.get("pkixPublicKey", {}).get("publicKeyPem", "")
    if normalize(pem) == signing:
        print(entry["id"])
        sys.exit(0)
print("ERROR: signing key version not found among attestor public keys", file=sys.stderr)
print("HINT: is this version in retained_signing_key_versions? During rotation", file=sys.stderr)
print("the attestor must hold the public key of the signing version.", file=sys.stderr)
sys.exit(1)
')

echo "==> Public key ID: ${PUBLIC_KEY_ID}"

# --- 5. Create the attestation (GA; --validate proves the attestor can verify) --
gcloud container binauthz attestations create \
  --project="$PROJECT" \
  --attestor="projects/${PROJECT}/attestors/${ATTESTOR}" \
  --artifact-url="$IMAGE_TO_ATTEST" \
  --signature-file="${WORK}/signature.sig" \
  --public-key-id="$PUBLIC_KEY_ID" \
  --validate

# --- 6. Verify the attestation exists (GA) ---------------------------------------
gcloud container binauthz attestations list \
  --project="$PROJECT" \
  --attestor="projects/${PROJECT}/attestors/${ATTESTOR}" \
  --artifact-url="$IMAGE_TO_ATTEST"

echo "==> Done. Deploy ${IMAGE_PATH}@${IMAGE_DIGEST} (digest reference)."
