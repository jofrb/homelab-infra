# Remotely-managed Cloudflare Tunnel (config_src = "cloudflare").
# The host-side cloudflared Quadlet (playbooks/cloudflared.yml) connects using
# the tunnel token in vault.yml; destroying/recreating this tunnel would break
# that token, so prevent_destroy is enabled and tunnel_secret is ignored.
resource "cloudflare_zero_trust_tunnel_cloudflared" "homelab" {
  account_id = var.cloudflare_account_id
  name       = var.tunnel_name
  config_src = "cloudflare"

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [tunnel_secret]
  }
}

# Declarative tunnel ingress rules. Matched public hostnames forward over
# loopback to Traefik's dedicated `tunnel` entrypoint (127.0.0.1:8443) with
# SNI set to the requested hostname so Traefik serves the wildcard TLS cert.
# Everything else hits the required catch-all 404 rule.
resource "cloudflare_zero_trust_tunnel_cloudflared_config" "homelab" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.homelab.id

  config = {
    ingress = concat(
      [
        for h in var.tunnel_public_hostnames : {
          hostname = h.hostname
          service  = coalesce(h.service, var.traefik_tunnel_origin)
          origin_request = {
            origin_server_name = coalesce(h.origin_server_name, h.hostname)
          }
        }
      ],
      [
        {
          service = "http_status:404"
        }
      ]
    )
  }
}
