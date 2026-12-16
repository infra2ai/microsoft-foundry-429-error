// The lab of the video "Azure OpenAI 429 Errors": a Foundry resource, a project, and one small chat deployment.
// The deployment gets almost no quota (capacity 1 = 1K tokens a minute) so that a short burst of requests is throttled: change `capacity` and deploy again to see the limit move.

@description('Region of the Foundry resource. A Global Standard deployment is served from any region, but the resource itself lives here.')
param location string = resourceGroup().location

@description('Starts the name of the Foundry resource. A short unique suffix is added: the name is also the first part of its endpoint address.')
@minLength(2)
@maxLength(12)
param prefix string = 'i2a429'

@description('The exact name of the Foundry resource (2 to 64 letters, digits and hyphens, unique in Azure: it is the first part of the endpoint address). Leave empty to build one from the prefix and the resource group.')
param accountName string = ''

@description('The model to deploy. Pick one that your subscription has quota for in this region (az cognitiveservices usage list).')
param modelName string = 'gpt-5.4-mini'

@description('The version of the model.')
param modelVersion string = '2026-03-17'

@description('The name of the deployment: the name your code puts in the "model" field of a request.')
param deploymentName string = 'chat-small'

@description('Capacity of the deployment, in units of quota. For chat models one unit is 1,000 tokens a minute (and a number of requests a minute that depends on the model).')
@minValue(1)
param capacity int = 1

@description('Object ID of the user (or group, or service principal) that gets the Foundry User role on the resource: it lets that identity call the models with an Entra token, with no key. Leave empty to skip.')
param principalId string = ''

@description('What kind of identity principalId is.')
@allowed(['User', 'Group', 'ServicePrincipal'])
param principalType string = 'User'

var resourceName = empty(accountName) ? '${prefix}${uniqueString(resourceGroup().id)}' : accountName
// Foundry User: reader access to Foundry resources and projects, and the data actions to call the models.
var foundryUserRoleId = '53ca6127-db72-4b80-b1b0-d745d6d5456d'

resource account 'Microsoft.CognitiveServices/accounts@2026-09-01' = {
  name: resourceName
  location: location
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: { type: 'SystemAssigned' }
  properties: {
    customSubDomainName: resourceName
    allowProjectManagement: true
    publicNetworkAccess: 'Enabled'
    disableLocalAuth: true
  }
}

resource project 'Microsoft.CognitiveServices/accounts/projects@2026-09-01' = {
  parent: account
  name: 'lab-429'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    displayName: 'lab-429'
    description: 'Throttling lab'
  }
}

resource chat 'Microsoft.CognitiveServices/accounts/deployments@2026-09-01' = {
  parent: account
  name: deploymentName
  sku: {
    name: 'GlobalStandard'
    capacity: capacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: modelName
      version: modelVersion
    }
  }
  dependsOn: [project]
}

resource user 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(principalId)) {
  scope: account
  name: guid(account.id, principalId, foundryUserRoleId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', foundryUserRoleId)
    principalId: principalId
    principalType: principalType
  }
}

output accountName string = account.name
output endpoint string = 'https://${account.name}.openai.azure.com'
output projectName string = project.name
output deployment string = chat.name
