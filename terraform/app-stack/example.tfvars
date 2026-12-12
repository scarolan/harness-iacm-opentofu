# Example tfvars — in Harness IaCM, variables can live in a separate Git repo from module HCL
# or be inherited centrally from IaCM Variable Sets.
aws_region            = "us-east-1"
name_prefix           = "tofu-demo"
environment           = "dev"
cost_center           = "CC-1042"
dynamodb_billing_mode = "PAY_PER_REQUEST"
lambda_memory_mb      = 256
release_label         = "2026.12.1"
