output "db_url_parameter_arn" {
  value = aws_ssm_parameter.db_url.arn
}

output "gemini_api_key_parameter_arn" {
  value = aws_ssm_parameter.gemini_api_key.arn
}

output "apify_token_parameter_arn" {
  value = aws_ssm_parameter.apify_api_token.arn
}
