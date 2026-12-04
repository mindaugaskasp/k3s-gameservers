#!/usr/bin/env bash
# Delete every image tag but the newest KEEP per repository, then free the blobs they held.
# Tags a running pod uses are kept whatever their age. KEEP=10 DRY_RUN=1 to see the plan only.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

REGISTRY="${REGISTRY:-http://localhost:30500}"
KEEP="${KEEP:-10}"
DRY_RUN="${DRY_RUN:-0}"
MANIFEST_TYPES='application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

inUseTags=$(kubectl get pods -A -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{range .spec.initContainers[*]}{.image}{"\n"}{end}{end}' \
  | sed -n 's|^localhost:30500/||p' | sort -u)

deleted=0
for repository in $(curl -sf "$REGISTRY/v2/_catalog?n=1000" | jq -r '.repositories[]'); do
  tagDates=""
  for tag in $(curl -sf "$REGISTRY/v2/$repository/tags/list" | jq -r '.tags[]? // empty'); do
    manifest=$(curl -sf -D - -H "Accept: $MANIFEST_TYPES" "$REGISTRY/v2/$repository/manifests/$tag") || continue
    digest=$(printf '%s' "$manifest" | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: *\(sha256:[a-f0-9]*\).*/\1/p')
    configDigest=$(printf '%s' "$manifest" | sed -n '/^{/,$p' | jq -r '.config.digest // empty')
    [ -n "$digest" ] && [ -n "$configDigest" ] || continue
    created=$(curl -sf "$REGISTRY/v2/$repository/blobs/$configDigest" | jq -r '.created // "1970-01-01T00:00:00Z"')
    tagDates+="$created $tag $digest"$'\n'
  done

  # Newest first, so the tags past KEEP are the ones to drop.
  ordered=$(printf '%s' "$tagDates" | sort -r)
  keptDigests=$(printf '%s\n' "$ordered" | head -n "$KEEP" | awk '{print $3}')
  while read -r _ tag digest; do
    [ -n "${tag:-}" ] || continue
    if printf '%s\n' "$inUseTags" | grep -qxF "$repository:$tag"; then
      keptDigests+=$'\n'"$digest"
    fi
  done < <(printf '%s\n' "$ordered")

  # One digest can carry several tags, and deleting it would take a kept tag with it.
  while read -r _ tag digest; do
    [ -n "${tag:-}" ] || continue
    printf '%s\n' "$keptDigests" | grep -qxF "$digest" && continue
    if [ "$DRY_RUN" != "0" ]; then
      echo "would delete: $repository:$tag"
    else
      curl -sf -X DELETE "$REGISTRY/v2/$repository/manifests/$digest" >/dev/null 2>&1 || true
    fi
    deleted=$((deleted + 1))
  done < <(printf '%s\n' "$ordered" | tail -n "+$((KEEP + 1))")
done

echo "deleted $deleted tags (DRY_RUN=$DRY_RUN)"
[ "$DRY_RUN" = "0" ] || exit 0

# Deleting a manifest only unlinks it; the blobs go when the registry collects them.
kubectl -n registry exec deploy/registry -- \
  registry garbage-collect --delete-untagged /etc/distribution/config.yml | tail -3
