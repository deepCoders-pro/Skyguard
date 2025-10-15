@description('Base project name used for resource naming')
param projectName string = 'skyguard'

@description('Deployment location short name, e.g., eastus')
param location string

@description('Email to receive alert notifications')
param emailForAlerts string

module eh './modules/eventhub.bicep' = {
  name: 'eventhubDeploy'
  params: {
    projectName: projectName
    location: location
  }
}

module adx './modules/adx.bicep' = {
  name: 'adxDeploy'
  params: {
    projectName: projectName
    location: location
  }
}

module alerts './modules/alert-rules.bicep' = {
  name: 'alertRulesDeploy'
  params: {
    projectName: projectName
    location: location
    emailForAlerts: emailForAlerts
    adxResourceId: adx.outputs.databaseId
    clusterUri: adx.outputs.clusterUri
    databaseName: adx.outputs.databaseName
  }
}

output eventHubConnection string = eh.outputs.connectionString
output eventHubName string = eh.outputs.eventHubName
output adxClusterUri string = adx.outputs.clusterUri
output adxDbName string = adx.outputs.databaseName
