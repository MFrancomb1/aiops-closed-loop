# AIOps remediation: secure main -> prepare AI recommendation -> human approval -> deploy.
# Apply this file from the ORIGINAL bootstrap working directory that owns its local state,
# not from the separate aiops-main Git worktree.

locals {
  remediation_artifacts_bucket = "aiops-closed-loop-013228785520-use1-artifacts"
  remediation_connection_arn   = "arn:aws:codeconnections:us-east-1:013228785520:connection/2d419607-9cad-4bd1-9cac-cd32c53512b2"
  remediation_repository       = "MFrancomb1/aiops-closed-loop"
  remediation_existing_deploy  = "aiops-aidev-deploy"
  remediation_region           = "us-east-1"
  remediation_account          = "013228785520"
}

# PREPARATION PROJECT: read S3 incident reports and publish reviewed source.
# It has no Lambda, Terraform state, IAM write, or deployment permissions.
resource "aws_cloudwatch_log_group" "aiops_remediation_prepare" {
  name              = "/aws/codebuild/aiops-remediation-prepare"
  retention_in_days = 7
}

resource "aws_iam_role" "aiops_remediation_prepare" {
  name = "aiops-remediation-prepare-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "aiops_remediation_prepare" {
  name = "aiops-remediation-prepare-policy"
  role = aws_iam_role.aiops_remediation_prepare.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectVersion"]
        Resource = "arn:aws:s3:::${local.remediation_artifacts_bucket}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "arn:aws:s3:::${local.remediation_artifacts_bucket}/aiops-remediation/*"
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.aiops_remediation_prepare.arn}:*"
      }
    ]
  })
}

resource "aws_codebuild_project" "aiops_remediation_prepare" {
  name         = "aiops-remediation-prepare"
  description  = "Validate Bedrock AIOps report and prepare an approved-only Terraform concurrency artifact"
  service_role = aws_iam_role.aiops_remediation_prepare.arn

  artifacts {
    type = "CODEPIPELINE"
  }

  environment {
    compute_type                = "BUILD_GENERAL1_SMALL"
    image                       = "aws/codebuild/standard:7.0"
    type                        = "LINUX_CONTAINER"
    image_pull_credentials_type = "CODEBUILD"

    environment_variable {
      name  = "AIOPS_REPORT_BUCKET"
      value = local.remediation_artifacts_bucket
      type  = "PLAINTEXT"
    }
  }

  source {
    type      = "CODEPIPELINE"
    buildspec = "remediation-buildspec.yml"
  }

  logs_config {
    cloudwatch_logs {
      status     = "ENABLED"
      group_name = aws_cloudwatch_log_group.aiops_remediation_prepare.name
    }
  }
  depends_on = [aws_iam_role_policy.aiops_remediation_prepare]
}

# PIPELINE: source is exclusively GitHub main; runs only when explicitly started
# with a ReportKey identifying the exact incident report.
resource "aws_iam_role" "aiops_remediation_pipeline" {
  name = "aiops-remediation-pipeline-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codepipeline.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "aiops_remediation_pipeline" {
  name = "aiops-remediation-pipeline-policy"
  role = aws_iam_role.aiops_remediation_pipeline.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["codeconnections:UseConnection", "codestar-connections:UseConnection"]
        Resource = local.remediation_connection_arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation", "s3:GetBucketVersioning"]
        Resource = "arn:aws:s3:::${local.remediation_artifacts_bucket}"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject"]
        Resource = "arn:aws:s3:::${local.remediation_artifacts_bucket}/*"
      },
      {
        Effect = "Allow"
        Action = ["codebuild:StartBuild", "codebuild:BatchGetBuilds"]
        Resource = [
          aws_codebuild_project.aiops_remediation_prepare.arn,
          "arn:aws:codebuild:${local.remediation_region}:${local.remediation_account}:project/${local.remediation_existing_deploy}"
        ]
      },
      {
        Sid      = "PublishAIOpsApproval"
        Effect   = "Allow"
        Action   = ["sns:Publish"]
        Resource = aws_sns_topic.aiops_notifications.arn
      }
    ]
  })
}

resource "aws_codepipeline" "aiops_remediation" {
  name           = "aiops-remediation"
  role_arn       = aws_iam_role.aiops_remediation_pipeline.arn
  pipeline_type  = "V2"
  execution_mode = "QUEUED"

  # Explicitly pass the S3 incident key when starting an execution.
  variable {
    name        = "ReportKey"
    description = "Exact S3 key of the approved-for-review AIOps incident JSON"
  }

  artifact_store {
    location = local.remediation_artifacts_bucket
    type     = "S3"
  }

  stage {
    name = "Source"
    action {
      name             = "ApprovedMainBaseline"
      category         = "Source"
      owner            = "AWS"
      provider         = "CodeStarSourceConnection"
      version          = "1"
      output_artifacts = ["MainSource"]
      configuration = {
        ConnectionArn        = local.remediation_connection_arn
        FullRepositoryId     = local.remediation_repository
        BranchName           = "main"
        OutputArtifactFormat = "CODE_ZIP"
        DetectChanges        = "false"
      }
    }
  }

  stage {
    name = "PrepareRemediation"
    action {
      name             = "Prepare"
      namespace        = "AIOpsPrepare"
      category         = "Build"
      owner            = "AWS"
      provider         = "CodeBuild"
      version          = "1"
      input_artifacts  = ["MainSource"]
      output_artifacts = ["ApprovedCandidate"]
      configuration = {
        ProjectName = aws_codebuild_project.aiops_remediation_prepare.name
        EnvironmentVariables = jsonencode([
          {
            name  = "REPORT_KEY"
            value = "#{variables.ReportKey}"
            type  = "PLAINTEXT"
          }
        ])
      }
    }
  }

  stage {
    name = "ReviewRemediation"
    action {
      name     = "HumanApproval"
      category = "Approval"
      owner    = "AWS"
      provider = "Manual"
      version  = "1"
      configuration = {
        NotificationArn = aws_sns_topic.aiops_notifications.arn
        CustomData      = "AIOps AI Investigation: #{AIOpsPrepare.AIOPS_APPROVAL_SUMMARY} Review remediation-review.md and app/aiops.auto.tfvars before approving."
      }
    }
  }

  stage {
    name = "Deploy"
    action {
      name            = "TerraformApply"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["ApprovedCandidate"]
      configuration = {
        ProjectName = local.remediation_existing_deploy
      }
    }
  }

  depends_on = [
    aws_iam_role_policy.aiops_remediation_pipeline,
    aws_iam_role_policy.aiops_remediation_prepare
  ]
}
