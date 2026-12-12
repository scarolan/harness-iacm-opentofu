provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge(
      {
        Project     = "harness-iacm-opentofu"
        ManagedBy   = "OpenTofu"
        StateMode   = "S3-KMS-ClientEncrypted"
        Environment = var.environment
        CostCenter  = var.cost_center
      },
      var.owner != "" ? { Owner = var.owner } : {}
    )
  }

  ignore_tags {
    keys = ["CreatorId"]
  }
}
