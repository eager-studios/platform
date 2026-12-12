// modules/static-web-app.bicep — Free-plan Static Web App. The pipeline deploys built files
// with a deployment token it reads at run time; no repo link and no stored token.
//
// Optional custom domain (customDomain): a subdomain such as app.example.org, validated by CNAME.
// Before the deploy, a DNS CNAME record for it must already exist and point at this site's default
// hostname (the `hostname` output), DNS only: not proxied by a CDN in front, or validation fails and
// so does the deploy. An apex domain (example.org) needs TXT validation instead and isn't covered.
// Leave it empty and the module creates the site alone, as before.
param name string
@description('Static Web Apps runs in a few regions only; eastus2 is one.')
param location string = 'eastus2'
@description('Optional subdomain to bind, validated by CNAME; its CNAME must already point at the default hostname, DNS only. Empty for none.')
param customDomain string = ''

resource swa 'Microsoft.Web/staticSites@2024-04-01' = {
  name: name
  location: location
  sku: { name: 'Free', tier: 'Free' }
  properties: {}
}

resource domain 'Microsoft.Web/staticSites/customDomains@2024-04-01' = if (!empty(customDomain)) {
  parent: swa
  name: customDomain
  properties: {
    validationMethod: 'cname-delegation'
  }
}

output name string = swa.name
output hostname string = swa.properties.defaultHostname
@description('The custom domain bound to the site, or empty when none is set.')
output customDomain string = customDomain
