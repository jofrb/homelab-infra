output "zone_id" {
  description = "Cloudflare Zone ID for the primary domain."
  value       = local.zone_id
}

output "tunnel_id" {
  description = "UUID of the remotely-managed homelab Cloudflare Tunnel."
  value       = cloudflare_zero_trust_tunnel_cloudflared.homelab.id
}

output "tunnel_cname" {
  description = "CNAME target for public hostnames routed through the tunnel."
  value       = local.tunnel_cname
}

output "public_hostnames" {
  description = "List of public hostnames currently routed through the Cloudflare Tunnel."
  value       = [for h in var.tunnel_public_hostnames : h.hostname]
}
