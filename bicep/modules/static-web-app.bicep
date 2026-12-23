// modules/static-web-app.bicep — Free-plan Static Web App. The pipeline deploys built files
// with a deployment token it reads at run time; no repo link and no stored token.
//
// Optional custom domain (customDomain): a subdomain such as app.example.org, validated by CNAME.
// Before the deploy, a DNS CNAME record for it must already exist and point at this site's default
// hostname (the `hostname` output), DNS only: not proxied by a CDN in front, or validation fails and
// so does the deploy. An apex domain (example.org) needs TXT validation instead: see apexDomain below.
// Leave it empty and the module creates the site alone, as before.
//
// Optional apex domain (apexDomain): example.org, validated by TXT token. Azure issues the token only
// once the domain has been added, so a deploy can't validate a new apex by itself. Bind it once by hand,
// then let the module adopt it:
//   1. az staticwebapp hostname set -n <site> -g <rg> --hostname example.org --validation-method dns-txt-token --no-wait
//   2. az staticwebapp hostname show -n <site> -g <rg> --hostname example.org --query validationToken -o tsv
//      Put that value in a TXT record at _dnsauth.example.org, and keep the record: renewals use it.
//   3. Point the apex at the default hostname (ALIAS, ANAME or a flattened CNAME), DNS only.
//   4. Wait for `az staticwebapp hostname list` to show it Ready, then set apexDomain and deploy.
// With both inputs set (example.org and www.example.org), the site answers on both. Making one the default
// domain (the others then redirect to it) is a portal setting that ARM doesn't expose, and every deploy clears it:
// the domain's PUT carries only validationMethod. A caller that relies on it checks the flag after each deploy.
// Adopting a domain that's already Ready leaves it Ready, with the same certificate and creation time.
param name string
@description('Static Web Apps runs in a few regions only; eastus2 is one.')
param location string = 'eastus2'
@description('Optional subdomain to bind, validated by CNAME; its CNAME must already point at the default hostname, DNS only. Empty for none.')
param customDomain string = ''
@description('Optional apex domain (example.org) already bound by hand with TXT validation and Ready; see the header. Empty for none.')
param apexDomain string = ''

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

resource apex 'Microsoft.Web/staticSites/customDomains@2024-04-01' = if (!empty(apexDomain)) {
  parent: swa
  name: apexDomain
  properties: {
    validationMethod: 'dns-txt-token'
  }
  dependsOn: [ domain ]   // one domain operation on the site at a time
}

output name string = swa.name
output hostname string = swa.properties.defaultHostname
@description('The custom domain bound to the site, or empty when none is set.')
output customDomain string = customDomain
@description('The apex domain bound to the site, or empty when none is set.')
output apexDomain string = apexDomain
