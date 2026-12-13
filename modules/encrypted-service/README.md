# Certified Enterprise Service Module (`encrypted-service`)

Reference OpenTofu/Terraform module representing shared organization building blocks (AWS KMS-backed
S3 storage, CloudWatch logging with observability metadata, and encrypted SSM runtime configuration).

## Publishing to Harness IaCM Private Module Registry

In production, platform teams host each certified module in its own Git repository with semantic
version tags (`v1.0.0`, `v1.1.0`) and register it in **Harness IaCM → Module Registry**. Workspaces
then consume it by registry source and version constraint. Copy the exact `source` string from the
module's page in the Module Registry (the host and path are specific to your Harness account):

```hcl
module "billing_service" {
  source  = "<copy from the module's registry page>"
  version = "~> 1.0"
  # ...
}
```

This demo references the module by local path (`../../modules/encrypted-service`) and `setup.sh`
does not register it; register it yourself to show the registry.
