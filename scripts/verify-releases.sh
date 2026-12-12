#!/usr/bin/env bash
# Production runs only what a release from main produced. For each app in pins.env:
#  - the app's version is a release tag of its repository (Renovate reads the tags; only the bot creates v* tags);
#  - every image of the app is pinned by digest, under the tag of that same version;
#  - the digest carries a build provenance attestation signed by the app's own release workflow on main, built on a
#    GitHub-hosted runner (the images job of <app>/.github/workflows/release.yml attests what it pushed).
# Part of validate (required check `manifests`), so a Renovate PR cannot merge itself without it. Also checks that
# every image of our apps in releases/ is deployed by one of these digests.
# Needs gh with a token (GH_TOKEN) and yq. Usage: scripts/verify-releases.sh [clusters/prod]. Docs: delivery.md.
set -euo pipefail

dir=${1:-clusters/prod}
pins=$dir/pins.env
org=cglc-main

bad=0
fail() {
  echo "::error file=$pins::$*"
  bad=1
}

repo='' version='' image='' tag='' next=''
declare -A digest_vars=()
while IFS= read -r line; do
  if [[ $line =~ ^#\ renovate:\ datasource=github-tags\ depName=${org}/([^[:space:]]+)$ ]]; then
    repo=${BASH_REMATCH[1]} next=version
  elif [[ $line =~ ^#\ image:\ (ghcr\.io/${org}/[^:[:space:]]+):([^[:space:]]+)$ ]]; then
    image=${BASH_REMATCH[1]} tag=${BASH_REMATCH[2]} next=digest
  elif [[ $next == version ]]; then
    next=''
    [[ $line =~ ^[A-Z0-9_]+_VERSION=([0-9][^[:space:]]*)$ ]] || { fail "no version under the tag of $org/$repo"; continue; }
    version=${BASH_REMATCH[1]}
  elif [[ $next == digest ]]; then
    next=''
    [[ $line =~ ^([A-Z0-9_]+_DIGEST)=(sha256:[0-9a-f]{64})$ ]] || { fail "no digest under $image:$tag"; continue; }
    var=${BASH_REMATCH[1]} digest=${BASH_REMATCH[2]}
    digest_vars[$var]=$image
    [[ -n $repo ]] || { fail "$image comes before any app version"; continue; }
    # Renovate moves the version and the images in one PR; until every image of the release is pushed, they differ.
    [[ $tag == "$version" ]] || { fail "$image is at $tag, $org/$repo at $version: every image must be of that release"; continue; }
    ref=$image@$digest
    echo "::group::$ref ($repo $version)"
    ok=1
    gh attestation verify "oci://$ref" --repo "$org/$repo" \
      --cert-identity "https://github.com/$org/$repo/.github/workflows/release.yml@refs/heads/main" \
      --source-ref refs/heads/main --deny-self-hosted-runners || ok=0
    echo "::endgroup::"
    ((ok)) || fail "$ref has no provenance from the release workflow of $org/$repo on main"
  fi
done <"$pins"
[[ -z $next ]] || fail "pins.env ends inside an entry"
((${#digest_vars[@]})) || fail "no image digests found"

# Every image of our apps that releases/ deploys uses its digest from above, and every digest above is deployed.
declare -A used=()
while IFS=$'\t' read -r file name digest; do
  [[ -n $file ]] || continue
  var=${digest#\$\{} var=${var%\}}
  if [[ $digest != "\${$var}" || ${digest_vars[$var]:-} != "$name" ]]; then
    echo "::error file=$file::$name must be deployed by its digest variable from pins.env, not '${digest}'"
    bad=1
  fi
  [[ -z $var ]] || used[$var]=1
done < <(yq -N -r 'select(.kind == "Kustomization") | .spec.images[]? | select(.name | test("^ghcr[.]io/'"$org"'/"))
  | [filename, .name, (.digest // "")] | @tsv' "$dir"/releases/*.yaml)

for var in "${!digest_vars[@]}"; do
  [[ -n ${used[$var]:-} ]] || fail "$var (${digest_vars[$var]}) is not deployed by anything in releases/"
done

exit $bad
