#!/bin/sh
# Seeds n8n with the credentials and workflows from this repo. Runs after the
# server is healthy (import needs an owner). Workflows are matched on `id` and
# OVERWRITTEN on every `up`; set N8N_BOOTSTRAP=false to keep browser edits.

set -eu

if [ "${N8N_BOOTSTRAP:-true}" != "true" ]; then
  echo "[bootstrap] N8N_BOOTSTRAP is not true, leaving the instance alone."
  exit 0
fi

SRC=/bootstrap
WORK=/tmp/n8n-bootstrap

: "${N8N_OLLAMA_URL:=http://host.docker.internal:11434}"
: "${N8N_OLLAMA_MODEL:=llama3.2}"

on_error() {
  echo
  echo "[bootstrap] FAILED."
  echo "[bootstrap] 'Failed to find owner' above means n8n has no account yet."
  echo "[bootstrap]   -> set N8N_OWNER_MANAGED=true in .env, or create the account"
  echo "[bootstrap]      in the browser once, then run: docker compose up -d n8n-init"
}
trap on_error EXIT

# Fills the ${N8N_OLLAMA_*} placeholders; rendering to /tmp keeps the repo read-only.
render() {
  sed -e "s|\${N8N_OLLAMA_URL}|${N8N_OLLAMA_URL}|g" \
      -e "s|\${N8N_OLLAMA_MODEL}|${N8N_OLLAMA_MODEL}|g" \
      "$1" >"$2"
}

rm -rf "$WORK"
mkdir -p "$WORK/credentials" "$WORK/workflows"

for f in "$SRC"/credentials/*.json; do
  [ -e "$f" ] || continue
  render "$f" "$WORK/credentials/$(basename "$f")"
done
for f in "$SRC"/workflows/*.json; do
  [ -e "$f" ] || continue
  render "$f" "$WORK/workflows/$(basename "$f")"
done

# Plain JSON in; n8n encrypts it with the instance key on import.
if [ -n "$(ls -A "$WORK/credentials" 2>/dev/null)" ]; then
  echo "[bootstrap] importing credentials (Ollama at ${N8N_OLLAMA_URL})"
  n8n import:credentials --separate --input="$WORK/credentials"
fi

if [ -n "$(ls -A "$WORK/workflows" 2>/dev/null)" ]; then
  echo "[bootstrap] importing workflows"
  n8n import:workflow --separate --input="$WORK/workflows"

  # Imports land deactivated (--activeState=fromJson needs queue mode), so
  # re-activate the ones marked active in their JSON.
  for f in "$WORK"/workflows/*.json; do
    [ -e "$f" ] || continue
    id=$(node -e 'const w=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (w.active && w.id) console.log(w.id)' "$f")
    [ -n "$id" ] || continue
    echo "[bootstrap] publishing workflow $id"
    n8n publish:workflow --id="$id"
  done
fi

trap - EXIT
echo "[bootstrap] done."