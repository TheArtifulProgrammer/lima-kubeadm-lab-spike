#!/usr/bin/env bash
# Validate the s-l1 workflow inputs (passed as IN_* env, never interpolated into scripts) and export
# them to later steps through GITHUB_ENV / GITHUB_OUTPUT.
set -euo pipefail
die() { echo "::error::$*"; exit 2; }
m() { [[ $1 =~ $2 ]] || die "$3: '$1' does not match $2"; }

m "$IN_PROFILE" '^(auto|lite|standard|small)$' profile
m "$IN_LAB_NET" '^(macvlan|eth0-alias|dhcp-pinned)$' lab_net
m "$IN_RECIPE" '^(A|B)$' recipe
m "$IN_CYCLES" '^[0-9]{1,3}$' cycles
m "$IN_AGED" '^([0-9]{1,3}:[0-9]{1,8}(,[0-9]{1,3}:[0-9]{1,8})*)?$' aged
m "$IN_EXTRA" '^[0-9]{1,2},[0-9]{1,2}$' extra_cycles
m "$IN_DWELL" '^[0-9]{1,4}$' dwell
m "$IN_VERSIONS" '^[0-9]+\.[0-9]+\.[0-9]+,[0-9]+\.[0-9]+\.[0-9]+-[0-9.]+,[0-9]+\.[0-9]+\.[0-9]+$' versions
m "$IN_LIMA" '^[0-9]+\.[0-9]+\.[0-9]+,[0-9a-f]{64}$' lima

IFS=, read -r kube apt canal <<<"$IN_VERSIONS"
IFS=, read -r poweron cold <<<"$IN_EXTRA"
IFS=, read -r lv lsha <<<"$IN_LIMA"
min_free=30
[ "$IN_PROFILE" = small ] && min_free=24
{
  echo "PROFILE=$IN_PROFILE"
  echo "LAB_NET=$IN_LAB_NET"
  echo "RECIPE=$IN_RECIPE"
  echo "CYCLES=$IN_CYCLES"
  echo "AGED=$IN_AGED"
  echo "POWERON_CYCLES=$poweron"
  echo "COLD_CYCLES=$cold"
  echo "DWELL=$IN_DWELL"
  echo "KUBE_VERSION=$kube"
  echo "KUBE_APT=$apt"
  echo "CANAL=$canal"
  echo "LIMA_VERSION=$lv"
  echo "LIMA_SHA256=$lsha"
  echo "MIN_FREE_GB=$min_free"
} >>"${GITHUB_ENV:-/dev/null}"
{
  echo "lima_version=$lv"
  echo "lima_sha256=$lsha"
} >>"${GITHUB_OUTPUT:-/dev/null}"
echo "inputs ok: profile=$IN_PROFILE lab_net=$IN_LAB_NET recipe=$IN_RECIPE cycles=$IN_CYCLES aged=$IN_AGED extra=$IN_EXTRA dwell=$IN_DWELL k8s=$kube/$apt canal=$canal lima=$lv"
