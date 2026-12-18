#!/usr/bin/env bash
# hosts/cloud-init.yaml renders for a server and for an agent, and in the k3s config.yaml it writes every *-arg
# (kube-apiserver-arg, kubelet-arg, ...) is a list of strings. An unquoted item that ends in a colon, such as
# "- oidc-groups-prefix=oidc:", is a map instead; k3s passes it on as --[{oidc-groups-prefix=oidc <nil>}] and
# kube-apiserver does not start (2026-12-18). The values below are placeholders: only the structure is checked.
# Part of validate (job tofu). Needs tofu, yq and base64. Usage: scripts/check-cloud-init.sh
set -euo pipefail

template=hosts/cloud-init.yaml
bad=0
for is_server in true false; do
  rendered=$(tofu console <<<"base64encode(templatefile(\"$template\", {
    name = \"cglc-0\", private_ip = \"10.0.0.2\", is_server = $is_server, server_ip = \"10.0.0.2\",
    peers = [\"10.0.0.3\"], priority = 100, floating_ip = \"192.0.2.1\", floating_id = 1, server_id = 1,
    tailnet_ip = \"100.64.0.1\", hcloud_token = \"token\", k3s_token = \"token\", k3s_agent_token = \"token\",
    etcd_s3_key = \"key\", etcd_s3_secret = \"secret\", k3s_version = \"v0.0.0+k3s1\"
  }))" | tr -d '"' | base64 -d)
  config=$(yq '.write_files[] | select(.path == "/etc/rancher/k3s/config.yaml") | .content' <<<"$rendered")
  if [ -z "$config" ]; then
    echo "::error file=$template::is_server=$is_server: no /etc/rancher/k3s/config.yaml in write_files"
    bad=1
    continue
  fi
  # Each *-arg that is not a list, and each item of one that is not a string, as one line of JSON. (No "key as $k":
  # in yq 4 it changes what the expression after it reads.)
  problems=$(yq -o json -I0 '
    .[] | select(key | test("-arg$")) | (
      (select(tag != "!!seq") | {"path": path, "value": .}),
      (select(tag == "!!seq") | .[] | select(tag != "!!str") | {"path": path, "value": .})
    )
  ' <<<"$config")
  if [ -n "$problems" ]; then
    while read -r p; do
      echo "::error file=$template::is_server=$is_server: k3s config.yaml: a *-arg is not a list of strings: $p"
    done <<<"$problems"
    bad=1
  else
    echo "is_server=$is_server: every *-arg item of the k3s config.yaml is a string"
  fi
done
exit $bad
