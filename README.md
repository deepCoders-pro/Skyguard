# SkyGuard – One‑Click ADX + Event Hubs + Alerts + Simulator (Script Edition)

This README explains how to stand up the entire pipeline **using a single shell script**: `deploy_telemetry.sh`.

What the script does, end‑to‑end:

- Creates **Resource Group**
- Creates **Azure Data Explorer (ADX)** cluster + **database**
- Creates **Event Hubs** namespace + **event hub** + **consumer groups**
- Creates **Kusto table** `DroneTelemetry` + **JSON ingestion mapping**
- Wires up **Event Hub → ADX data connection** (using the ADX cluster’s Managed Identity)
- Creates **Action Group (email)**
- Creates two **Azure Monitor v2 Log Alerts** against ADX:
  - `skyguard-lowbattery-<suffix>` – low battery while flying
  - `skyguard-nodata-<suffix>` – no telemetry in last 10 minutes
- Spins up a local **Python simulator** that streams drone telemetry to Event Hubs (no .env required)

> The script is idempotent-ish. For a clean stack each time, **change `RUN_SUFFIX`**.


---

## Prerequisites

- **Azure CLI** logged in and set to your subscription
  ```bash
  az login
  az account set --subscription "Azure subscription 1"
  ```
- **Permissions**: You need to be able to create RGs, Kusto clusters/dbs, Event Hubs, Action Groups, Role Assignments, and Alerts (Owner/Contributor + User Access Administrator typically works).
- **Python 3.10+** available locally (the script creates a venv for the simulator).
- **Outbound internet** to call ARM via `az rest`.
- Run the script from the **repo root** so it can find `src/simulator/send_telemetry.py`.


---

## Quick Start

From the repo root (where `deploy_telemetry.sh` lives):

```bash
chmod +x deploy_telemetry.sh

# Minimal run with defaults (LOCATION=eastus, RUN_SUFFIX=sgv1)
./deploy_telemetry.sh

# Or customize on the fly:
RUN_SUFFIX=sgv2 LOCATION=eastus SUBSCRIPTION_NAME="Azure subscription 1" ./deploy_telemetry.sh
```

The script prints progress like:

```
[00:12:00] Resource group
[00:12:15] ADX cluster: try Dev(No SLA) cap=1; fallback Standard cap=2
[00:13:20] Database
[00:13:22] Event Hubs (namespace, hub, consumer groups)
[00:13:22] Waiting for EH namespace to become Active
  state=Creating status=?
  state=Succeeded status=Active
[00:13:55] Kusto table + mapping
[00:14:05] RBAC: Event Hubs Data Receiver
[00:14:10] Data connection (Event Hub → ADX) on CG=adx-cg-<suffix>
[00:14:20] Action Group (email: you@example.com)
[00:14:25] Creating alerts (v2)
[00:14:30] Producer SAS (send-only) & start simulator
[00:14:35] Creating/activating venv: .venv-skyguard-<suffix>
[00:14:40] Simulator sanity checks
Python: 3.11.x
EH name: eh-skyguard-<suffix>
Conn present: True
...
Starting simulator → EH 'eh-skyguard-<suffix>' (3 drones @ 1 Hz for 600s)
```


---

## Naming & Variables

You can override any of these via env vars when you invoke the script.

| Var | Default | Purpose |
| --- | --- | --- |
| `SUBSCRIPTION_NAME` | `Azure subscription 1` | Target subscription name for `az account set` |
| `LOCATION` | `eastus` | Azure region |
| `RUN_SUFFIX` | `sgv1` | **Required for uniqueness**; appended to most resource names |
| `RG_NAME` | `rg-skyguard-<location>-<suffix>` | Resource group |
| `CLUSTER_NAME` | `adx-skyguard-<suffix>` | ADX cluster |
| `DATABASE_NAME` | `skyguarddb<suffix>` | ADX database |
| `EH_NAMESPACE` | `ehns-skyguard-<suffix>` | Event Hubs namespace |
| `EH_NAME` | `eh-skyguard-<suffix>` | Event Hub |
| `NEW_CG_NAME` | `adx-cg-<suffix>` | Dedicated consumer group for ADX |
| `DATA_CONN_NAME` | `dc-eh-to-adx-<suffix>` | ADX data connection prefix |
| `ACTION_GROUP_NAME` | `ag-skyguard-<suffix>` | Monitor Action Group |
| `LOWBAT_ALERT_NAME` | `skyguard-lowbattery-<suffix>` | Alert rule (v2) |
| `NODATA_ALERT_NAME` | `skyguard-nodata-<suffix>` | Alert rule (v2) |
| `ALERT_EMAIL` | *(your email)* | Email receiver for Action Group |
| `SIM_SECONDS` | `600` | Simulator run duration |
| `SIM_DRONES` | `3` | Number of simulated drones |
| `SIM_HZ` | `1` | Messages per second per drone |
| `SIM_GEOFENCE_BREACH` | `false` | If `true`, simulate a geofence breach |
| `PYTHON_BIN` | `python3` | Python executable for venv |

**Important paths** (relative to repo root):
- Simulator script: `src/simulator/send_telemetry.py`
- The script creates a venv at: `.venv-skyguard-<suffix>`


---

## What the script creates (by example, `RUN_SUFFIX=sgv2`)

- RG: `rg-skyguard-eastus-sgv2`
- ADX Cluster: `adx-skyguard-sgv2`
- ADX DB: `skyguarddbsgv2`
- Event Hubs Namespace: `ehns-skyguard-sgv2`
- Event Hub: `eh-skyguard-sgv2`
- Consumer Groups: `$Default`, `adx-cg-sgv2`
- ADX Table: `DroneTelemetry` (with JSON mapping `DroneTelemetryJsonMapping`)
- Data Connection: `dc-eh-to-adx-sgv2-adx-cg-sgv2`
- Action Group: `ag-skyguard-sgv2` (email: `you@example.com`)
- Alerts (v2): `skyguard-lowbattery-sgv2`, `skyguard-nodata-sgv2`


---

## Verifying the deployment

1. **ADX data landing**
   - In ADX Query:
     ```kusto
     database("skyguarddb<suffix>").DroneTelemetry | take 5
     database("skyguarddb<suffix>").DroneTelemetry | count
     ```

2. **Alert rules created**
   - Azure Portal → Monitor → Alerts → Alert rules (filter by your RG)
   - Or CLI:
     ```bash
     az rest --method GET        --url "https://management.azure.com/subscriptions/$(az account show --query id -o tsv)/resourceGroups/rg-skyguard-<location>-<suffix>/providers/Microsoft.Insights/scheduledQueryRules?api-version=2023-12-01"        -o jsonc
     ```

3. **Simulator ran**
   - The log shows *“Starting simulator → EH …”* then prints any errors if they occur.
   - The simulator uses env vars **injected by the script** (`EVENTHUB_CONNECTION_STRING`, `EVENTHUB_NAME`) — **no `.env` file is needed**.


---

## Common issues & fixes

### “Waiting for EH namespace to become Active”
Event Hubs namespaces take time to initialize. The script polls ARM until the namespace is **`Succeeded` + `Active`** before creating consumer groups and data connections. If you aborted midway, re‑run with the same `RUN_SUFFIX` (idempotent) or pick a new `RUN_SUFFIX` for a clean stack.

### `NamespaceInTransition` (Creating)
You tried to create child resources while the EH namespace is still creating. Just **re‑run the script**; it will detect when the namespace is Active and proceed.

### “Event hub resource id and consumer group tuple provided are already used”
A data connection already exists for that EventHub+ConsumerGroup pair. Use a **new `RUN_SUFFIX`** (which creates a new CG and DC name), or delete the existing data connection.

### Alerts don’t appear
- Confirm the **Action Group ID** is resolved (the script prints it).
- Ensure the alert rules API version is supported in your region (`2023-12-01` for East US).
- If you only see warnings during “Creating alerts (v2)”, re‑run the script; it tolerates failures and continues to the simulator.

### Simulator didn’t start / no telemetry
- The script prints a **sanity check** before starting:
  - `EH name: ...` should not be `None`
  - `Conn present: True` should be **True**
- If `Simulator not found`, ensure you’re running from the repo root where `src/simulator/send_telemetry.py` exists.


---

## Cleaning up

```bash
az group delete -n rg-skyguard-<location>-<suffix> --yes --no-wait
```

This removes everything created by that run.


---

## Telemetry schema (for reference)

```json
{
  "droneId": "DR-001",
  "dockId": "DK-01",
  "ts": "2025-08-29T08:30:00Z",
  "lat": 12.34,
  "lon": 77.56,
  "alt": 120.5,
  "battery": 78,
  "status": "flying|docked|idle",
  "speed": 12.1
}
```
