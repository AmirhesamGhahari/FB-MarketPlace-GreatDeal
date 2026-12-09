module "networking" {
  source   = "./modules/networking"
  app_name = var.app_name
  region   = var.region
}

module "ecr" {
  source   = "./modules/ecr"
  app_name = var.app_name
}

module "aurora" {
  source             = "./modules/aurora"
  app_name           = var.app_name
  public_subnet_ids  = module.networking.public_subnet_ids
  aurora_sg_id       = module.networking.aurora_sg_id
  db_master_username = var.db_master_username
  db_master_password = var.db_master_password
  db_name            = var.db_name
}

module "secrets" {
  source             = "./modules/secrets"
  app_name           = var.app_name
  db_master_username = var.db_master_username
  db_master_password = var.db_master_password
  aurora_endpoint    = module.aurora.cluster_endpoint
  aurora_port        = module.aurora.cluster_port
  db_name            = var.db_name
  gemini_api_key     = var.gemini_api_key
  apify_api_token    = var.apify_api_token
}

module "notifications" {
  source      = "./modules/notifications"
  app_name    = var.app_name
  alert_email = var.alert_email
}

module "ecs" {
  source                       = "./modules/ecs"
  app_name                     = var.app_name
  region                       = var.region
  ecr_repository_url           = module.ecr.repository_url
  db_url_parameter_arn         = module.secrets.db_url_parameter_arn
  apify_token_parameter_arn    = module.secrets.apify_token_parameter_arn
  gemini_api_key_parameter_arn = module.secrets.gemini_api_key_parameter_arn
  deal_alerts_topic_arn        = module.notifications.deal_alerts_topic_arn
}

# Cities to scrape per category = the keys of the `markets:` mapping inside each configs/<name>.yaml (the YAML files are the single
# place to edit). Changing a list needs a `terraform apply` so the fan-out Lambda gets the new value.
locals {
  market_rollout = {
    for c in var.category_configs :
    c => keys(yamldecode(file("${path.module}/../../configs/${c}.yaml")).sources.facebook_legacy.markets)
  }
}

module "scheduler" {
  source             = "./modules/scheduler"
  app_name           = var.app_name
  ecs_cluster_arn    = module.ecs.cluster_arn
  execution_role_arn = module.ecs.execution_role_arn
  task_role_arn      = module.ecs.task_role_arn
  public_subnet_ids  = module.networking.public_subnet_ids
  ecs_task_sg_id     = module.networking.ecs_task_sg_id
  category_configs   = var.category_configs
  market_rollout     = local.market_rollout
  lambda_source_dir  = "${path.module}/../lambda/fanout"
  task_family        = "${var.app_name}-pipeline"

  web_pipeline_name = module.deploy.web_pipeline_name
  web_pipeline_arn  = module.deploy.web_pipeline_arn
}

module "codepipeline" {
  source             = "./modules/codepipeline"
  app_name           = var.app_name
  region             = var.region
  github_owner       = var.github_owner
  github_repo        = var.github_repo
  github_branch      = var.github_branch
  ecr_repository_url = module.ecr.repository_url
  ecr_repository_arn = module.ecr.repository_arn
  execution_role_arn = module.ecs.execution_role_arn
  task_role_arn      = module.ecs.task_role_arn
  task_family        = "${var.app_name}-pipeline"
}

module "api" {
  source               = "./modules/api"
  app_name             = var.app_name
  package_dir          = "${path.module}/../../api/build/lambda"
  subnet_ids           = module.networking.private_subnet_ids
  security_group_id    = module.networking.api_lambda_sg_id
  db_host              = module.aurora.cluster_endpoint
  db_port              = module.aurora.cluster_port
  db_name              = var.db_name
  db_reader_password   = var.api_reader_password
  reserved_concurrency = var.api_reserved_concurrency
}

module "monitoring" {
  source            = "./modules/monitoring"
  app_name          = var.app_name
  alert_email       = var.alert_email
  api_function_name = module.api.function_name
  api_id            = module.api.api_id

  codebuild_projects = {
    api_deploy = module.deploy.api_project_name
    web_build  = module.deploy.web_project_name
  }
}

module "web" {
  source   = "./modules/web"
  app_name = var.app_name
}

module "domain" {
  source = "./modules/domain"
  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }
  app_name               = var.app_name
  domain_name            = var.domain_name
  cloudfront_domain_name = module.cdn.domain_name
  extra_records          = var.extra_dns_records
}

module "cdn" {
  source                          = "./modules/cdn"
  app_name                        = var.app_name
  web_bucket_id                   = module.web.bucket_id
  web_bucket_arn                  = module.web.bucket_arn
  web_bucket_regional_domain_name = module.web.bucket_regional_domain_name
  api_domain                      = module.api.api_domain
  aliases                         = [var.domain_name, "www.${var.domain_name}"]
  certificate_arn                 = module.domain.certificate_arn
  canonical_host                  = var.domain_name
  redirect_hosts                  = ["www.${var.domain_name}"]
}

# Phase 6.1 and 6.2: the API and the website deploy themselves (see modules/deploy)
module "deploy" {
  source                     = "./modules/deploy"
  app_name                   = var.app_name
  region                     = var.region
  github_owner               = var.github_owner
  github_repo                = var.github_repo
  github_branch              = var.github_branch
  connection_arn             = module.codepipeline.connection_arn
  artifact_bucket_name       = module.codepipeline.artifact_bucket_name
  artifact_bucket_arn        = module.codepipeline.artifact_bucket_arn
  api_function_name          = module.api.function_name
  api_function_arn           = module.api.function_arn
  web_bucket_name            = module.web.bucket_id
  web_bucket_arn             = module.web.bucket_arn
  cloudfront_distribution_id = module.cdn.distribution_id
  site_live                  = var.site_live
}
