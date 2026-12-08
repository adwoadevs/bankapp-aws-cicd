#!/usr/bin/env bash
# Creates the S3 bucket that stores Terraform state for this project.
#
# Terraform needs this bucket to exist before it can store state in it,
# so it is created once with the AWS CLI instead of with Terraform.
# The bucket is kept between sessions and is not removed by terraform destroy.
#
# Usage: ./scripts/create-state-bucket.sh <bucket-name>
# Bucket names must be unique across all of AWS.

set -euo pipefail

BUCKET="${1:?Usage: $0 <bucket-name>}"
REGION="eu-west-3"

echo "Creating bucket ${BUCKET} in ${REGION}"
aws s3api create-bucket \
  --bucket "${BUCKET}" \
  --region "${REGION}" \
  --create-bucket-configuration LocationConstraint="${REGION}"

echo "Enabling versioning so earlier copies of the state file are kept"
aws s3api put-bucket-versioning \
  --bucket "${BUCKET}" \
  --versioning-configuration Status=Enabled

echo "Checking versioning, encryption and public access settings"
aws s3api get-bucket-versioning --bucket "${BUCKET}"
aws s3api get-bucket-encryption --bucket "${BUCKET}"
aws s3api get-public-access-block --bucket "${BUCKET}"
