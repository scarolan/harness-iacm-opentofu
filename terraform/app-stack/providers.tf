provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge(
      {
        Project     = "harness-iacm-opentofu"
        ManagedBy   = "OpenTofu"
        Environment = var.environment
        CostCenter  = var.cost_center
      },
      var.owner != "" ? { Owner = var.owner } : {}
    )
  }

  # Ignore AWS-injected IAM role creator tags so subsequent plans stay zero-diff.
  ignore_tags {
    keys = ["CreatorId"]
  }
}
