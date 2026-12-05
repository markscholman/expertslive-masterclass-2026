param accountName string
param projectName string
param projectPrincipalId string
param cosmosName string

resource account 'Microsoft.CognitiveServices/accounts@2026-03-01' existing = { name: accountName }
resource project 'Microsoft.CognitiveServices/accounts/projects@2026-03-01' existing = {
  parent: account
  name: projectName
}

// Network injection creates the account capability host. Configure its project after the PEs and roles exist.
resource host 'Microsoft.CognitiveServices/accounts/projects/capabilityHosts@2025-04-01-preview' = {
  parent: project
  name: '${projectName}-caphost'
  properties: {
    #disable-next-line BCP037
    capabilityHostKind: 'Agents'
    storageConnections: [ 'byo-storage' ]
    threadStorageConnections: [ 'byo-cosmos' ]
    vectorStoreConnections: [ 'byo-search' ]
  }
}

resource cosmos 'Microsoft.DocumentDB/databaseAccounts@2024-11-15' existing = { name: cosmosName }
resource threadDataAccess 'Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments@2024-11-15' = {
  parent: cosmos
  name: guid(cosmos.id, project.id, 'agent-thread-data')
  properties: {
    principalId: projectPrincipalId
    roleDefinitionId: '${cosmos.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002'
    scope: '${cosmos.id}/dbs/enterprise_memory'
  }
  dependsOn: [ host ]
}
