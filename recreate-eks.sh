#!/usr/bin/env bash
#
# recreate-eks.sh — Delete and recreate a Multigres cluster on Kubernetes.
#
# Usage: recreate-eks.sh <cluster-name> <manifest-path> <s3-bucket>
#
# Prerequisites:
#   - kubectl configured with the correct context
#   - AWS CLI configured with permissions to empty the backup bucket
#

set -euo pipefail

##############################################################################
# Args
##############################################################################

if [[ $# -ne 3 ]]; then
  echo "Usage: $0 <cluster-name> <manifest-path> <s3-bucket>" >&2
  exit 1
fi

CLUSTER="$1"
MANIFEST="$2"
S3_BUCKET="$3"

# Label selectors
SEL_INSTANCE="app.kubernetes.io/instance=${CLUSTER}"

# Namespace — use current context's namespace, or default
NS=$(kubectl config view --minify -o jsonpath='{..namespace}' 2>/dev/null || true)
NS="${NS:-default}"
NS_FLAG=(-n "$NS")

echo "Recreating Multigres cluster: ${CLUSTER} (namespace: ${NS})"
echo "Manifest: ${MANIFEST}"
echo "-----------------------------------------------------------"

##############################################################################
# 1. Delete the MultigresCluster CR
##############################################################################

echo "Deleting MultigresCluster ${CLUSTER}..."
kubectl delete multigrescluster "${NS_FLAG[@]}" "${CLUSTER}" --ignore-not-found

##############################################################################
# 2. Wait for pods to terminate
##############################################################################

echo "Waiting for pods to terminate..."
kubectl delete pods "${NS_FLAG[@]}" -l "${SEL_INSTANCE}" --ignore-not-found --wait

##############################################################################
# 3. Delete PVCs scoped to the cluster
##############################################################################

echo "Deleting PVCs for ${CLUSTER}..."
kubectl delete pvc "${NS_FLAG[@]}" -l "${SEL_INSTANCE}" --ignore-not-found

##############################################################################
# 4. Wipe S3 backup bucket
##############################################################################
# Stale backups from a previous deployment cause the multipooler's postgres
# monitor to restore as a standby before multiorch can bootstrap a primary,
# leaving the cluster stuck with no primary.

echo "Wiping S3 backup bucket: s3://${S3_BUCKET} ..."
aws s3 rm "s3://${S3_BUCKET}" --recursive

##############################################################################
# 5. Apply the manifest
##############################################################################

echo "Applying ${MANIFEST}..."
kubectl apply -f "${MANIFEST}"

##############################################################################
# 6. Done
##############################################################################

echo "-----------------------------------------------------------"
echo "Done. Watch progress with:"
echo "  kubectl get pods ${NS_FLAG[*]} -l ${SEL_INSTANCE} -w"
