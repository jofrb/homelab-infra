# Authenticates via CLOUDFLARE_API_TOKEN injected from group_vars/homelab/vault.yml.
provider "cloudflare" {}

data "cloudflare_zones" "main" {
  name = var.domain
}

locals {
  zone_id      = data.cloudflare_zones.main.result[0].id
  tunnel_cname = "${cloudflare_zero_trust_tunnel_cloudflared.homelab.id}.cfargotunnel.com"
}
