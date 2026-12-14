
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }

    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# IAM role assumed by the Lambda function
resource "aws_iam_role" "lambda" {
  name = "aiops-closed-loop-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Service = "lambda.amazonaws.com"
      }
      Action = "sts:AssumeRole"
    }]
  })
}

# Intentionally insecure policy for the AIDev demonstration
# This must be corrected before deployment.
resource "aws_iam_role_policy" "lambda" {
  name = "lambda-execution-policy"
  role = aws_iam_role.lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["*"]
      Resource = ["*"]
    }]
  })
}

# CloudWatch log group for application logs
resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/aiops-closed-loop-demo"
  retention_in_days = 7
}

# Package the Python source code
data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/lambda_function.py"
  output_path = "${path.module}/.terraform/lambda_package.zip"
}

# Deployable Lambda function
resource "aws_lambda_function" "app" {
  function_name = "aiops-closed-loop-demo"

  role    = aws_iam_role.lambda.arn
  handler = "lambda_function.lambda_handler"
  runtime = "python3.12"

  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256

  timeout     = 10
  memory_size = 128

  depends_on = [
    aws_iam_role_policy.lambda,
    aws_cloudwatch_log_group.lambda
  ]
}

output "lambda_function_name" {
  value = aws_lambda_function.app.function_name
}
