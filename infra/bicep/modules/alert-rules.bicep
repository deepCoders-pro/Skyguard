param projectName string
param location string
param emailForAlerts string
param adxResourceId string        // use the ADX database resourceId as scope
param clusterUri string
param databaseName string

// Action group
resource ag 'Microsoft.Insights/actionGroups@2023-10-01-preview' = {
  name: 'ag-${projectName}'
  location: location
  properties: {
    groupShortName: 'skyguard'
    emailReceivers: [
      {
        name: 'owner'
        emailAddress: emailForAlerts
        useCommonAlertSchema: true
      }
    ]
  }
}

// Low Battery alert (Scheduled Query Rule v2)
resource lowBattery 'Microsoft.Insights/scheduledQueryRules@2022-09-01-preview' = {
  name: 'alert-lowbattery-${projectName}'
  location: location
  properties: {
    displayName: 'SkyGuard Low Battery'
    description: 'Battery < 20% while flying'
    severity: 2
    evaluationFrequency: 'PT5M'
    windowSize: 'PT5M'
    scopes: [
      adxResourceId
    ]
    criteria: {
      allOf: [
        {
          query: '''
set query_datascope=database("${databaseName}");
DroneTelemetry
| where status == "flying" and battery < 20
| summarize c = count() by bin(timestamp, 5m)
'''
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          dimensions: []
        }
      ]
    }
    actions: {
      actionGroups: [
        {
          actionGroupId: ag.id
        }
      ]
    }
    autoMitigate: true
    enabled: true
  }
}