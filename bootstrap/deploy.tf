
# Logs for the deployment CodeBuild project
resource "aws_cloudwatch_log_group" "deploy" {
  name              = "/aws/codebuild/aiops-aidev-deploy"
  retention_in_days = 7
}

# Dedicated deployment role
resource "aws_iam_role" "deploy" {
  name = "aiops-aidev-deploy-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Service = "codebuild.amazonaws.com"
      }
      Action = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = data.aws_caller_identity.current.account_id
        }
        ArnEquals = {
          "aws:SourceArn" = "arn:aws:codebuild:us-east-1:${data.aws_caller_identity.current.account_id}:project/aiops-aidev-deploy"
        }
      }
    }]
  })
}

# Permissions needed to deploy the Lambda application
resource "aws_iam_role_policy" "deploy" {
  name = "aiops-aidev-deploy-access"
  role = aws_iam_role.deploy.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ArtifactBucket"
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation", "s3:ListBucket"]
        Resource = aws_s3_bucket.artifacts.arn
      },
      {
        Sid      = "ReadReviewedArtifacts"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectVersion"]
        Resource = "${aws_s3_bucket.artifacts.arn}/*"
      },
      {
        Sid      = "StateBucket"
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation", "s3:ListBucket"]
        Resource = aws_s3_bucket.app_state.arn
      },
      {
        Sid      = "TerraformState"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = "${aws_s3_bucket.app_state.arn}/app/terraform.tfstate"
      },
      {
        Sid    = "TerraformStateLock"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:DeleteObject"
        ]
        Resource = "${aws_s3_bucket.app_state.arn}/app/terraform.tfstate.tflock"
      },
      {
        Sid    = "DeploymentBuildLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${aws_cloudwatch_log_group.deploy.arn}:*"
      },
      {
        Sid    = "ManageDemoLambda"
        Effect = "Allow"
        Action = [
          "lambda:CreateFunction",
          "lambda:GetFunction",
          "lambda:GetFunctionConfiguration",
          "lambda:UpdateFunctionCode",
          "lambda:UpdateFunctionConfiguration",
          "lambda:DeleteFunction",
          "lambda:ListVersionsByFunction",
          "lambda:ListTags",
          "lambda:TagResource",
          "lambda:UntagResource",
          "lambda:GetFunctionConcurrency",
          "lambda:PutFunctionConcurrency",
          "lambda:DeleteFunctionConcurrency",
          "lambda:GetFunctionCodeSigningConfig"
        ]
        Resource = "arn:aws:lambda:us-east-1:${data.aws_caller_identity.current.account_id}:function:aiops-closed-loop-demo"
      },
      {
        Sid    = "ManageDemoLambdaRole"
        Effect = "Allow"
        Action = [
          "iam:CreateRole",
          "iam:GetRole",
          "iam:DeleteRole",
          "iam:UpdateAssumeRolePolicy",
          "iam:PutRolePolicy",
          "iam:GetRolePolicy",
          "iam:DeleteRolePolicy",
          "iam:ListRolePolicies",
          "iam:ListAttachedRolePolicies",
          "iam:ListInstanceProfilesForRole",
          "iam:ListRoleTags",
          "iam:TagRole",
          "iam:UntagRole"
        ]
        Resource = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aiops-closed-loop-lambda-role"
      },
      {
        Sid      = "PassDemoLambdaRole"
        Effect   = "Allow"
        Action   = ["iam:PassRole"]
        Resource = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aiops-closed-loop-lambda-role"
        Condition = {
          StringEquals = {
            "iam:PassedToService" = "lambda.amazonaws.com"
          }
        }
      },
      {
        Sid      = "DescribeLogGroups"
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups"]
        Resource = "*"
      },
      {
        Sid    = "ManageDemoLambdaLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:DeleteLogGroup",
          "logs:PutRetentionPolicy",
          "logs:DescribeLogStreams",
          "logs:ListTagsForResource",
          "logs:TagResource",
          "logs:UntagResource"
        ]
        Resource = "arn:aws:logs:us-east-1:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/aiops-closed-loop-demo*"
      }
    ]
  })
}

# CodeBuild project for approved Terraform deployment
resource "aws_codebuild_project" "deploy" {
  name         = "aiops-aidev-deploy"
  service_role = aws_iam_role.deploy.arn

  build_timeout = 15

  artifacts {
    type = "CODEPIPELINE"
  }

  environment {
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "aws/codebuild/standard:7.0"
    type         = "LINUX_CONTAINER"
  }

  source {
    type = "CODEPIPELINE"

    buildspec = <<-YAML
      version: 0.2

      env:
        shell: bash

      phases:
        install:
          commands:
            - |
              set -euo pipefail
              curl -fsSL https://releases.hashicorp.com/terraform/1.17.3/terraform_1.17.3_linux_amd64.zip -o /tmp/terraform.zip
              curl -fsSL https://releases.hashicorp.com/terraform/1.17.3/terraform_1.17.3_SHA256SUMS -o /tmp/terraform_SHA256SUMS
              (
                cd /tmp
                grep 'terraform_1.17.3_linux_amd64.zip$' terraform_SHA256SUMS | sed 's/terraform_1.17.3_linux_amd64.zip/terraform.zip/' | sha256sum -c -
              )
              unzip -oq /tmp/terraform.zip -d /usr/local/bin
              terraform version

        build:
          commands:
            - |
              set -euo pipefail
              echo "Deploying human-approved Terraform"
              test -f app/main.tf
              test -f app/backend.tf
              terraform -chdir=app init -input=false -no-color
              terraform -chdir=app validate -no-color
              terraform -chdir=app plan -input=false -out=tfplan -no-color
              terraform -chdir=app apply -input=false -no-color tfplan
              echo "Approved Lambda deployment completed"
    YAML
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.deploy.name
      status     = "ENABLED"
    }
  }
}