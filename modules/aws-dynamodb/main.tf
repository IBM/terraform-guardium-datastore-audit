data "aws_dynamodb_tables" "all" {}

data "aws_dynamodb_table" "tables" {
  count = length(local.dynamodb_tables)
  name  = element(local.dynamodb_tables, count.index)
}

module "common_aws-configuration" {
  source  = "IBM/common/guardium//modules/aws-configuration"
  version = "= 1.6.7"
}

locals {
  dynamodb_tables           = var.dynamodb_tables == "all" ? data.aws_dynamodb_tables.all.names : split(",", var.dynamodb_tables)
  cloudwatch_log_group_name = var.existing_cloudwatch_log_group_name != "" ? var.existing_cloudwatch_log_group_name : "/aws/cloudtrail/${var.name_prefix}"
  cloudtrail_name           = var.existing_cloudtrail_name != "" ? var.existing_cloudtrail_name : var.name_prefix

  # Sanitize and truncate names to comply with AWS resource naming character limits
  sanitized_name_prefix    = replace(var.name_prefix, "_", "-")
  cloudtrail_s3_bucket     = "${substr(local.sanitized_name_prefix, 0, 52)}-cloudtrail"  # Max 63: 52 + 11
  dynamodb_monitoring_role = replace("${substr(var.name_prefix, 0, 59)}_role", "-", "_") # Max 64: 59 + 5

  # Determine if we're using existing resources
  use_existing_cloudtrail           = var.existing_cloudtrail_name != ""
  use_existing_cloudwatch_log_group = var.existing_cloudwatch_log_group_name != ""

  # Reuse pre-existing S3 bucket / IAM role / IAM policy (same names as the ones this module
  # would create) instead of failing with BucketAlreadyOwnedByYou / EntityAlreadyExists.
  # The discovery tool sets these when it finds the resources already present in AWS.
  create_s3_bucket  = !local.use_existing_cloudtrail && var.existing_s3_bucket_name == ""
  create_iam_role   = !local.use_existing_cloudtrail && var.existing_iam_role_name == ""
  create_iam_policy = !local.use_existing_cloudtrail && var.existing_iam_policy_arn == ""

  s3_bucket_id   = local.create_s3_bucket ? aws_s3_bucket.dynamodb_monitoring[0].id : var.existing_s3_bucket_name
  s3_bucket_arn  = local.create_s3_bucket ? aws_s3_bucket.dynamodb_monitoring[0].arn : "arn:${var.aws_partition}:s3:::${var.existing_s3_bucket_name}"
  iam_role_name  = local.create_iam_role ? aws_iam_role.dynamodb_monitoring_role[0].name : var.existing_iam_role_name
  iam_role_arn   = local.create_iam_role ? aws_iam_role.dynamodb_monitoring_role[0].arn : "arn:${var.aws_partition}:iam::${module.common_aws-configuration.aws_account_id}:role/${var.existing_iam_role_name}"
  iam_policy_arn = local.create_iam_policy ? aws_iam_policy.cloudtrail_cloudwatch_logs[0].arn : var.existing_iam_policy_arn

  # ct_bucket is only referenced by aws_s3_bucket_policy and aws_cloudtrail, both of which
  # are gated count = use_existing_cloudtrail ? 0 : 1.  Use try() so Terraform does not
  # error when the bucket resource has count=0 and the index does not exist at plan time.
  _s3_arn    = local.use_existing_cloudtrail ? "" : local.s3_bucket_arn
  _s3_prefix = local.create_s3_bucket ? try(aws_s3_bucket.dynamodb_monitoring[0].bucket_prefix, "") : ""
  ct_bucket = local.use_existing_cloudtrail ? [] : (
    local._s3_prefix == "" ?
    ["${local._s3_arn}/AWSLogs/${module.common_aws-configuration.aws_account_id}/*"] :
    ["${local._s3_arn}/${local._s3_prefix}/AWSLogs/${module.common_aws-configuration.aws_account_id}/*"]
  )

  # Format CloudWatch Logs Group ARN for the new CloudTrail resource only.
  # When reusing an existing CloudTrail the new trail is never created so this
  # value is never evaluated — we do NOT query the existing log group via a data
  # source because it may live in a different region than the table.
  formatted_cloudwatch_logs_group_arn = local.use_existing_cloudwatch_log_group ? "" : "${aws_cloudwatch_log_group.dynamodb_monitoring[0].arn}:*"
}

# Data source for existing CloudWatch Log Group — only used in the create-new path
# to build the CloudWatch ARN needed by the new CloudTrail resource.
# When existing_cloudtrail_name is set we skip this: the log group may live in
# a different region and the new CloudTrail resource is never created anyway.
data "aws_cloudwatch_log_group" "existing" {
  count = (local.use_existing_cloudwatch_log_group && !local.use_existing_cloudtrail) ? 1 : 0
  name  = var.existing_cloudwatch_log_group_name
}

# CloudWatch Log Group
resource "aws_cloudwatch_log_group" "dynamodb_monitoring" {
  count = local.use_existing_cloudwatch_log_group ? 0 : 1
  name  = local.cloudwatch_log_group_name
  tags  = var.tags

  # Add lifecycle configuration to ensure proper destruction
  lifecycle {
    create_before_destroy = true
  }
}

# S3 Bucket
resource "aws_s3_bucket" "dynamodb_monitoring" {
  count         = local.create_s3_bucket ? 1 : 0
  bucket        = local.cloudtrail_s3_bucket
  force_destroy = true
  tags          = var.tags

  # Add lifecycle configuration to ensure proper destruction
  lifecycle {
    create_before_destroy = true
  }
}

data "aws_iam_policy_document" "dynamodb_monitoring" {
  count = local.use_existing_cloudtrail ? 0 : 1

  statement {
    sid     = "AWSCloudTrailAclCheck"
    effect  = "Allow"
    actions = ["s3:GetBucketAcl"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    resources = [local.s3_bucket_arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = ["arn:${var.aws_partition}:cloudtrail:${var.aws_region}:${module.common_aws-configuration.aws_account_id}:trail/${local.cloudtrail_name}"]
    }
  }

  statement {
    sid     = "AWSCloudTrailWrite"
    effect  = "Allow"
    actions = ["s3:PutObject"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    resources = local.ct_bucket

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = ["arn:${var.aws_partition}:cloudtrail:${var.aws_region}:${module.common_aws-configuration.aws_account_id}:trail/${local.cloudtrail_name}"]
    }
  }
}

resource "aws_s3_bucket_policy" "dynamodb_monitoring" {
  count  = local.use_existing_cloudtrail ? 0 : 1
  bucket = local.s3_bucket_id
  policy = data.aws_iam_policy_document.dynamodb_monitoring[0].json

  # Add lifecycle configuration to ensure proper destruction
  lifecycle {
    create_before_destroy = true
  }
}

# IAM for CloudTrail -> CW Logs
data "aws_iam_policy_document" "cloudtrail_assume_role" {
  count = local.use_existing_cloudtrail ? 0 : 1

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "dynamodb_monitoring_role" {
  count              = local.create_iam_role ? 1 : 0
  name               = local.dynamodb_monitoring_role
  assume_role_policy = data.aws_iam_policy_document.cloudtrail_assume_role[0].json
  tags               = var.tags

  # Add lifecycle configuration to ensure proper destruction
  lifecycle {
    create_before_destroy = true
  }
}

data "aws_iam_policy_document" "cloudtrail_cloudwatch_logs" {
  count = local.use_existing_cloudtrail ? 0 : 1

  statement {
    sid    = "WriteCloudWatchLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    # Use the explicit log-stream ARN pattern CloudTrail writes to
    resources = local.use_existing_cloudwatch_log_group ? ["${data.aws_cloudwatch_log_group.existing[0].arn}:log-stream:*"] : ["${aws_cloudwatch_log_group.dynamodb_monitoring[0].arn}:log-stream:*"]
  }
}

resource "aws_iam_policy" "cloudtrail_cloudwatch_logs" {
  count  = local.create_iam_policy ? 1 : 0
  name   = replace("${local.cloudtrail_name}_cloudtrail_cloudwatch", "-", "_")
  policy = data.aws_iam_policy_document.cloudtrail_cloudwatch_logs[0].json
  tags   = var.tags

  # Add lifecycle configuration to ensure proper destruction
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_iam_policy_attachment" "main" {
  count      = local.use_existing_cloudtrail ? 0 : 1
  name       = replace("${local.cloudtrail_name}_cloudtrail_cloudwatch-attachment", "-", "_")
  policy_arn = local.iam_policy_arn
  roles      = [local.iam_role_name]

  # Add lifecycle configuration to ensure proper destruction
  lifecycle {
    create_before_destroy = true
  }
}

# CloudTrail
resource "aws_cloudtrail" "dynamodb_monitoring" {
  count = local.use_existing_cloudtrail ? 0 : 1

  depends_on = [
    aws_s3_bucket_policy.dynamodb_monitoring,
    aws_iam_policy_attachment.main
  ]

  name                          = local.cloudtrail_name
  s3_bucket_name                = local.s3_bucket_id
  include_global_service_events = false
  cloud_watch_logs_group_arn    = local.formatted_cloudwatch_logs_group_arn
  cloud_watch_logs_role_arn     = local.iam_role_arn

  event_selector {
    read_write_type           = "All"
    include_management_events = true

    data_resource {
      type   = "AWS::DynamoDB::Table"
      values = data.aws_dynamodb_table.tables.*.arn
    }
  }

  tags = var.tags

  # Add lifecycle configuration to ensure proper destruction
  lifecycle {
    create_before_destroy = true
  }

  # Force dependency on the IAM role and policy to ensure they're not destroyed before CloudTrail
  provisioner "local-exec" {
    when    = destroy
    command = "echo 'Ensuring CloudTrail is destroyed before IAM resources'"
  }
}

locals {
  # The CloudWatch log group may live in a different region than the monitored table
  # when an existing cross-region CloudTrail is reused. csv_log_group_region lets the
  # caller override; it defaults to the table's region when not supplied.
  effective_log_group_region = var.csv_log_group_region != "" ? var.csv_log_group_region : var.aws_region

  # Build the UC profile name from the log-group region so the UC connector points
  # at the correct CloudWatch endpoint.
  udc_name      = format("%s-%s-%s", local.effective_log_group_region, local.cloudwatch_log_group_name, module.common_aws-configuration.aws_account_id)
  udc_name_safe = replace(local.udc_name, "/", "-")

  # Generate the CSV content from the template
  udc_csv = templatefile("${path.module}/templates/dynamodbCloudwatch.tpl", {
    udc_name            = local.udc_name_safe
    credential_name     = var.udc_aws_credential
    log_group_region    = local.effective_log_group_region
    aws_log_group       = local.cloudwatch_log_group_name
    aws_account_id      = module.common_aws-configuration.aws_account_id
    start_position      = var.csv_start_position
    interval            = var.csv_interval
    event_filter        = var.csv_event_filter
    description         = var.csv_description
    endpoint            = var.endpoint
    use_aws_bundled_ca  = var.use_aws_bundled_ca
    unmask              = var.csv_unmask
    deployed_collectors = var.csv_deployed_collectors
  })
}

module "gdp_connect-datasource-to-uc" {
  source         = "IBM/gdp/guardium//modules/connect-datasource-to-uc"
  version        = "= 1.3.4"
  count          = var.enable_universal_connector ? 1 : 0 # Skip creation when disabled
  udc_name       = local.udc_name_safe
  udc_csv_parsed = local.udc_csv

  # Directory configuration - pass through to child module

  client_id     = var.gdp_client_id
  client_secret = var.gdp_client_secret
  gdp_server    = var.gdp_server
  gdp_port      = var.gdp_port
  gdp_username  = var.gdp_username
  gdp_password  = var.gdp_password
  gdp_mu_host   = var.gdp_mu_host
}
