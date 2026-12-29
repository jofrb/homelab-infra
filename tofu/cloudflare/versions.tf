terraform {
  required_version = ">= 1.13.0"

  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.30"
    }
  }

  # Remote state stored in a private Backblaze B2 S3-compatible bucket.
  # Credentials are injected at runtime from ansible-vault (AWS_ACCESS_KEY_ID /
  # AWS_SECRET_ACCESS_KEY). B2 does not implement S3 If-None-Match conditional
  # writes required by use_lockfile; GitOps runs on homeserver are serialized
  # via flock (/run/ansible-gitops.lock).
  backend "s3" {
    bucket = "strutserver-tofu-state"
    key    = "cloudflare/terraform.tfstate"
    region = "eu-central-003"

    endpoints = {
      s3 = "https://s3.eu-central-003.backblazeb2.com"
    }

    skip_credentials_validation = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_s3_checksum            = true
    use_path_style              = true
  }

  # Client-side AES-GCM encryption for remote state and plan files so B2 never
  # sees plaintext state even if bucket credentials are compromised.
  encryption {
    key_provider "pbkdf2" "state" {
      passphrase = var.state_encryption_passphrase
    }

    method "aes_gcm" "state" {
      keys = key_provider.pbkdf2.state
    }

    state {
      method   = method.aes_gcm.state
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}
