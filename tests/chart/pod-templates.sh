#!/usr/bin/env bash
# A new chart version alone must leave the pod templates as they are: any change to them
# restarts every pod, and the Kvrocks pods one handover at a time.
#
# Usage: tests/chart/pod-templates.sh    needs helm.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp -R helm/kvrocks "$work/next"
sed -i.orig -e 's/^version: .*/version: 99.0.0/' -e 's/^appVersion: .*/appVersion: "99.0.0"/' \
  "$work/next/Chart.yaml"

# The pod templates of the StatefulSet and of the HAProxy Deployment. The Kvrocks image is
# pinned: by default a new appVersion is a new image, which must restart the pods. A failed
# or empty render would compare equal to another: both must hold the two templates.
pod_templates() { # $1: chart directory, $2: what it is, $3: output file
  local rendered="$3.yaml" count
  if ! helm template db "$1" --set auth.password=unused --set image.tag=2.17.0 \
    --show-only templates/statefulset.yaml --show-only templates/haproxy/deployment.yaml \
    >"$rendered"; then
    echo "helm template failed on $2" >&2
    exit 1
  fi
  count=$(grep -c '^  template:' "$rendered" || true)
  if [ "$count" -ne 2 ]; then
    echo "$2 renders $count pod templates instead of 2" >&2
    exit 1
  fi
  awk '/^  template:/ { inside = 1 } /^  volumeClaimTemplates:/ || /^---/ { inside = 0 } inside' \
    "$rendered" >"$3"
}

pod_templates helm/kvrocks "the chart" "$work/current.txt"
pod_templates "$work/next" "the chart under a new version" "$work/next.txt"
if ! diff -u "$work/current.txt" "$work/next.txt"; then
  echo "a new chart version changes the pod templates above: it would restart every pod" >&2
  exit 1
fi
echo "a new chart version leaves the pod templates as they are"
