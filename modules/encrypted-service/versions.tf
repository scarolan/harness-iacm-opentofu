terraform {
  required_version = ">= 1.8.0"

  required_providers {
    # OpenTofu resolves "hashicorp/aws" automatically from registry.opentofu.org —
    # no HCL rewrites required when migrating from HCP Terraform (TFC).
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.75.0"
    }
  }
}
