#!/usr/bin/env bash
# Asserts the rendered kyverno-policies-prod overlay is staging-scoped: every
# ClusterPolicy is Audit, validate-only, and matches only Pods in
# staging/*-staging (a ClusterSecretStore policy keeps prod's match); every ImageValidatingPolicy keeps prod's [Deny] and
# failurePolicy Fail, with the staging matchCondition and the kyverno-ar-pull
# credentials.
# Catches a re-vendored prod file not in resources, or a rule the overlay does
# not patch.
set -euo pipefail

dir="$(dirname "$0")/../kyverno-policies-prod"
listed="$(yq '.resources[]' "$dir/kustomization.yaml" | sort)"
vendored="$(cd "$dir" && ls upstream/*.yaml | sort)"
if [ "$listed" != "$vendored" ]; then
  echo "kustomization.yaml resources differ from the vendored files in upstream/:" >&2
  diff <(echo "$listed") <(echo "$vendored") >&2 || true
  exit 1
fi

# The overlay replaces each IVPol's matchConditions; refuse to drop prod's own.
with_conditions="$(yq ea '[select(.kind == "ImageValidatingPolicy" and .spec.matchConditions != null)] | length' "$dir"/upstream/*.yaml)"
if [ "$with_conditions" != 0 ]; then
  echo "an upstream IVPol now sets matchConditions; merge them into the overlay patch" >&2
  exit 1
fi

out="$(mktemp)"
trap 'rm -f "$out"' EXIT
kubectl kustomize "$dir" > "$out"

scope='{"any":[{"resources":{"kinds":["Pod"],"namespaces":["staging","*-staging"]}}]}'
# ClusterSecretStore is cluster-scoped, so its policy keeps prod's match.
store_scope='{"any":[{"resources":{"kinds":["ClusterSecretStore"],"operations":["CREATE","UPDATE"]}}]}'
condition="request.namespace == 'staging' || request.namespace.endsWith('-staging')"

bad="$(yq -o=json -I=0 'select(.kind != null)' "$out" | jq -r \
  --argjson scope "$scope" --argjson store_scope "$store_scope" --arg condition "$condition" '
  if .kind == "ClusterPolicy" then
    (if .spec.validationFailureAction != "Audit" then "\(.metadata.name): validationFailureAction is not Audit" else empty end),
    (.spec.rules[] | select(.match != $scope and .match != $store_scope) | "\(.name): match is not the staging scope"),
    (.metadata.name as $n | [paths(type == "object") as $q | getpath($q) | to_entries[] | select(.key | test("(?i)failureaction"))][]
      | select((.key | test("Overrides$")) or .value != "Audit") | "\($n): \(.key)=\(.value | tojson) is not Audit"),
    (.spec.rules[] | select(has("mutate") or has("generate") or has("verifyImages")) | "\(.name): changes pods, not validate-only")
  elif .kind == "ImageValidatingPolicy" then
    (if .spec.validationActions != ["Deny"] then "\(.metadata.name): validationActions is not [Deny]" else empty end),
    (if .spec.failurePolicy != "Fail" then "\(.metadata.name): failurePolicy is not Fail" else empty end),
    (if .spec.matchConstraints.namespaceSelector != null then "\(.metadata.name): namespaceSelector still set" else empty end),
    (if [.spec.matchConditions[]?.expression] != [$condition] then "\(.metadata.name): matchConditions is not the staging scope" else empty end),
    (if .spec.credentials.secrets != ["kyverno-ar-pull"] or ((.spec.credentials.providers // []) | index("google")) then "\(.metadata.name): credentials must be the kyverno-ar-pull secret, not the google provider" else empty end)
  else "\(.kind)/\(.metadata.name): unexpected kind" end')"

if [ -n "$bad" ]; then
  echo "kyverno-policies-prod renders outside the staging scope or modes:" >&2
  echo "$bad" >&2
  exit 1
fi
ivpols="$(yq ea '[select(.kind == "ImageValidatingPolicy")] | length' "$out")"
if ! [ "$ivpols" -ge 1 ] 2>/dev/null; then
  echo "kyverno-policies-prod renders no ImageValidatingPolicy: staging would verify no image signatures" >&2
  exit 1
fi
echo "kyverno-policies-prod: $(yq ea '[select(.kind != null)] | length' "$out") policies, all staging-scoped"
