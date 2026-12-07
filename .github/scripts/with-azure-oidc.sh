#!/usr/bin/env bash
set -euo pipefail
umask 077

export AZURE_FEDERATED_TOKEN_FILE="${AZURE_FEDERATED_TOKEN_FILE:-${RUNNER_TEMP:?}/.azure-federated-token}"
token_file=$AZURE_FEDERATED_TOKEN_FILE
next_token_file=$(mktemp "${token_file}.XXXXXX")
refresh_pid=

cleanup() {
  if [[ -n $refresh_pid ]]; then
    kill "$refresh_pid" 2>/dev/null || true
    wait "$refresh_pid" || true
  fi
  rm -f "$next_token_file" "$token_file"
}
trap cleanup EXIT

refresh_token() {
  curl --fail --silent --show-error --connect-timeout 5 --max-time 15 --retry 2 --retry-max-time 30 \
    -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=api://AzureADTokenExchange" \
    | jq -er '.value | strings | select(length > 0)' > "$next_token_file" &&
    mv -f "$next_token_file" "$token_file"
}

# Every new ARM client exchanges the assertion, including during teardown.
# Replace it atomically so concurrent clients always read a complete token.
refresh_token
(
  trap 'kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM
  sleep_pid=
  while true; do
    sleep 60 &
    sleep_pid=$!
    wait "$sleep_pid"
    if ! refresh_token; then
      echo '::warning::Could not refresh the Azure federated token. Retrying in one minute.' >&2
    fi
  done
) &
refresh_pid=$!

"$@"
