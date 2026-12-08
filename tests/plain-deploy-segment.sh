set -euo pipefail
# ---- Build the deployment from the manifest ----
# Platform-owned secrets (e.g. the Sabre proxy JWT) are Key Vault references added outside this repo.
# Carry them across so a deploy never drops them; plain-value secrets can't be (values are never returned).
echo "📄 Processing manifest ${DEV_MANIFEST}..."
jq '[.properties.configuration.secrets // [] | .[] | select(.keyVaultUrl != null)]' current.json > /tmp/current-kv-secrets.json
yq -o=json '.' "${DEV_MANIFEST}" > dev.json

APP_CONTAINER_COUNT=$(jq '.properties.template.containers | length' dev.json)
if [ "$APP_CONTAINER_COUNT" -ne 1 ]; then
  echo "❌ Manifest must contain exactly 1 container. Found: $APP_CONTAINER_COUNT"
  exit 1
fi

jq --arg appImage "${APP_IMAGE}" \
   --slurpfile currentKvSecrets /tmp/current-kv-secrets.json \
  '
  .properties.template.containers[0].image = $appImage
  |
  ((.properties.configuration.secrets // []) as $declared
   | $declared + (($currentKvSecrets[0] // []) | map(select(.name as $n | ($declared | map(.name) | index($n)) == null)))) as $secrets
  | if ($secrets | length) > 0 then .properties.configuration.secrets = $secrets else . end
  ' dev.json > merged.json

# ---- Validate every secretRef resolves ----
MISSING=$(jq -r '
  (.properties.configuration.secrets // [] | map(.name)) as $names
  | [.properties.template.containers[]? | (.env // [])[]? | select(.secretRef != null) | .secretRef]
  | unique | map(select(. as $r | $names | index($r) | not)) | join(", ")' merged.json)
if [ -n "$MISSING" ]; then
  echo "❌ secretRef(s) not defined on the app or in the manifest: ${MISSING}"
  exit 1
fi

