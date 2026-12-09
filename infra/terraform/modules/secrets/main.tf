# The three secrets the ECS tasks need, stored as SSM Parameter Store SecureString parameters (standard tier: free, unlike
# Secrets Manager at $0.40 per secret per month). ECS reads them when a task starts and hands them to the container as
# environment variables (see `secrets` in modules/ecs/main.tf). They are encrypted with the AWS-managed key alias/aws/ssm.
resource "aws_ssm_parameter" "db_url" {
  name = "/${var.app_name}/database-url"
  type = "SecureString"
  value = join("", [
    "postgresql://",
    var.db_master_username, ":", var.db_master_password,
    "@", var.aurora_endpoint, ":", tostring(var.aurora_port),
    "/", var.db_name
  ])
}

resource "aws_ssm_parameter" "gemini_api_key" {
  name  = "/${var.app_name}/gemini-api-key"
  type  = "SecureString"
  value = var.gemini_api_key
}

resource "aws_ssm_parameter" "apify_api_token" {
  name  = "/${var.app_name}/apify-api-token"
  type  = "SecureString"
  value = var.apify_api_token
}
