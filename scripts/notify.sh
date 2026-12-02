#!/usr/bin/env bash
# Sends an alert to ntfy from a workflow. NTFY_URL (server and topic) and NTFY_TOKEN (publish only)
# come from the repository's variable and secret. Without them it only prints the message, and the
# failed run itself is the alert (GitHub mails it).
#
# Usage: scripts/notify.sh <min|low|default|high|urgent> <message>
set -euo pipefail

priority=${1:?usage: notify.sh <priority> <message>}
shift
message="$*"
echo "[$priority] $message"
if [ -z "${NTFY_URL:-}" ] || [ -z "${NTFY_TOKEN:-}" ]; then
  echo "::warning::NTFY_URL or NTFY_TOKEN not set, alert not sent"
  exit 0
fi
tags=package
case $priority in high | urgent) tags=warning ;; esac
for attempt in 1 2 3; do
  if curl -fsS --max-time 15 -o /dev/null \
    -H "Authorization: Bearer $NTFY_TOKEN" -H "Priority: $priority" -H "Tags: $tags" \
    -H "Title: ${GITHUB_REPOSITORY:-podman}" --data-binary "$message" "$NTFY_URL"; then
    exit 0
  fi
  sleep $((attempt * 10))
done
echo "::error::could not reach ntfy"
exit 1
