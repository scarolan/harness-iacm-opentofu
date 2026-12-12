# Certified Enterprise Service Module (`encrypted-service`)

Reference OpenTofu/Terraform module representing shared organization building blocks (AWS KMS-backed
S3 storage, CloudWatch logging with observability metadata, and encrypted SSM runtime configuration).

## Publishing to Harness IaCM Private Module Registry

In production, platform teams host each certified module in its own Git repository with semantic
version tags (`v1.0.0`, `v1.1.0`) and register it in **Harness IaCM → Module Registry**. Workspaces
then consume it by registry source and version constraint:

```hcl
module "billing_service" {
  source  = "iacm-registry.harness.io/<org>/encrypted-service/aws"
  version = "~> 1.0"
  # ...
}
```
