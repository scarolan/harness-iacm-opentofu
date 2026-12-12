terraform {
  required_version = ">= 1.8.0"

  # No `backend` block is committed here:
  #   1. Removing TFC's `cloud {}` block lets Harness IaCM manage AES-256 encrypted state,
  #      automatic state locking, version history, and visual diffs out of the box.
  #   2. Existing TFC state imports cleanly via `scripts/migrate-tfc-state.sh`
  #      (`terraform state pull` -> Harness state endpoint -> 0-diff OpenTofu plan).

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.75.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }
}
