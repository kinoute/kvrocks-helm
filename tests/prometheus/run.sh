#!/usr/bin/env bash
# Renders the chart's alert rules and runs their unit tests.
# Needs helm, yq and promtool.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
mkdir -p .rendered

# render <release> <namespace> <file>
render() {
  helm template "$1" ../../helm/kvrocks --namespace "$2" --set auth.password=unused \
    --set metrics.prometheusRule.enabled=true --show-only templates/prometheusrule.yaml |
    yq '.spec' >"$3"
}

# The tests expect release "kv" in namespace "kv", and a second release "cache" in
# namespace "apps" next to it.
render kv kv .rendered/rules.yaml
render cache apps .rendered/rules-cache.yaml

promtool check rules .rendered/rules.yaml .rendered/rules-cache.yaml
promtool test rules rules_test.yaml rules_two_releases_test.yaml
