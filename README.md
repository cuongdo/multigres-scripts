# multigres-scripts

**These are not official scripts for Multigres.**

Operational scripts for Multigres clusters on Kubernetes. These scripts are mostly vibe-coded, so they don't belong in the official repos. Use at your own risk.

## Scripts

| Script | Purpose |
|--------|---------|
| `recreate-eks.sh <cluster-name> <manifest-path>` | Delete and recreate a Multigres cluster from a manifest |
| `verify-eks.sh <cluster-name>` | Verify a deployed Multigres cluster is fully healthy |

## Prerequisites

- `kubectl` configured with the correct context and namespace
- `psql` available on `PATH`
- `AWS_PROFILE` set if using S3 backups
