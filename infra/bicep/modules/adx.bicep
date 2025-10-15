// infra/bicep/modules/adx.bicep  (CLUSTER ONLY)
param projectName string
param location string

var clusterName = 'adx-${projectName}'

resource cluster 'Microsoft.Kusto/clusters@2023-08-15' = {
  name: clusterName
  location: location
  sku: {
    name: 'Dev(No SLA)_Standard_E2a_v4'
    capacity: 1
    tier: 'Basic'
  }
  properties: {
    enableDiskEncryption: true
  }
}

output clusterUri string = 'https://${cluster.name}.${location}.kusto.windows.net'
output databaseName string = '${projectName}db' // just to keep other modules happy
output databaseId string = ''
