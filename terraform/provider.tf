terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Terraform state is stored in S3. The bucket was created by
  # scripts/create-state-bucket.sh before running Terraform.
  backend "s3" {
    bucket       = "bankapp-tfstate-adwoa-25273"
    key          = "bankapp/terraform.tfstate"
    region       = "eu-west-3"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = "eu-west-3"

  # These tags are added to every resource Terraform creates,
  # so project resources are easy to find and to track in billing.
  default_tags {
    tags = {
      Project   = "bankapp"
      ManagedBy = "terraform"
    }
  }
}