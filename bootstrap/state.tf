
# Persistent Terraform state for the Lambda application
resource "aws_s3_bucket" "app_state" {
  bucket = "aiops-closed-loop-013228785520-use1-tfstate"

  lifecycle {
    prevent_destroy = true
  }
}

# Block all public access
resource "aws_s3_bucket_public_access_block" "app_state" {
  bucket = aws_s3_bucket.app_state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Preserve previous state versions
resource "aws_s3_bucket_versioning" "app_state" {
  bucket = aws_s3_bucket.app_state.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Encrypt state objects at rest
resource "aws_s3_bucket_server_side_encryption_configuration" "app_state" {
  bucket = aws_s3_bucket.app_state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
