# Databricks/Microsoft Fabric style PySpark notebook (adapt to your Fabric workspace)

# %%
# pip install azure-kusto-data azure-kusto-ingest pandas pyarrow

from azure.kusto.data import KustoClient, KustoConnectionStringBuilder
import pandas as pd

CLUSTER = "<https://adx-...>.kusto.windows.net"
DB = "skyguarddb"

kcsb = KustoConnectionStringBuilder.with_az_cli_authentication(CLUSTER)
client = KustoClient(kcsb)

query = "LastKnown | project droneId, timestamp, lat, lon, alt, battery, status, speed"
df = client.execute(DB, query).primary_results[0].to_dataframe()

# Save to Lakehouse (replace with Fabric Lakehouse path/mount)
df.to_parquet('/lakehouse/default/Files/skyguard/lastknown.parquet', index=False)
print("Exported", len(df), "rows to Lakehouse")
