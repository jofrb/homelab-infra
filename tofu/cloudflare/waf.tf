# Cloudflare WAF rules for public services on froeb.se (Free plan).
#
# Defense-in-depth only: geo-blocking stops automated foreign scanners/bots at
# Cloudflare's edge before traffic reaches the tunnel, and login rate-limiting
# slows credential brute-force even from an in-country IP/VPN. Strong unique
# passwords in Immich remain the primary access control.

locals {
  foto_hostname = "foto.${var.domain}"
  foto_countries_expr = join(
    " ",
    [for code in var.foto_allowed_countries : format("\"%s\"", code)]
  )
}

# Custom WAF firewall rules (zone entrypoint ruleset).
resource "cloudflare_ruleset" "waf_custom" {
  zone_id     = local.zone_id
  name        = "default"
  description = "Custom WAF rules for public homelab services"
  kind        = "zone"
  phase       = "http_request_firewall_custom"

  rules = [
    {
      ref         = "foto_geo_allowlist"
      description = "Block access to foto.${var.domain} from outside allowed countries"
      expression  = format("(http.host eq \"%s\" and not ip.src.country in {%s})", local.foto_hostname, local.foto_countries_expr)
      action      = "block"
      enabled     = true
    }
  ]
}

# Login endpoint rate limiting (Cloudflare Free plan: 1 rule, fixed 10s period
# and 10s mitigation timeout, ip.src characteristic).
resource "cloudflare_ruleset" "waf_ratelimit" {
  zone_id     = local.zone_id
  name        = "default"
  description = "Rate limiting for public homelab auth endpoints"
  kind        = "zone"
  phase       = "http_ratelimit"

  rules = [
    {
      ref         = "foto_auth_login_ratelimit"
      description = "Rate limit Immich login attempts on foto.${var.domain}"
      expression  = format("(http.host eq \"%s\" and http.request.uri.path eq \"/api/auth/login\")", local.foto_hostname)
      action      = "block"
      enabled     = true

      ratelimit = {
        characteristics     = ["cf.colo.id", "ip.src"]
        period              = 10
        requests_per_period = 10
        mitigation_timeout  = 10
      }
    }
  ]
}
