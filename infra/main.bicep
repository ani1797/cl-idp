// clidp (run): Canada Life Enterprise IDP, deployed as a deployment stack into rg-clidp-run.
// Everything shared (registry, Container Apps environment, Foundry hub with Content Understanding)
// comes from the platform and is passed in as parameters. Entra-only data planes, no keys.
//
//   web    Container App, external ingress (the only public endpoint), proxies /api-proxy/* to the API
//   api    Container App, internal ingress (FastAPI)
//   worker Container App, same image as the API, scales 0..3 on the 'jobs' storage queue (KEDA, managed identity)
//   seed   Container Apps Job (manual), one-time: trains the custom analyzers and seeds demo data
//   Storage (documents + jobs queue) and Cosmos DB for NoSQL (serverless) live in data.bicep.
targetScope = 'resourceGroup'

@description('App name, used in resource names.')
param appName string = 'clidp'

@description('Lifecycle class: run stays on, demo is kept until it expires, proof is a temporary working copy.')
@allowed(['run', 'demo', 'proof'])
param appClass string = 'run'

param location string = resourceGroup().location

@description('Owner (tag).')
param owner string

@description('run: next review date. demo/proof: expiry date. YYYY-MM-DD.')
param lifecycleDate string

@description('API/worker/seed image, for example myacr.azurecr.io/clidp-api:abc1234. Built by scripts/deploy.sh.')
param apiImage string

@description('Web image, for example myacr.azurecr.io/clidp-web:abc1234. Built by scripts/deploy.sh.')
param webImage string

@description('Shared container registry name (platform).')
param acrName string

@description('Resource group of the shared registry (platform).')
param acrResourceGroup string

@description('Resource ID of the shared Container Apps environment (platform).')
param containerAppEnvironmentId string

@description('Shared Foundry hub account name (platform).')
param hubAccountName string = 'aif-hub-eastus2-35a54'

@description('Resource group of the shared Foundry hub account.')
param hubResourceGroup string = 'rg-hub-eastus2'

@description('Content Understanding endpoint of the hub account.')
param cuEndpoint string = 'https://aif-hub-eastus2-35a54.services.ai.azure.com/'

@description('Model deployment on the hub used by Content Understanding analyzers.')
param cuModelDeployment string = 'gpt-4.1-mini'

@description('Prefix for custom analyzer IDs so they cannot collide with other apps on the shared CU account.')
param cuAnalyzerPrefix string = 'clidp_'

@secure()
@description('Signs session JWTs. Generated once by deploy.sh and reused; changing it logs everyone out.')
param jwtSecret string

@secure()
@description('Static bearer token for service access (seed job, scripts).')
param serviceApiToken string

@description('Demo login emails (seeded by the seed job).')
param demoItAdminEmail string
param demoReviewerEmail string
param demoEndUserEmail string

@secure()
param demoItAdminPassword string
@secure()
param demoReviewerPassword string
@secure()
param demoEndUserPassword string

@description('Monthly budget in USD for this resource group.')
param budgetAmount int = 40

param budgetContactEmail string

@description('First day of the month the budget starts.')
param budgetStartDate string = utcNow('yyyy-MM-01')

var lifecycleTagName = appClass == 'run' ? 'reviewOn' : 'expiresOn'
var tags = {
  app: appName
  class: appClass
  owner: owner
  managedBy: 'bicep'
  '${lifecycleTagName}': lifecycleDate
  // MCAP tenant automation otherwise switches public network access off on Storage and Cosmos DB,
  // which breaks this no-private-networking design (Entra RBAC is the access control).
  SecurityControl: 'Ignore'
}

// The environment's default domain is known up front, so the public and internal FQDNs can be
// computed without a circular reference between web and api.
var envIdParts = split(containerAppEnvironmentId, '/')
resource environment 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: envIdParts[8]
  scope: resourceGroup(envIdParts[2], envIdParts[4])
}
var webAppName = 'ca-${appName}-web'
var apiAppName = 'ca-${appName}-api'
var webUrl = 'https://${webAppName}.${environment.properties.defaultDomain}'
var apiUrl = 'https://${apiAppName}.internal.${environment.properties.defaultDomain}'

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${appName}-${appClass}'
  location: location
  tags: tags
}

module acrPull 'modules/acr-pull.bicep' = {
  name: 'acr-pull-${appName}-${appClass}'
  scope: resourceGroup(acrResourceGroup)
  params: {
    acrName: acrName
    principalId: identity.properties.principalId
  }
}

module hubRbac 'modules/hub-rbac.bicep' = {
  name: 'hub-rbac-${appName}-${appClass}'
  scope: resourceGroup(hubResourceGroup)
  params: {
    hubAccountName: hubAccountName
    principalId: identity.properties.principalId
  }
}

module data 'modules/data.bicep' = {
  name: 'data-${appName}-${appClass}'
  params: {
    appName: appName
    location: location
    tags: tags
    principalId: identity.properties.principalId
  }
}

var userIdentities = {
  type: 'UserAssigned'
  userAssignedIdentities: {
    '${identity.id}': {}
  }
}
var registries = [
  {
    server: '${acrName}.azurecr.io'
    identity: identity.id
  }
]
var appSecrets = [
  { name: 'jwt-secret', value: jwtSecret }
  { name: 'service-api-token', value: serviceApiToken }
]

// Environment shared by the API, the worker and the seed job (same image).
var backendEnv = [
  { name: 'APP_NAME', value: appName }
  { name: 'AZURE_CLIENT_ID', value: identity.properties.clientId }
  { name: 'DB_BACKEND', value: 'cosmos' }
  { name: 'COSMOS_ENDPOINT', value: data.outputs.cosmosEndpoint }
  { name: 'AZURE_STORAGE_ACCOUNT_NAME', value: data.outputs.storageAccountName }
  { name: 'BLOB_CONTAINER_NAME', value: 'documents' }
  { name: 'QUEUE_NAME', value: 'jobs' }
  { name: 'CU_ENDPOINT', value: cuEndpoint }
  { name: 'CU_MODEL_DEPLOYMENT', value: cuModelDeployment }
  { name: 'CU_ANALYZER_PREFIX', value: cuAnalyzerPrefix }
  { name: 'JUDGE_ENABLED', value: 'false' }
  { name: 'WEB_ORIGIN', value: webUrl }
  { name: 'JWT_SECRET', secretRef: 'jwt-secret' }
  { name: 'SERVICE_API_TOKEN', secretRef: 'service-api-token' }
]

resource api 'Microsoft.App/containerApps@2024-03-01' = {
  name: apiAppName
  location: location
  tags: tags
  identity: userIdentities
  properties: {
    managedEnvironmentId: containerAppEnvironmentId
    configuration: {
      ingress: {
        external: false
        targetPort: 8000
        transport: 'auto'
      }
      registries: registries
      secrets: appSecrets
    }
    template: {
      containers: [
        {
          name: 'api'
          image: apiImage
          resources: { cpu: json('0.5'), memory: '1Gi' }
          env: concat(backendEnv, [
            { name: 'SESSION_COOKIE_SECURE', value: 'true' }
            { name: 'SESSION_COOKIE_SAMESITE', value: 'lax' }
          ])
          probes: [
            {
              type: 'Readiness'
              httpGet: { path: '/healthz', port: 8000 }
              periodSeconds: 30
              failureThreshold: 3
            }
          ]
        }
      ]
      scale: { minReplicas: 1, maxReplicas: 2 }
    }
  }
  dependsOn: [acrPull, hubRbac]
}

resource worker 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'ca-${appName}-worker'
  location: location
  tags: tags
  identity: userIdentities
  properties: {
    managedEnvironmentId: containerAppEnvironmentId
    configuration: {
      registries: registries
      secrets: appSecrets
    }
    template: {
      // Time to finish the in-flight message after SIGTERM (scale-in); the queue visibility
      // timeout is 300s, so an interrupted message is redelivered and handled idempotently.
      terminationGracePeriodSeconds: 300
      containers: [
        {
          name: 'worker'
          image: apiImage
          command: ['python', '-m', 'app.worker.main']
          resources: { cpu: json('0.5'), memory: '1Gi' }
          env: backendEnv
        }
      ]
      scale: {
        minReplicas: 0
        maxReplicas: 3
        rules: [
          {
            name: 'jobs-queue'
            azureQueue: {
              accountName: data.outputs.storageAccountName
              queueName: 'jobs'
              queueLength: 1
              identity: identity.id
            }
          }
        ]
      }
    }
  }
  dependsOn: [acrPull, hubRbac]
}

resource web 'Microsoft.App/containerApps@2024-03-01' = {
  name: webAppName
  location: location
  tags: tags
  identity: userIdentities
  properties: {
    managedEnvironmentId: containerAppEnvironmentId
    configuration: {
      ingress: {
        external: true
        targetPort: 3000
        transport: 'auto'
      }
      registries: registries
    }
    template: {
      containers: [
        {
          name: 'web'
          image: webImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: [
            { name: 'APP_NAME', value: appName }
            { name: 'HOSTNAME', value: '0.0.0.0' }
            { name: 'PORT', value: '3000' }
            // Server-side target of the /api-proxy route handler (browser calls never use it).
            { name: 'API_BASE_URL', value: apiUrl }
          ]
        }
      ]
      scale: {
        // The main user path stays warm.
        minReplicas: 1
        maxReplicas: 2
      }
    }
  }
  dependsOn: [acrPull]
}

// One-time seed: trains the custom analyzers and creates demo users/processes/sample jobs.
// Manual trigger: scripts/deploy.sh starts it on first deploy (SEED=always to rerun).
resource seed 'Microsoft.App/jobs@2024-03-01' = {
  name: 'job-${appName}-seed'
  location: location
  tags: tags
  identity: userIdentities
  properties: {
    environmentId: containerAppEnvironmentId
    configuration: {
      triggerType: 'Manual'
      replicaTimeout: 3600
      replicaRetryLimit: 0
      manualTriggerConfig: { parallelism: 1, replicaCompletionCount: 1 }
      registries: registries
      secrets: concat(appSecrets, [
        { name: 'demo-it-admin-password', value: demoItAdminPassword }
        { name: 'demo-reviewer-password', value: demoReviewerPassword }
        { name: 'demo-end-user-password', value: demoEndUserPassword }
      ])
    }
    template: {
      containers: [
        {
          name: 'seed'
          image: apiImage
          command: ['sh', '-c', 'python scripts/train_custom_analyzers.py && python scripts/seed.py']
          resources: { cpu: json('0.5'), memory: '1Gi' }
          env: concat(backendEnv, [
            { name: 'CL_IDP_API_BASE_URL', value: apiUrl }
            { name: 'DEMO_IT_ADMIN_EMAIL', value: demoItAdminEmail }
            { name: 'DEMO_IT_ADMIN_PASSWORD', secretRef: 'demo-it-admin-password' }
            { name: 'DEMO_REVIEWER_EMAIL', value: demoReviewerEmail }
            { name: 'DEMO_REVIEWER_PASSWORD', secretRef: 'demo-reviewer-password' }
            { name: 'DEMO_END_USER_EMAIL', value: demoEndUserEmail }
            { name: 'DEMO_END_USER_PASSWORD', secretRef: 'demo-end-user-password' }
          ])
        }
      ]
    }
  }
  dependsOn: [acrPull, hubRbac]
}

resource budget 'Microsoft.Consumption/budgets@2023-05-01' = {
  name: 'budget-${appName}-${appClass}'
  properties: {
    category: 'Cost'
    amount: budgetAmount
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: budgetStartDate
    }
    notifications: {
      actual80: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        thresholdType: 'Actual'
        contactEmails: [budgetContactEmail]
      }
      forecast100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        thresholdType: 'Forecasted'
        contactEmails: [budgetContactEmail]
      }
    }
  }
}

output webUrl string = webUrl
output apiInternalUrl string = apiUrl
output identityPrincipalId string = identity.properties.principalId
output storageAccountName string = data.outputs.storageAccountName
output cosmosAccountName string = data.outputs.cosmosAccountName
output seedJobName string = seed.name
