variable "state_encryption_passphrase" {
  description = "Passphrase for OpenTofu client-side AES-GCM state encryption (loaded from vault.yml)."
  type        = string
  sensitive   = true
}

variable "cloudflare_account_id" {
  description = "Cloudflare Account ID (loaded from vault.yml)."
  type        = string
  sensitive   = true
}

variable "domain" {
  description = "Primary Cloudflare DNS zone."
  type        = string
  default     = "froeb.se"
}

variable "homeserver_lan_ip" {
  description = "LAN IP of homeserver for the DNS-only wildcard record (matches AdGuard rewrite)."
  type        = string
  default     = "192.168.88.6"
}

variable "traefik_tunnel_origin" {
  description = "Loopback Traefik entrypoint that cloudflared forwards matched public hostnames to."
  type        = string
  default     = "https://127.0.0.1:8443"
}

variable "tunnel_name" {
  description = "Name of the remotely-managed Cloudflare Tunnel."
  type        = string
  default     = "homelab"
}

variable "tunnel_public_hostnames" {
  description = "Public hostnames exposed through the Cloudflare Tunnel. Each entry creates both a tunnel ingress rule and a proxied CNAME record."
  type = list(object({
    hostname           = string
    service            = optional(string)
    origin_server_name = optional(string)
  }))
  default = [
    {
      hostname = "foto.froeb.se"
    }
  ]
}

variable "foto_allowed_countries" {
  description = "ISO 3166-1 alpha-2 country codes allowed to access foto.<domain> through the Cloudflare WAF."
  type        = list(string)
  default     = ["SE"]
}
