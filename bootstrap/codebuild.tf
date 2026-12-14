
# CloudWatch stores the output from our CodeBuild jobs.
resource "aws_cloudwatch_log_group" "build" {
  name              = "/aws/codebuild/aiops-aidev-source-check"
  retention_in_days = 3
}

# IAM identity that AWS CodeBuild can assume.
resource "aws_iam_role" "build" {
  name = "aiops-aidev-codebuild-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Service = "codebuild.amazonaws.com"
      }
      Action = "sts:AssumeRole"
    }]
  })
}

# Permissions required for source inspection and logging.
resource "aws_iam_role_policy" "build" {
  name = "aiops-aidev-build-access"
  role = aws_iam_role.build.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetBucketLocation",
          "s3:ListBucket"
        ]
        Resource = aws_s3_bucket.artifacts.arn
      },
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion",
          "s3:PutObject"
        ]
        Resource = "${aws_s3_bucket.artifacts.arn}/*"
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${aws_cloudwatch_log_group.build.arn}:*"
      },
      {
        Sid    = "InvokeGPTOSS"
        Effect = "Allow"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream"
        ]
        Resource = "arn:aws:bedrock:us-east-1::foundation-model/openai.gpt-oss-120b-1:0"
      }
    ]
  })
}

# Temporary Linux environment where commands execute.
resource "aws_codebuild_project" "source_check" {
  name          = "aiops-aidev-source-check"
  description   = "Verify CodeBuild can inspect GitHub source"
  service_role  = aws_iam_role.build.arn
  build_timeout = 5

  source {
    type      = "CODEPIPELINE"
    buildspec = "buildspec.yml"
  }

  artifacts {
    type = "CODEPIPELINE"
  }

  environment {
    compute_type                = "BUILD_GENERAL1_SMALL"
    image                       = "aws/codebuild/standard:7.0"
    type                        = "LINUX_CONTAINER"
    image_pull_credentials_type = "CODEBUILD"
    privileged_mode             = false
  }

  logs_config {
    cloudwatch_logs {
      status     = "ENABLED"
      group_name = aws_cloudwatch_log_group.build.name
    }
  }

  depends_on = [aws_iam_role_policy.build]
}
