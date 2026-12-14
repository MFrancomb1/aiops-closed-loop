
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
      Effect = "Allow"
      Action = [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents"
      ]
      Resource = [
        "${aws_cloudwatch_log_group.lambda.arn}",
        "${aws_cloudwatch_log_group.lambda.arn}:*"
      ]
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

  reserved_concurrent_executions = var.lambda_reserved_concurrency

  depends_on = [
    aws_iam_role_policy.lambda,
    aws_cloudwatch_log_group.lambda
  ]
}

variable "lambda_reserved_concurrency" {
  description = "Human-approved Lambda reserved concurrency"
  type        = number
  default     = -1

  validation {
    condition = (
      var.lambda_reserved_concurrency == -1 ||
      (
        var.lambda_reserved_concurrency >= 1 &&
        var.lambda_reserved_concurrency <= 100
      )
    )
    error_message = "Concurrency must be -1 or between 1 and 100."
  }
}

output "lambda_function_name" {
  value = aws_lambda_function.app.function_name
}
