terraform {
  required_version = ">= 1.8.0"

  required_providers {
    # OpenTofu keeps the "hashicorp/aws" address: no HCL rewrites when migrating from HCP
    # Terraform (TFC). Where the binary comes from (public registry or an approved mirror in
    # the runner image) is set by the runner's CLI config, not by this file.
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.75.0"
    }
  }
}
