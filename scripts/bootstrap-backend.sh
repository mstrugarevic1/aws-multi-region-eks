#!/usr/bin/env bash

# Bootstrap the S3 backend shared by the infrastructure and edge Terraform roots.
# Usage: ./scripts/bootstrap-backend.sh BUCKET_NAME [AWS_REGION]
# AWS_REGION defaults to eu-north-1.
# Requires an authenticated AWS CLI identity with S3 permissions.

set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $0 BUCKET_NAME [AWS_REGION]" >&2
  exit 1
fi

bucket=$1
region=${2:-eu-north-1}

# Resolve the repository root so the output path is independent of the caller's directory.
repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Reuse an existing bucket; S3 requires a different creation request in us-east-1.
if ! aws s3api head-bucket --bucket "$bucket" 2>/dev/null; then
  if [[ $region == us-east-1 ]]; then
    aws s3api create-bucket --bucket "$bucket" --region "$region" >/dev/null
  else
    aws s3api create-bucket \
      --bucket "$bucket" \
      --region "$region" \
      --create-bucket-configuration "LocationConstraint=$region" >/dev/null
  fi
fi

# Protect Terraform state with versioning, encryption, and public-access blocking.
aws s3api put-bucket-versioning \
  --bucket "$bucket" \
  --versioning-configuration Status=Enabled

aws s3api put-bucket-encryption \
  --bucket "$bucket" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

aws s3api put-public-access-block \
  --bucket "$bucket" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

# Deny requests without TLS on the bucket and its objects.
aws s3api put-bucket-policy \
  --bucket "$bucket" \
  --policy "{
    \"Version\": \"2012-10-17\",
    \"Statement\": [{
      \"Sid\": \"DenyInsecureTransport\",
      \"Effect\": \"Deny\",
      \"Principal\": \"*\",
      \"Action\": \"s3:*\",
      \"Resource\": [\"arn:aws:s3:::$bucket\", \"arn:aws:s3:::$bucket/*\"],
      \"Condition\": {\"Bool\": {\"aws:SecureTransport\": \"false\"}}
    }]
  }"

# Delete old state versions 90 days after they are replaced.
aws s3api put-bucket-lifecycle-configuration \
  --bucket "$bucket" \
  --lifecycle-configuration \
  '{"Rules":[{"ID":"expire-noncurrent-versions","Status":"Enabled","Filter":{},"NoncurrentVersionExpiration":{"NoncurrentDays":90}}]}'

# Write the ignored backend configuration shared by both Terraform roots.
mkdir -p "$repo_dir/terraform/bootstrap"
printf 'bucket = "%s"\nregion = "%s"\n' "$bucket" "$region" > "$repo_dir/terraform/bootstrap/backend.hcl"

echo "Backend bucket ready: $bucket ($region)"
