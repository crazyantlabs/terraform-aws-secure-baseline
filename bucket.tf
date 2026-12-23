# --------------------------------------------------------------------------------------------------
# Configure the S3 bucket to store audit logs.
# --------------------------------------------------------------------------------------------------

locals {
  use_external_bucket = var.use_external_audit_log_bucket

  # An external bucket's ID and ARN are built from its name, not read with a data "aws_s3_bucket"
  # lookup: that lookup also reads the bucket's website configuration, which a bucket owned by
  # another account refuses (s3:GetBucketWebsite AccessDenied on every plan, which sets off the
  # unauthorized API calls alarm). The partition comes from the caller's ARN, as the lookup's did, so
  # the ARN (a flow log destination, whose change replaces the flow log) stays the same everywhere.
  audit_log_bucket_id  = local.use_external_bucket ? var.audit_log_bucket_name : module.audit_log_bucket[0].this_bucket.id
  audit_log_bucket_arn = local.use_external_bucket ? "arn:${split(":", data.aws_caller_identity.current.arn)[1]}:s3:::${var.audit_log_bucket_name}" : module.audit_log_bucket[0].this_bucket.arn

  audit_log_cloudtrail_destination    = join("/", [local.audit_log_bucket_arn, trim(var.cloudtrail_s3_key_prefix, "/")])
  audit_log_config_destination        = join("/", [local.audit_log_bucket_arn, trim(var.config_s3_bucket_key_prefix, "/")])
  audit_log_flow_logs_destination     = join("/", [local.audit_log_bucket_arn, trim(var.vpc_flow_logs_s3_key_prefix, "/")])
  audit_log_backup_report_destination = join("/", [local.audit_log_bucket_arn, trim(var.backup_s3_key_prefix, "/")])

  # Null for a master or member account with an external bucket, where the organization lookup
  # does not run: only the policy of a bucket this module creates uses it.
  management_account_id = local.is_individual_account ? var.aws_account_id : one(data.aws_organizations_organization.org[*].master_account_id)
}

# --------------------------------------------------------------------------------------------------
# Case 1. Use the external S3 bucket: nothing to look up (see audit_log_bucket_arn above).
# --------------------------------------------------------------------------------------------------

# --------------------------------------------------------------------------------------------------
# Case 2. Create a new S3 bucket.
#
# Create a S3 bucket to store various audit logs.
# Bucket policies are derived from the default bucket policy and official AWS documents.
# --------------------------------------------------------------------------------------------------

module "audit_log_bucket" {
  count  = local.use_external_bucket ? 0 : 1
  source = "./modules/secure-bucket"

  bucket_name                           = var.audit_log_bucket_name
  bucket_key_enabled                    = var.audit_log_bucket_key_enabled
  log_bucket_name                       = var.audit_log_bucket_access_logs_name != "" ? var.audit_log_bucket_access_logs_name : "${var.audit_log_bucket_name}-access-logs"
  lifecycle_glacier_transition_days     = var.audit_log_lifecycle_glacier_transition_days
  lifecycle_onezone_ia_transition_days  = var.audit_log_lifecycle_onezone_ia_transition_days
  lifecycle_standard_ia_transition_days = var.audit_log_lifecycle_standard_ia_transition_days
  lifecycle_expiration_days             = var.audit_log_lifecycle_expiration_days
  force_destroy                         = var.audit_log_bucket_force_destroy

  tags = var.tags

  depends_on = [module.s3_baseline]
}

# Read the organization only where its result is used: the CloudTrail statement of the policy of a
# bucket this module creates. A member account usually cannot call organizations:ListAccounts
# (which the provider makes here), and each refused call sets off the unauthorized API calls alarm.
data "aws_organizations_organization" "org" {
  count = !local.is_individual_account && !local.use_external_bucket ? 1 : 0
}

# Apply policies to enforce SSL connections.
# https://docs.aws.amazon.com/config/latest/developerguide/s3-bucket-ssl-requests-only.html
data "aws_iam_policy_document" "audit_log_base" {
  count = local.use_external_bucket ? 0 : 1

  statement {
    actions = ["s3:*"]
    effect  = "Deny"
    resources = [
      module.audit_log_bucket[0].this_bucket.arn,
      "${module.audit_log_bucket[0].this_bucket.arn}/*"
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }
}

# Apply policies for CloudTrail log delivery based on AWS CloudTrail User Guide.
# https://docs.aws.amazon.com/awscloudtrail/latest/userguide/create-s3-bucket-policy-for-cloudtrail.html
data "aws_iam_policy_document" "audit_log_cloud_trail" {
  count = local.use_external_bucket ? 0 : 1

  source_policy_documents = [data.aws_iam_policy_document.audit_log_base[0].json]

  statement {
    sid     = "AWSCloudTrailAclCheck20150319"
    actions = ["s3:GetBucketAcl"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    resources = [module.audit_log_bucket[0].this_bucket.arn]
  }

  statement {
    sid     = "AWSCloudTrailWrite20150319"
    actions = ["s3:PutObject"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    # Include the management account and member accounts in the resource list
    resources = concat(
      ["${local.audit_log_cloudtrail_destination}/AWSLogs/${local.management_account_id}/*"],
      ["${local.audit_log_cloudtrail_destination}/AWSLogs/${var.aws_account_id}/*"],
      local.is_master_account ? ["${local.audit_log_cloudtrail_destination}/AWSLogs/${data.aws_organizations_organization.org[0].id}/*"] : [],
      local.is_master_account ? [for account in var.member_accounts : "${local.audit_log_cloudtrail_destination}/AWSLogs/${account.account_id}/*"] : []
    )
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }
}

# Apply policies for AWS Config log delivery based on AWS Config Developer Guide.
# https://docs.aws.amazon.com/config/latest/developerguide/s3-bucket-policy.html
data "aws_iam_policy_document" "audit_log_config" {
  count = local.use_external_bucket ? 0 : 1

  source_policy_documents = [data.aws_iam_policy_document.audit_log_cloud_trail[0].json]

  statement {
    sid     = "AWSConfigBucketPermissionsCheck"
    actions = ["s3:GetBucketAcl"]
    principals {
      type        = "Service"
      identifiers = ["config.amazonaws.com"]
    }
    resources = [module.audit_log_bucket[0].this_bucket.arn]
  }

  statement {
    sid     = "AWSConfigBucketExistenceCheck"
    actions = ["s3:ListBucket"]
    principals {
      type        = "Service"
      identifiers = ["config.amazonaws.com"]
    }
    resources = [module.audit_log_bucket[0].this_bucket.arn]
  }

  statement {
    sid     = "AWSConfigBucketDelivery"
    actions = ["s3:PutObject"]
    principals {
      type        = "Service"
      identifiers = ["config.amazonaws.com"]
    }
    resources = concat(
      ["${local.audit_log_config_destination}/AWSLogs/${var.aws_account_id}/Config/*"],
      local.is_master_account ? [for account in var.member_accounts : "${local.audit_log_config_destination}/AWSLogs/${account.account_id}/Config/*"] : []
    )
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }

  dynamic "statement" {
    for_each = local.is_master_account && length(var.member_accounts) > 0 ? [var.member_accounts] : []

    content {
      sid = "AWSConfigBucketPermissionsCheckForMemberAccounts"
      principals {
        type        = "AWS"
        identifiers = [for account in statement.value : "arn:aws:iam::${account.account_id}:root"]
      }
      actions   = ["s3:GetBucketAcl"]
      resources = [module.audit_log_bucket[0].this_bucket.arn]
    }
  }

  dynamic "statement" {
    for_each = local.is_master_account && length(var.member_accounts) > 0 ? [var.member_accounts] : []

    content {
      sid = "AWSConfigBucketExistenceCheckForMemberAccounts"
      principals {
        type        = "AWS"
        identifiers = [for account in statement.value : "arn:aws:iam::${account.account_id}:root"]
      }
      actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
      resources = [module.audit_log_bucket[0].this_bucket.arn]
    }
  }

  dynamic "statement" {
    for_each = local.is_master_account && length(var.member_accounts) > 0 ? [var.member_accounts] : []

    content {
      sid = "AWSConfigBucketDeliveryForMemberAccounts"
      principals {
        type        = "AWS"
        identifiers = [for account in statement.value : "arn:aws:iam::${account.account_id}:root"]
      }
      actions   = ["s3:PutObject"]
      resources = [for account in statement.value : "${local.audit_log_config_destination}/AWSLogs/${account.account_id}/Config/*"]
      condition {
        test     = "StringEquals"
        variable = "s3:x-amz-acl"
        values   = ["bucket-owner-full-control"]
      }
    }
  }
}

# Service linked role for AWSServiceRoleForBackupReports
data "aws_iam_role" "backup_reports" {
  count = local.use_external_bucket ? 0 : 1

  name = "AWSServiceRoleForBackupReports"
}

# Apply policies for AWS Backup report delivery based on AWS Backup Developer Guide.
# https://docs.aws.amazon.com/aws-backup/latest/devguide/whatisbackup.html
data "aws_iam_policy_document" "audit_log_backup_report" {
  count = local.use_external_bucket ? 0 : 1

  source_policy_documents = [data.aws_iam_policy_document.audit_log_config[0].json]

  statement {
    sid     = "AWSBackupAclCheck20150319"
    actions = ["s3:GetBucketAcl"]
    principals {
      type        = "AWS"
      identifiers = [data.aws_iam_role.backup_reports[0].arn]
    }
    resources = [module.audit_log_bucket[0].this_bucket.arn]
  }

  statement {
    sid     = "AWSBackupWrite20150319"
    actions = ["s3:PutObject"]
    principals {
      type        = "AWS"
      identifiers = [data.aws_iam_role.backup_reports[0].arn]
    }
    # Include the management account and member accounts in the resource list
    resources = ["${local.audit_log_backup_report_destination}/Backup/*"]

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }
}


# Apply policies for AWS Config log delivery based on Amazon Virtual Private Cloud User Guide.
# This policy is necessary only when the log destination of VPC Flow Logs is set to S3.
# https://docs.aws.amazon.com/vpc/latest/userguide/flow-logs-s3.html#flow-logs-s3-permissions
data "aws_iam_policy_document" "audit_log_flow_logs" {
  count = !local.use_external_bucket && local.flow_logs_to_s3 ? 1 : 0

  source_policy_documents = [data.aws_iam_policy_document.audit_log_backup_report[0].json]

  statement {
    sid     = "AWSLogDeliveryAclCheck"
    actions = ["s3:GetBucketAcl"]
    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }
    resources = [module.audit_log_bucket[0].this_bucket.arn]
  }

  statement {
    sid     = "AWSLogDeliveryWrite"
    actions = ["s3:PutObject"]
    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }
    resources = concat(
      ["${local.audit_log_flow_logs_destination}/AWSLogs/${var.aws_account_id}/*"],
      local.is_master_account ? [for account in var.member_accounts : "${local.audit_log_flow_logs_destination}/AWSLogs/${account.account_id}/*"] : []
    )
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }
}


data "aws_iam_policy_document" "audit_log" {
  count = local.use_external_bucket ? 0 : 1

  source_policy_documents   = [local.flow_logs_to_s3 ? data.aws_iam_policy_document.audit_log_flow_logs[0].json : data.aws_iam_policy_document.audit_log_backup_report[0].json]
  override_policy_documents = [var.audit_log_bucket_custom_policy_json]
}

resource "aws_s3_bucket_policy" "audit_log" {
  count = local.use_external_bucket ? 0 : 1

  bucket = module.audit_log_bucket[0].this_bucket.id
  policy = data.aws_iam_policy_document.audit_log[0].json
}

