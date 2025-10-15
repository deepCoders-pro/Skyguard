#!/usr/bin/env bash
set -euo pipefail

# ========== CONFIG ==========
SUBSCRIPTION_NAME="${SUBSCRIPTION_NAME:-Azure subscription 1}"
LOCATION="${LOCATION:-eastus}"

# Fixed suffix (no dates)
RUN_SUFFIX="${RUN_SUFFIX:-sgv3}"

# Resource names
RG_NAME="${RG_NAME:-rg-skyguard-${LOCATION}-${RUN_SUFFIX}}"
CLUSTER_NAME="${CLUSTER_NAME:-adx-skyguard-${RUN_SUFFIX}}"
DATABASE_NAME="${DATABASE_NAME:-skyguarddb${RUN_SUFFIX}}"

# ADX SKU preference
DEV_SKU_NAME="Dev(No SLA)_Standard_E2a_v4"; DEV_SKU_TIER="Standard"; DEV_SKU_CAP=1
STD_SKU_NAME="Standard_E2a_v4";             STD_SKU_TIER="Standard"; STD_SKU_CAP=2

# Event Hubs
EH_NAMESPACE="${EH_NAMESPACE:-ehns-skyguard-${RUN_SUFFIX}}"
EH_NAME="${EH_NAME:-eh-skyguard-${RUN_SUFFIX}}"
EH_DEFAULT_CG="\$Default"
API_VERSION_EH="2024-01-01"

# ADX objects
TABLE_NAME="${TABLE_NAME:-DroneTelemetry}"
MAPPING_NAME="${MAPPING_NAME:-DroneTelemetryJsonMapping}"

# Data Connection
DATA_CONN_NAME="${DATA_CONN_NAME:-dc-eh-to-adx-${RUN_SUFFIX}}"
NEW_CG_NAME="${NEW_CG_NAME:-adx-cg-${RUN_SUFFIX}}"

# Alerts / Action Group (v2 API)
ACTION_GROUP_NAME="${ACTION_GROUP_NAME:-ag-skyguard-${RUN_SUFFIX}}"
ACTION_GROUP_SHORT="${ACTION_GROUP_SHORT:-SkyGuard}"
ALERT_EMAIL="${ALERT_EMAIL:-abhishek.chandani@canopusinfosystems.com}"

LOWBAT_ALERT_NAME="${LOWBAT_ALERT_NAME:-skyguard-lowbattery-${RUN_SUFFIX}}"
NODATA_ALERT_NAME="${NODATA_ALERT_NAME:-skyguard-nodata-${RUN_SUFFIX}}"
ALERT_API="2023-12-01"   # valid in East US

# Simulator knobs
SIM_SECONDS="${SIM_SECONDS:-600}"     # 10 mins
SIM_DRONES="${SIM_DRONES:-3}"
SIM_HZ="${SIM_HZ:-1}"
SIM_GEOFENCE_BREACH="${SIM_GEOFENCE_BREACH:-false}"
REPO_ROOT="${REPO_ROOT:-$PWD}"
SIM_PATH="${SIM_PATH:-src/simulator/send_telemetry.py}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
VENV_DIR="${VENV_DIR:-.venv-skyguard-${RUN_SUFFIX}}"

log(){ printf "\n\033[1;36m[%s]\033[0m %s\n" "$(date '+%H:%M:%S')" "$*"; }

echo "== Using settings ==
SUBSCRIPTION_NAME=$SUBSCRIPTION_NAME
LOCATION=$LOCATION
RUN_SUFFIX=$RUN_SUFFIX
RG_NAME=$RG_NAME
CLUSTER_NAME=$CLUSTER_NAME
DATABASE_NAME=$DATABASE_NAME
EH_NAMESPACE=$EH_NAMESPACE
EH_NAME=$EH_NAME
DATA_CONN_NAME=$DATA_CONN_NAME
NEW_CG_NAME=$NEW_CG_NAME
ALERT_EMAIL=$ALERT_EMAIL
"

# ===== Login / subscription =====
az account show >/dev/null 2>&1 || az login 1>/dev/null
az account set --subscription "$SUBSCRIPTION_NAME" >/dev/null
SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
az config set extension.use_dynamic_install=yes_without_prompt >/dev/null

# ===== Resource Group =====
log "Resource group"
az group create --name "$RG_NAME" --location "$LOCATION" -o table >/dev/null

# ===== ADX Cluster (Dev -> fallback Standard) =====
create_cluster() {
  az kusto cluster create \
    --name "$CLUSTER_NAME" \
    --resource-group "$RG_NAME" \
    --location "$LOCATION" \
    --sku name="$1" tier="$2" capacity="$3" \
    --enable-streaming-ingest true \
    --type SystemAssigned \
    -o none
}
log "ADX cluster: try Dev(No SLA) cap=1; fallback Standard cap=2"
set +e
create_cluster "$DEV_SKU_NAME" "$DEV_SKU_TIER" "$DEV_SKU_CAP"
RC=$?
if [ $RC -ne 0 ]; then
  echo "Dev(No SLA) not available here; falling back to Standard_E2a_v4 capacity=2."
  create_cluster "$STD_SKU_NAME" "$STD_SKU_TIER" "$STD_SKU_CAP" || { echo "Cluster creation failed"; exit 1; }
fi
set -e
az kusto cluster wait -g "$RG_NAME" -n "$CLUSTER_NAME" --created

CLUSTER_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RG_NAME}/providers/Microsoft.Kusto/clusters/${CLUSTER_NAME}"

# ===== ADX Database =====
log "Database"
az kusto database create \
  --resource-group "$RG_NAME" \
  --cluster-name "$CLUSTER_NAME" \
  --database-name "$DATABASE_NAME" \
  --read-write-database location="$LOCATION" soft-delete-period="P7D" hot-cache-period="P3D" >/dev/null

# ===== Event Hubs (namespace, hub, consumer groups) with wait+retry =====
log "Event Hubs (namespace, hub, consumer groups)"
EHNS_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RG_NAME}/providers/Microsoft.EventHub/namespaces/${EH_NAMESPACE}"
EH_ID="${EHNS_ID}/eventhubs/${EH_NAME}"

# Create namespace (idempotent)
az rest --method PUT \
  --url "https://management.azure.com${EHNS_ID}?api-version=${API_VERSION_EH}" \
  --headers "Content-Type=application/json" \
  --body "{\"location\":\"$LOCATION\",\"sku\":{\"name\":\"Standard\",\"tier\":\"Standard\"},\"properties\":{}}" >/dev/null

# Wait for namespace to be Active/Succeeded
log "Waiting for EH namespace to become Active"
READY=0
for i in {1..60}; do
  NS_STATE=$(az rest --method GET --url "https://management.azure.com${EHNS_ID}?api-version=${API_VERSION_EH}" --query "properties.provisioningState" -o tsv 2>/dev/null || true)
  NS_STATUS=$(az rest --method GET --url "https://management.azure.com${EHNS_ID}?api-version=${API_VERSION_EH}" --query "properties.status" -o tsv 2>/dev/null || true)
  echo "  state=${NS_STATE:-?} status=${NS_STATUS:-?}"
  if [[ "${NS_STATE}" == "Succeeded" || "${NS_STATUS}" == "Active" ]]; then READY=1; break; fi
  sleep 10
done
if [[ $READY -ne 1 ]]; then
  echo "❌ Timeout waiting for EH namespace to be ready"; exit 1
fi

# Helper: PUT with retries (handles NamespaceInTransition)
retry_put() {
  local URL="$1" BODY="$2" WHAT="$3" TRIES="${4:-20}" DELAY="${5:-6}"
  local n=1 RESP RC
  while :; do
    set +e
    RESP=$(az rest --only-show-errors \
      --method PUT --url "$URL" \
      --headers "Content-Type=application/json" \
      --body "$BODY" 2>&1)
    RC=$?
    set -e
    if [[ $RC -eq 0 ]]; then
      echo "✅ $WHAT created."; break
    fi
    if echo "$RESP" | grep -qi "NamespaceInTransition"; then
      echo "⏳ $WHAT waiting for namespace transition… (attempt $n/$TRIES)"; sleep "$DELAY"
    else
      echo "⏳ $WHAT transient error, retrying… (attempt $n/$TRIES)"; sleep "$DELAY"
    fi
    if [[ $n -ge $TRIES ]]; then
      echo "❌ $WHAT failed after $TRIES attempts"; echo "$RESP"; exit 1
    fi
    ((n++))
  done
}

# Create Event Hub + consumer groups with retries
retry_put "https://management.azure.com${EH_ID}?api-version=${API_VERSION_EH}" \
  '{"properties":{"messageRetentionInDays":1,"partitionCount":2}}' \
  "Event Hub ${EH_NAME}"

CG_DEFAULT_ID="${EH_ID}/consumerGroups/${EH_DEFAULT_CG}"
retry_put "https://management.azure.com${CG_DEFAULT_ID}?api-version=${API_VERSION_EH}" \
  '{"properties":{}}' "Consumer group $EH_DEFAULT_CG"

NEW_CG_ID="${EH_ID}/consumerGroups/${NEW_CG_NAME}"
retry_put "https://management.azure.com${NEW_CG_ID}?api-version=${API_VERSION_EH}" \
  '{"properties":{}}' "Consumer group ${NEW_CG_NAME}"

# ===== Table + JSON mapping =====
log "Kusto table + mapping"
KQL=$(cat <<'KQL'
.create table DroneTelemetry (ts: datetime, droneId: string, dockId: string, lat: real, lon: real, alt: real, battery: int, status: string, speed: real);
.create-or-alter table DroneTelemetry ingestion json mapping "DroneTelemetryJsonMapping" '[{"Column":"ts","DataType":"datetime","Properties":{"Path":"$.ts"}},{"Column":"droneId","DataType":"string","Properties":{"Path":"$.droneId"}},{"Column":"dockId","DataType":"string","Properties":{"Path":"$.dockId"}},{"Column":"lat","DataType":"real","Properties":{"Path":"$.lat"}},{"Column":"lon","DataType":"real","Properties":{"Path":"$.lon"}},{"Column":"alt","DataType":"real","Properties":{"Path":"$.alt"}},{"Column":"battery","DataType":"int","Properties":{"Path":"$.battery"}},{"Column":"status","DataType":"string","Properties":{"Path":"$.status"}},{"Column":"speed","DataType":"real","Properties":{"Path":"$.speed"}}]';
KQL
)
az kusto script create \
  --name "create-${TABLE_NAME}-mapping-${RUN_SUFFIX}" \
  --cluster-name "$CLUSTER_NAME" \
  --resource-group "$RG_NAME" \
  --database-name "$DATABASE_NAME" \
  --script-content "$KQL" \
  --continue-on-errors false -o none

# ===== RBAC for Event Hubs Data Receiver (ADX MSI) =====
log "RBAC: Event Hubs Data Receiver"
CLUSTER_PRINCIPAL_ID=$(az kusto cluster show -g "$RG_NAME" -n "$CLUSTER_NAME" --query identity.principalId -o tsv)
az role assignment create \
  --assignee-object-id "$CLUSTER_PRINCIPAL_ID" \
  --assignee-principal-type ServicePrincipal \
  --role "Azure Event Hubs Data Receiver" \
  --scope "$EH_ID" >/dev/null 2>&1 || true

# ===== Data connection (EH → ADX) =====
log "Data connection (Event Hub → ADX) on CG=${NEW_CG_NAME}"
az kusto data-connection event-hub create \
  --cluster-name "$CLUSTER_NAME" \
  --name "${DATA_CONN_NAME}-${NEW_CG_NAME}" \
  --database-name "$DATABASE_NAME" \
  --resource-group "$RG_NAME" \
  --location "$LOCATION" \
  --event-hub-resource-id "$EH_ID" \
  --consumer-group "$NEW_CG_NAME" \
  --managed-identity-resource-id "$CLUSTER_ID" \
  --table-name "$TABLE_NAME" \
  --mapping-rule-name "$MAPPING_NAME" \
  --data-format JSON \
  --compression None \
  -o none

# ===== Action Group (Email) =====
log "Action Group (email: $ALERT_EMAIL)"
az monitor action-group create \
  --resource-group "$RG_NAME" \
  --name "$ACTION_GROUP_NAME" \
  --short-name "$ACTION_GROUP_SHORT" \
  --action email ops "$ALERT_EMAIL" >/dev/null
ACTION_GROUP_ID="$(az monitor action-group show -g "$RG_NAME" -n "$ACTION_GROUP_NAME" --query id -o tsv)"
if [[ -z "$ACTION_GROUP_ID" ]]; then
  echo "❌ Could not resolve Action Group ID"; exit 1
fi
log "Using Action Group ID: $ACTION_GROUP_ID"

# ===== Alerts (v2 scheduledQueryRules with adx()) =====
create_v2_alert () {
  local RULE_NAME="$1"
  local DISPLAY="$2"
  local SEVERITY="$3"
  local FREQ_ISO="$4"     # e.g. PT5M
  local WINDOW_ISO="$5"   # e.g. PT5M
  local OP="$6"           # GreaterThanOrEqual | LessThan | ...
  local THRESH="$7"       # number
  local QUERY="$8"

  local RULE_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RG_NAME}/providers/Microsoft.Insights/scheduledQueryRules/${RULE_NAME}"

  # actions.actionGroups MUST be array of strings (resource IDs)
  local BODY
  BODY="$(cat <<EOF
{
  "location": "${LOCATION}",
  "identity": { "type": "SystemAssigned" },
  "kind": "LogAlert",
  "properties": {
    "displayName": "${DISPLAY}",
    "description": "${DISPLAY}",
    "enabled": true,
    "severity": ${SEVERITY},
    "scopes": ["${CLUSTER_ID}"],
    "evaluationFrequency": "${FREQ_ISO}",
    "windowSize": "${WINDOW_ISO}",
    "criteria": {
      "allOf": [{
        "criterionType": "StaticThresholdCriterion",
        "query": "${QUERY}",
        "timeAggregation": "Count",
        "operator": "${OP}",
        "threshold": ${THRESH},
        "failingPeriods": { "numberOfEvaluationPeriods": 1, "minFailingPeriodsToAlert": 1 }
      }]
    },
    "actions": { "actionGroups": [ "${ACTION_GROUP_ID}" ] }
  }
}
EOF
)"

  set +e
  local RESP
  RESP=$(az rest --only-show-errors \
    --method PUT \
    --url "https://management.azure.com${RULE_ID}?api-version=${ALERT_API}" \
    --headers "Content-Type=application/json" \
    --body "${BODY}" 2>&1)
  local RC=$?
  set -e

  if [[ $RC -ne 0 ]]; then
    echo "⚠️  Failed to create alert '${RULE_NAME}'. Continuing so simulator can run."
    echo "---- begin error ----"; echo "${RESP}"; echo "----  end error  ----"
  else
    echo "✅ Alert '${RULE_NAME}' created."
    # Give the alert's MI read on ADX
    local RULE_MI
    RULE_MI=$(az rest --method GET \
      --url "https://management.azure.com${RULE_ID}?api-version=${ALERT_API}" \
      --query "identity.principalId" -o tsv)
    az role assignment create \
      --assignee-object-id "${RULE_MI}" \
      --assignee-principal-type ServicePrincipal \
      --role "Kusto Data Reader" \
      --scope "${CLUSTER_ID}" >/dev/null 2>&1 || true
  fi
}

log "Creating alerts (v2)"
LOWBAT_QUERY="adx('https://${CLUSTER_NAME}.${LOCATION}.kusto.windows.net;fed=true').database('${DATABASE_NAME}').['${TABLE_NAME}'] | where status == 'flying' and battery < 20 | where ts between (ago(5m) .. now())"
create_v2_alert "${LOWBAT_ALERT_NAME}" "Low battery while flying" 2 "PT5M" "PT5M" "GreaterThanOrEqual" 1 "${LOWBAT_QUERY}"

NODATA_QUERY="adx('https://${CLUSTER_NAME}.${LOCATION}.kusto.windows.net;fed=true').database('${DATABASE_NAME}').['${TABLE_NAME}'] | where ts between (ago(10m) .. now()) | take 1"
create_v2_alert "${NODATA_ALERT_NAME}" "No telemetry in last 10m" 3 "PT5M" "PT10M" "LessThan" 1 "${NODATA_QUERY}"

# ===== Producer SAS + start simulator =====
log "Producer SAS (send-only) & start simulator"
NS_AUTH_ID="${EHNS_ID}/AuthorizationRules/sendonly"
az rest --method PUT \
  --url "https://management.azure.com${NS_AUTH_ID}?api-version=${API_VERSION_EH}" \
  --headers "Content-Type=application/json" \
  --body '{"properties":{"rights":["Send"]}}' >/dev/null

PRODUCER_CONN=$(az rest --method POST \
  --url "https://management.azure.com${NS_AUTH_ID}/listKeys?api-version=${API_VERSION_EH}" \
  --headers "Content-Type=application/json" \
  --body '{}' \
  --query primaryConnectionString -o tsv)
if [[ -z "${PRODUCER_CONN:-}" ]]; then
  echo "❌ Failed to get Event Hub connection string"; exit 1
fi

# Make env visible to sanity check AND the simulator
export EVENTHUB_CONNECTION_STRING="${PRODUCER_CONN}"
export EVENTHUB_NAME="${EH_NAME}"

# Resolve repo root reliably from this script's location
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$SCRIPT_DIR}"
SIM_ABS="${REPO_ROOT}/${SIM_PATH}"

if [[ ! -f "${SIM_ABS}" ]]; then
  echo "❌ Simulator not found at ${SIM_ABS}"
  echo "   Set REPO_ROOT=/path/to/repo or fix SIM_PATH (current: ${SIM_PATH})"
  exit 1
fi

# Python venv & deps
log "Creating/activating venv: ${VENV_DIR}"
"${PYTHON_BIN}" -m venv "${VENV_DIR}"
# shellcheck disable=SC1090
. "${VENV_DIR}/bin/activate" || { echo "❌ Failed to activate venv"; exit 1; }
python -m pip install -q --upgrade pip
python -m pip install -q azure-eventhub python-dotenv

# Sanity: verify imports & env BEFORE starting
log "Simulator sanity checks"
python - <<'PY'
import os, sys
print("Python:", sys.version.split()[0])
print("EH name:", os.getenv("EVENTHUB_NAME"))
print("Conn present:", bool(os.getenv("EVENTHUB_CONNECTION_STRING")))
try:
    import azure.eventhub
    print("azure-eventhub import OK")
except Exception as e:
    print("azure-eventhub import failed:", e); sys.exit(2)
PY

# Run simulator (unbuffered) and show the exact command
export PYTHONUNBUFFERED=1
log "Starting simulator → EH '${EH_NAME}' (${SIM_DRONES} drones @ ${SIM_HZ} Hz for ${SIM_SECONDS}s)"
set -x
EVENTHUB_CONNECTION_STRING="${PRODUCER_CONN}" \
EVENTHUB_NAME="${EH_NAME}" \
python "${SIM_ABS}" --seconds "${SIM_SECONDS}" --drones "${SIM_DRONES}" --hz "${SIM_HZ}" \
  $( [[ "${SIM_GEOFENCE_BREACH}" == "true" ]] && echo --geofence-breach )
SIM_RC=$?
set +x

deactivate

if [[ $SIM_RC -ne 0 ]]; then
  echo "❌ Simulator exited with code $SIM_RC"
  exit $SIM_RC
fi

# ===== Verify alert rules exist (CLI) =====
log "Verifying scheduledQueryRules in resource group"
az rest --method GET \
  --url "https://management.azure.com/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RG_NAME}/providers/Microsoft.Insights/scheduledQueryRules?api-version=${ALERT_API}" \
  -o jsonc

echo
echo "✅ Deployment complete, simulator ran."
echo "   RG:             $RG_NAME"
echo "   Cluster:        $CLUSTER_NAME"
echo "   Database:       $DATABASE_NAME"
echo "   EH Namespace:   $EH_NAMESPACE"
echo "   EH Name:        $EH_NAME"
echo "   Consumer Group: $NEW_CG_NAME"
echo "   Data Conn:      ${DATA_CONN_NAME}-${NEW_CG_NAME}"
echo "   Alerts:         $LOWBAT_ALERT_NAME, $NODATA_ALERT_NAME (ActionGroup=$ACTION_GROUP_NAME)"
echo
echo "ADX quick checks:"
echo "  database(\"$DATABASE_NAME\").$TABLE_NAME | count"
echo "  database(\"$DATABASE_NAME\").$TABLE_NAME | take 5"
