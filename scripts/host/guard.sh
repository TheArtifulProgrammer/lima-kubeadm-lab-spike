#!/usr/bin/env bash
# Refuse to run anywhere except a GitHub-hosted runner: the harness deletes toolchains,
# changes /dev/kvm permissions and starts VMs.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "::error::this harness runs only on GitHub-hosted runners (RUNNER_ENVIRONMENT=${RUNNER_ENVIRONMENT:-unset})"
  exit 3
fi
echo "guard: GitHub-hosted runner ($(uname -r))"
