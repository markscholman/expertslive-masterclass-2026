@description('Use a dedicated rehearsal group. This billable Azure Managed Redis instance is deleted with the group.')
param location string = resourceGroup().location
param redisName string = 'cache-${uniqueString(resourceGroup().id)}'

param apimName string = 'apim-ai-gw-${uniqueString(resourceGroup().id)}'
param primaryName string = 'oai-primary-${uniqueString(resourceGroup().id)}'

resource redis 'Microsoft.Cache/redisEnterprise@2025-07-01' = {
  name: redisName
  location: location
  sku: {
    name: 'Balanced_B1'
  }
  properties: {
    minimumTlsVersion: '1.2'
    highAvailability: 'Disabled'
    publicNetworkAccess: 'Enabled'
  }
}

resource database 'Microsoft.Cache/redisEnterprise/databases@2025-07-01' = {
  parent: redis
  name: 'default'
  properties: {
    clientProtocol: 'Encrypted'
    accessKeysAuthentication: 'Enabled'
    clusteringPolicy: 'EnterpriseCluster'
    evictionPolicy: 'NoEviction'
    modules: [
      { name: 'RediSearch' }
    ]
  }
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = { name: apimName }
resource primary 'Microsoft.CognitiveServices/accounts@2024-10-01' existing = { name: primaryName }
resource embeddings 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: primary
  name: 'text-embedding-3-small'
  sku: {
    name: 'GlobalStandard'
    capacity: 10
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: 'text-embedding-3-small'
      version: '1'
    }
  }
}

resource backend 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'openai-embeddings'
  properties: {
    protocol: 'http'
    url: 'https://${primary.name}.openai.azure.com/openai/deployments/${embeddings.name}/embeddings'
  }
}

resource externalCache 'Microsoft.ApiManagement/service/caches@2024-05-01' = {
  parent: apim
  name: 'default'
  properties: {
    useFromLocation: 'default'
    resourceId: uri(environment().resourceManager, redis.id)
    connectionString: '${redis.properties.hostName}:${database.properties.port},password=${database.listKeys().primaryKey},ssl=True,abortConnect=False'
  }
}
