// Lets the app's managed identity call the shared Foundry hub account (Content Understanding + models).
// Deployed into the hub's resource group; the deployment stack removes the assignments on destroy.
param hubAccountName string
param principalId string

resource hub 'Microsoft.CognitiveServices/accounts@2024-10-01' existing = {
  name: hubAccountName
}

// Role definitions differ per tenant GUID history, so these are the built-in GUIDs verified with
// `az role definition list --name "<name>"`.
var roles = {
  cognitiveServicesUser: 'a97b65f3-24c7-4388-baec-2e87135dc908'
  cognitiveServicesContributor: '25fbc0a9-bd7c-42a3-aa1a-3b75d497ee68'
}

resource user 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: hub
  name: guid(hub.id, principalId, roles.cognitiveServicesUser)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.cognitiveServicesUser)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}

// Needed to create/replace custom analyzers (seed job and the API's process provisioning).
resource contributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: hub
  name: guid(hub.id, principalId, roles.cognitiveServicesContributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.cognitiveServicesContributor)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}
