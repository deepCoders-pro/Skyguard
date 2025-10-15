param projectName string
param location string

var nsName = 'ehns-${projectName}'
var ehName = 'eh-${projectName}'

resource ns 'Microsoft.EventHub/namespaces@2022-10-01-preview' = {
  name: nsName
  location: location
  sku: {
    name: 'Standard'
    tier: 'Standard'
    capacity: 1
  }
  properties: {
    isAutoInflateEnabled: true
    maximumThroughputUnits: 4
  }
}

resource hub 'Microsoft.EventHub/namespaces/eventhubs@2022-10-01-preview' = {
  name: '${ns.name}/${ehName}'
  properties: {
    partitionCount: 4
    messageRetentionInDays: 1
  }
}

resource sendKey 'Microsoft.EventHub/namespaces/authorizationRules@2022-10-01-preview' = {
  name: '${ns.name}/Send'
  properties: {
    rights: [
      'Send'
    ]
  }
}

output eventHubId string = hub.id
output eventHubName string = ehName
output connectionString string = listKeys(sendKey.id, sendKey.apiVersion).primaryConnectionString
