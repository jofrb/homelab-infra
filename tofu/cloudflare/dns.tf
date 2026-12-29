# ---------------------------------------------------------------------------
# Homelab & Tunnel DNS records
# ---------------------------------------------------------------------------

# Public wildcard matching AdGuard's LAN rewrite (*.froeb.se -> homeserver LAN IP).
# DNS-only (unproxied) because Cloudflare cannot proxy to an RFC1918 address;
# ensures clients falling back to router DNS resolve *.froeb.se consistently.
resource "cloudflare_dns_record" "wildcard" {
  zone_id = local.zone_id
  name    = "*.${var.domain}"
  type    = "A"
  content = var.homeserver_lan_ip
  ttl     = 1
  proxied = false
}

# Proxied CNAME records for public hostnames exposed through the Cloudflare Tunnel.
# On LAN and WireGuard, AdGuard's *.froeb.se rewrite keeps traffic local to Traefik;
# external clients resolve these CNAMEs through Cloudflare's edge and into the tunnel.
resource "cloudflare_dns_record" "tunnel_cname" {
  for_each = { for h in var.tunnel_public_hostnames : h.hostname => h }

  zone_id = local.zone_id
  name    = each.value.hostname
  type    = "CNAME"
  content = local.tunnel_cname
  ttl     = 1
  proxied = true
}

# ---------------------------------------------------------------------------
# iCloud Custom Email Domain & DMARC records for froeb.se
# ---------------------------------------------------------------------------

resource "cloudflare_dns_record" "icloud_mx_1" {
  zone_id  = local.zone_id
  name     = var.domain
  type     = "MX"
  content  = "mx01.mail.icloud.com"
  priority = 10
  ttl      = 3600
  proxied  = false
}

resource "cloudflare_dns_record" "icloud_mx_2" {
  zone_id  = local.zone_id
  name     = var.domain
  type     = "MX"
  content  = "mx02.mail.icloud.com"
  priority = 10
  ttl      = 3600
  proxied  = false
}

resource "cloudflare_dns_record" "icloud_dkim" {
  zone_id = local.zone_id
  name    = "sig1._domainkey.${var.domain}"
  type    = "CNAME"
  content = "sig1.dkim.${var.domain}.at.icloudmailadmin.com"
  ttl     = 3600
  proxied = false
}

resource "cloudflare_dns_record" "icloud_spf" {
  zone_id = local.zone_id
  name    = var.domain
  type    = "TXT"
  content = "\"v=spf1 include:icloud.com ~all\""
  ttl     = 3600
  proxied = false
}

resource "cloudflare_dns_record" "apple_domain_verification" {
  zone_id = local.zone_id
  name    = var.domain
  type    = "TXT"
  content = "\"apple-domain=1wG05dqxHadjY5uQ\""
  ttl     = 3600
  proxied = false
}

resource "cloudflare_dns_record" "dmarc" {
  zone_id = local.zone_id
  name    = "_dmarc.${var.domain}"
  type    = "TXT"
  content = "\"v=DMARC1; p=none; rua=mailto:3b55a8d3a683409eb4de737fedad90c7@dmarc-reports.cloudflare.net\""
  ttl     = 1
  proxied = false
}
