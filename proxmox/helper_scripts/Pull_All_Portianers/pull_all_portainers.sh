#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_CONFIG_FILE="${SCRIPT_DIR}/portainers.json"

for cmd in curl jq; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: '$cmd' is required. Install it with: apt-get update && apt-get install -y $cmd" >&2
    exit 1
  fi
done

if [ "$#" -ge 1 ] && [ -n "${1:-}" ]; then
  CONFIG_FILE="$1"
else
  read -rp "Enter path to portainers JSON file [${DEFAULT_CONFIG_FILE}]: " RAW_CONFIG_FILE
  CONFIG_FILE="${RAW_CONFIG_FILE:-$DEFAULT_CONFIG_FILE}"
fi

# Expand leading ~ if the user typed a home-relative path
if [[ "$CONFIG_FILE" == ~* ]]; then
  CONFIG_FILE="${CONFIG_FILE/#\~/$HOME}"
fi

if [ ! -f "$CONFIG_FILE" ]; then
  echo "Error: config file not found: $CONFIG_FILE" >&2
  exit 1
fi

sanitize_name() {
  printf '%s' "$1" \
    | tr -cs 'A-Za-z0-9._-' '_' \
    | sed -E 's/^_+//; s/_+$//'
}

failures=0

while IFS= read -r entry; do
  enabled="$(echo "$entry" | jq -r 'if .enabled == null then true else .enabled end')"
  raw_name="$(echo "$entry" | jq -r '.name // ""')"
  url="$(echo "$entry" | jq -r '.url // "http://127.0.0.1:9000"')"
  token="$(echo "$entry" | jq -r '.token // ""')"

  server_name="$(sanitize_name "$raw_name")"
  [ -z "$server_name" ] && server_name="portainer"

  if [ "$enabled" != "true" ]; then
    echo "Skipping [${server_name}] (enabled=false)"
    continue
  fi

  if [ -z "$token" ] || [[ "$token" == ptr_replace_with_* ]]; then
    echo "Skipping [${server_name}] (missing or placeholder token)" >&2
    failures=$((failures + 1))
    continue
  fi

  url="${url%/}"
  out_dir="${SCRIPT_DIR}/portainer_api_export_${server_name}"
  mkdir -p "$out_dir"

  curl_opts=(-fsSL)
  if [[ "$url" == https://* ]]; then
    curl_opts+=(-k)
  fi
  auth_header=(-H "X-API-Key: ${token}")

  echo "=== Pulling from [${server_name}] (${url}) ==="

  if ! endpoints_json="$(curl "${curl_opts[@]}" "${auth_header[@]}" "${url}/api/endpoints")"; then
    echo "Error: failed to fetch endpoints from ${url}" >&2
    failures=$((failures + 1))
    continue
  fi

  if ! stacks_json="$(curl "${curl_opts[@]}" "${auth_header[@]}" "${url}/api/stacks")"; then
    echo "Error: failed to fetch stacks from ${url}" >&2
    failures=$((failures + 1))
    continue
  fi

  while IFS= read -r stack; do
    sid="$(echo "$stack" | jq -r '.Id')"
    raw_sname="$(echo "$stack" | jq -r '.Name')"
    sname="$(sanitize_name "$raw_sname")"
    [ -z "$sname" ] && sname="stack-${sid}"

    eid="$(echo "$stack" | jq -r '.EndpointId')"
    stype="$(echo "$stack" | jq -r '.Type')"

    raw_ename="$(echo "$endpoints_json" | jq -r --argjson id "$eid" '.[] | select(.Id == $id) | .Name // ""')"
    ename="$(sanitize_name "$raw_ename")"
    [ -z "$ename" ] && ename="endpoint-${eid}"

    stack_dir="${out_dir}/${ename}/${sname}"
    mkdir -p "$stack_dir"

    echo "$stack" | jq 'del(.Webhook)' > "${stack_dir}/stack.meta.json"

    if curl "${curl_opts[@]}" "${auth_header[@]}" "${url}/api/stacks/${sid}/file" \
      | jq -r '.StackFileContent // empty' > "${stack_dir}/compose.yaml"; then
      if [ ! -s "${stack_dir}/compose.yaml" ]; then
        rm -f "${stack_dir}/compose.yaml"
      fi
    fi

    env_count="$(echo "$stack" | jq -r '(.Env // []) | length')"
    if [ "$env_count" -gt 0 ]; then
      echo "$stack" | jq -r '.Env[] | "\(.name)=\(.value)"' > "${stack_dir}/stack.env"
    fi

    echo "  Exported [${ename}] ${sname} (id=${sid}, type=${stype})"
  done < <(echo "$stacks_json" | jq -c '.[]')

  echo "Saved [${server_name}] -> ${out_dir}"
done < <(jq -c '.portainers[]' "$CONFIG_FILE")

if [ "$failures" -gt 0 ]; then
  echo "Completed with ${failures} error(s)/skip(s)." >&2
  exit 1
fi

echo "All Portainer exports complete."