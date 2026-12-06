#!/usr/bin/env bash
# Promote fdp to an environment. Prints the git/gh commands that open the promotion PR; it never
# commits, pushes or opens the PR itself.
#
#   scripts/promote.sh <environment> <version | commit> [--check]
#
# OCI environments (staging, demo) take a released version: sets chart.chartVersion in
# environments/<env>/env.yaml.
#   --check  also verify the chart version exists in the OCI registry (needs helm and registry access)
#
# Git environments (dev) take a full fdp commit ID: pins chart.targetRevision in env.yaml and the
# image tag (global.image.tag) in values.yaml to that commit. The fdp images workflow runs this after
# every merge to main, then opens and merges the PR itself.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}
die() { echo "promote.sh: $*" >&2; exit 1; }

check=false
args=()
for a in "$@"; do
  case "$a" in
    --check) check=true ;;
    -h | --help) usage ;;
    -*) die "unknown option $a" ;;
    *) args+=("$a") ;;
  esac
done
[[ ${#args[@]} -eq 2 ]] || usage
env="${args[0]}"
target="${args[1]#v}"

file="environments/$env/env.yaml"
values="environments/$env/values.yaml"
[[ -f "$ROOT/$file" ]] || die "unknown environment '$env' ($file not found)"

# Read the fields this script relies on (env.yaml layout is fixed, see environments/dev/env.yaml).
field() { sed -nE "s/^[[:space:]]+$1:[[:space:]]*\"?([^\"#[:space:]]*)\"?.*$/\1/p" "$ROOT/$file" | head -n1; }
image_tag() { sed -nE '/^  image:/,/^  [^ #]/ s/^    tag:[[:space:]]*"?([^"#[:space:]]*)"?.*$/\1/p' "$ROOT/$values"; }
# Rewrite a file in place through sed, keeping its permissions.
rewrite() {
  local tmp
  tmp="$(mktemp)"
  sed -E "$1" "$ROOT/$2" >"$tmp"
  cat "$tmp" >"$ROOT/$2"
  rm -f "$tmp"
}

source_kind=$(field source)
case "$source_kind" in
  oci)
    [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] ||
      die "version '$target' is not a semantic version (X.Y.Z or X.Y.Z-pre)"
    repo=$(field repoURL)
    chart=$(field chart)
    current=$(field chartVersion)
    [[ -n "$current" ]] || die "$file has no chart.chartVersion line"
    if [[ "$current" == "$target" ]]; then
      echo "$env is already at fdp $target; nothing to do."
      exit 0
    fi
    if $check; then
      command -v helm >/dev/null 2>&1 || die "--check needs helm (run: mise install)"
      helm show chart "oci://$repo/$chart" --version "$target" >/dev/null ||
        die "chart oci://$repo/$chart:$target not found (or registry login needed)"
      echo "verified: oci://$repo/$chart:$target exists"
    fi
    # Rewrite only the chartVersion value, keeping indentation and any trailing comment.
    rewrite "s/^([[:space:]]+chartVersion:[[:space:]]*)\"?[^\"#[:space:]]*\"?([[:space:]]+#.*)?$/\1\"$target\"\2/" "$file"
    [[ "$(field chartVersion)" == "$target" ]] || die "failed to update $file"
    changed="$file"
    summary="chart.chartVersion $current -> $target"
    title="promote($env): fdp $target"
    body="Promote $env from fdp $current to $target (oci://$repo/$chart). Sync fdp-$env manually in Argo CD after merge."
    ;;
  git)
    [[ "$target" =~ ^[0-9a-f]{40}$ ]] ||
      die "$env takes its chart from git: give a full fdp commit ID (40 hex characters), not '$target'"
    $check && die "--check applies to OCI environments only"
    [[ -f "$ROOT/$values" ]] || die "$values not found"
    current=$(field targetRevision)
    [[ -n "$current" ]] || die "$file has no chart.targetRevision line"
    [[ -n "$(image_tag)" ]] || die "$values has no global.image.tag line"
    if [[ "$current" == "$target" && "$(image_tag)" == "$target" ]]; then
      echo "$env already runs fdp $target; nothing to do."
      exit 0
    fi
    rewrite "s/^([[:space:]]+targetRevision:[[:space:]]*)\"?[^\"#[:space:]]*\"?([[:space:]]+#.*)?$/\1$target\2/" "$file"
    rewrite "/^  image:/,/^  [^ #]/ s/^(    tag:[[:space:]]*)\"?[^\"#[:space:]]*\"?([[:space:]]+#.*)?$/\1\"$target\"\2/" "$values"
    [[ "$(field targetRevision)" == "$target" && "$(image_tag)" == "$target" ]] ||
      die "failed to update $file and $values"
    changed="$file $values"
    summary="chart.targetRevision and global.image.tag $current -> $target"
    title="chore($env): deploy fdp ${target:0:12}"
    body="Deploy fdp commit $target (chart and images) to $env. Argo CD syncs it automatically."
    ;;
  *) die "$file: chart.source must be oci or git, not '${source_kind:-unset}'" ;;
esac

branch="promote/$env-${target:0:12}"
cat <<EOF
Updated $changed: $summary

Review the change, then open the PR yourself (this script never pushes):

  git -C "$ROOT" diff
  git -C "$ROOT" switch -c $branch
  git -C "$ROOT" add $changed
  git -C "$ROOT" commit -m "$title"
  git -C "$ROOT" push -u origin $branch
  gh pr create --repo saifullah-katpar/fdp-environments --base main --head $branch \\
    --title "$title" \\
    --body "$body"

After the PR is merged and validated:

  argocd app diff fdp-$env
  argocd app sync fdp-$env
EOF
