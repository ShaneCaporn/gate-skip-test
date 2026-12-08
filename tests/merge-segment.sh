set -euo pipefail
# ---- Extract platform sidecar container ----
echo "🔍 Extracting platform sidecar container..."
jq -e --arg n "${PLATFORM_SIDECAR_NAME}" \
  '.properties.template.containers[] | select(.name == $n)' current.json > /tmp/sidecar.json

# ---- Extract platform secret ----
echo "🔍 Extracting platform secret..."
jq -e --arg n "${PLATFORM_SECRET_NAME}" \
  '.properties.configuration.secrets[] | select(.name == $n)' current.json > /tmp/ddsecret.json

# ---- Extract current volumes ----
echo "🔍 Extracting current volumes..."
jq '.properties.template.volumes // []' current.json > /tmp/current-volumes.json

# ---- Extract current Key Vault secret references ----
# Platform-owned secrets (e.g. the Sabre proxy JWT) are Key Vault references added outside this repo.
# Carry them across so a deploy never drops them; plain-value secrets can't be (values are never returned).
echo "🔍 Extracting current Key Vault secret references..."
jq '[.properties.configuration.secrets // [] | .[] | select(.keyVaultUrl != null)]' current.json > /tmp/current-kv-secrets.json

# ---- Convert developer YAML to JSON ----
echo "📄 Processing developer manifest..."
yq -o=json '.' "${DEV_MANIFEST}" > dev.json

# ---- Validate developer manifest has exactly one app container ----
APP_CONTAINER_COUNT=$(jq --arg sidecarName "${PLATFORM_SIDECAR_NAME}" '[.properties.template.containers[] | select(.name != $sidecarName)] | length' dev.json)
if [ "$APP_CONTAINER_COUNT" -ne 1 ]; then
  echo "❌ Developer manifest must contain exactly 1 non-sidecar app container. Found: $APP_CONTAINER_COUNT"
  exit 1
fi

# ---- Get app container name ----
APP_CONTAINER_NAME=$(jq -r --arg sidecarName "${PLATFORM_SIDECAR_NAME}" '.properties.template.containers[] | select(.name != $sidecarName) | .name' dev.json)
echo "✅ App container name: ${APP_CONTAINER_NAME}"

# ---- Validate app container has image defined ----
APP_IMAGE_IN_MANIFEST=$(jq -r --arg appContainerName "${APP_CONTAINER_NAME}" '.properties.template.containers[] | select(.name == $appContainerName) | .image // empty' dev.json)
if [ -z "$APP_IMAGE_IN_MANIFEST" ]; then
  echo "❌ Developer manifest app container '${APP_CONTAINER_NAME}' must define an image."
  exit 1
fi

# ---- Determine final image (use override if provided) ----
if [ -n "${APP_IMAGE_NAME_OVERRIDE}" ] && [ -n "${APP_IMAGE_TAG_OVERRIDE}" ]; then
  APP_IMAGE="${APP_IMAGE_NAME_OVERRIDE}:${APP_IMAGE_TAG_OVERRIDE}"
  echo "🏷️ Using image override from workflow inputs: ${APP_IMAGE}"
else
  APP_IMAGE="$APP_IMAGE_IN_MANIFEST"
  echo "🏷️ Using image from developer manifest: ${APP_IMAGE}"
fi

# ---- Merge developer manifest with platform sidecar ----
echo "🔄 Merging developer manifest with platform sidecar..."
jq \
  --arg sidecarName "${PLATFORM_SIDECAR_NAME}" \
  --arg appContainerName "${APP_CONTAINER_NAME}" \
  --arg appImage "${APP_IMAGE}" \
  --arg appImageTag "${APP_IMAGE_TAG_OVERRIDE}" \
  --arg secretName "${PLATFORM_SECRET_NAME}" \
  --slurpfile sidecar /tmp/sidecar.json \
  --slurpfile currentVolumes /tmp/current-volumes.json \
  --slurpfile ddsecret /tmp/ddsecret.json \
  --slurpfile currentKvSecrets /tmp/current-kv-secrets.json \
  '
  .properties.template.containers =
    (
      (.properties.template.containers // [])
      | map(
          if .name == $appContainerName then
            .image = $appImage
            |
            .env =
              (
                (
                  ((.env // []) | map(select(.name != "DD_VERSION")))
                ) + (if $appImageTag != "" then [{"name": "DD_VERSION", "value": $appImageTag}] else [] end)
              )
          else
            .
          end
        )
      | map(select(.name != $sidecarName))
    ) + [$sidecar[0]]
  |
  .properties.template.volumes =
    (
      (
        ((.properties.template.volumes // []) + ($currentVolumes[0] // []))
        | unique_by(.name)
      ) as $baseVolumes
      |
      (
        [.properties.template.containers[]? | (.volumeMounts // [])[]? | .volumeName]
        | unique
      ) as $requiredVolumeNames
      |
      reduce $requiredVolumeNames[] as $volumeName ($baseVolumes;
        if (map(.name) | index($volumeName)) == null then
          . + [{"name": $volumeName, "storageType": "EmptyDir"}]
        else
          .
        end
      )
    )
  |
  .properties.configuration.secrets =
    (
      (
        ((.properties.configuration.secrets // [])
        | map(select(.name != $secretName)))
        + [$ddsecret[0]]
      ) as $declared
      | $declared + (($currentKvSecrets[0] // []) | map(select(.name as $n | ($declared | map(.name) | index($n)) == null)))
    )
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

