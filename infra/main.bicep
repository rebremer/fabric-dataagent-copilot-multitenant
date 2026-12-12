targetScope = 'resourceGroup'

@description('Globally unique APIM name.')
param apimName string = 'apim-dataagent-${uniqueString(resourceGroup().id)}'
param location string = resourceGroup().location
param publisherEmail string
param publisherName string = 'Data Agent Gateway'

@description('The policy uses expressions that need a tier with a dedicated gateway.')
@allowed(['Developer', 'BasicV2', 'StandardV2'])
param skuName string = 'BasicV2'

@description('Client ID of the multi-tenant gateway app registration (sign-in client and audience of the tokens APIM validates).')
param gatewayAppId string

@description('Data agents behind the gateway. Each entry: name (lowercase letters, digits, hyphens), workspaceId, dataAgentId.')
param agents array

@description('Tenants that may call the gateway. Each entry: tenantId, agents (list of agent names, or ["*"] for all).')
param tenants array

var methods = ['POST', 'GET', 'DELETE']

// The lists live in APIM named values, which are limited to 4,096 characters each.
// Beyond roughly 40 agents or a few tenants with long agent lists, move them to a data store (see README).
var agentsValue = toLower(join(map(agents, a => '${a.name}=${a.workspaceId}/${a.dataAgentId}'), ';'))
var entitlementsValue = toLower(join(map(tenants, t => '${t.tenantId}:${join(t.agents, ',')}'), ';'))

// The identity APIM uses to call Fabric. Add it as Contributor to every agent workspace.
resource mi 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: '${apimName}-mi'
  location: location
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' = {
  name: apimName
  location: location
  sku: {
    name: skuName
    capacity: 1
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${mi.id}': {}
    }
  }
  properties: {
    publisherEmail: publisherEmail
    publisherName: publisherName
  }
}

resource nvGatewayApp 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = {
  parent: apim
  name: 'gateway-app-id'
  properties: {
    displayName: 'gateway-app-id'
    value: gatewayAppId
  }
}

resource nvManagedIdentity 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = {
  parent: apim
  name: 'managed-identity-client-id'
  properties: {
    displayName: 'managed-identity-client-id'
    value: mi.properties.clientId
  }
}

resource nvAgents 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = {
  parent: apim
  name: 'agents'
  properties: {
    displayName: 'agents'
    value: empty(agentsValue) ? '-' : agentsValue
  }
}

resource nvEntitlements 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = {
  parent: apim
  name: 'entitlements'
  properties: {
    displayName: 'entitlements'
    value: empty(entitlementsValue) ? '-' : entitlementsValue
  }
}

resource api 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: 'dataagent-mcp'
  properties: {
    displayName: 'Fabric Data Agent MCP'
    path: 'dataagent'
    protocols: ['https']
    serviceUrl: 'https://api.fabric.microsoft.com'
    subscriptionRequired: false
  }
}

// One set of operations for all agents and tenants: /dataagent/{agent}
resource ops 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = [for m in methods: {
  parent: api
  name: 'mcp-${toLower(m)}'
  properties: {
    displayName: 'MCP ${m}'
    method: m
    urlTemplate: '/{agent}'
    templateParameters: [
      {
        name: 'agent'
        required: true
        type: 'string'
      }
    ]
  }
}]

resource policy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: api
  name: 'policy'
  dependsOn: [nvGatewayApp, nvManagedIdentity, nvAgents, nvEntitlements, ops]
  properties: {
    format: 'rawxml'
    value: loadTextContent('policy.xml')
  }
}

output apimName string = apim.name
output gatewayUrl string = apim.properties.gatewayUrl
output mcpBaseUrl string = '${apim.properties.gatewayUrl}/dataagent'
output managedIdentityName string = mi.name
output managedIdentityPrincipalId string = mi.properties.principalId
