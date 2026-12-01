# Throwaway EKS lab for Postgres storage drills: one node in one AZ, the EBS CSI driver
# (EKS add-on), and a budget alarm. No NAT gateway and no load balancer. Destroy it the same day.

terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.80"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.profile
  default_tags {
    tags = {
      Project = var.name
      Purpose = "self-training"
      Owner   = var.owner
      TTL     = "destroy-daily"
    }
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  # Three AZs: the storage drills use one node group in the first; the HA drills use one node
  # in each. The control plane keeps the first two subnets it was created with.
  azs = slice(data.aws_availability_zones.available.names, 0, 3)
}

# Public subnets only: no NAT gateway to pay for. The API endpoint is limited to var.admin_cidrs.
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.16"

  name                    = var.name
  cidr                    = "10.43.0.0/16"
  azs                     = local.azs
  public_subnets          = ["10.43.0.0/20", "10.43.16.0/20", "10.43.32.0/20"]
  map_public_ip_on_launch = true
  enable_nat_gateway      = false
  enable_dns_hostnames    = true
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.31"

  cluster_name                             = var.name
  cluster_version                          = var.kubernetes_version
  cluster_endpoint_public_access           = true
  cluster_endpoint_public_access_cidrs     = var.admin_cidrs
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = slice(module.vpc.public_subnets, 0, 2)

  cluster_addons = {
    coredns    = {}
    kube-proxy = {}
    vpc-cni    = {}
    # VolumeSnapshot CRDs and controller, for the snapshot and encryption drills.
    snapshot-controller = {}
    aws-ebs-csi-driver = {
      service_account_role_arn = module.ebs_csi_irsa.iam_role_arn
    }
  }

  eks_managed_node_groups = merge({
    # Two nodes in the same AZ, so a volume can move between them (drain, node loss).
    main = {
      instance_types = [var.instance_type]
      subnet_ids     = [module.vpc.public_subnets[0]]
      min_size       = 1
      max_size       = 3
      desired_size   = 2
    }
  }, {
    # HA drills: one node per AZ, labelled and tainted so only the HA Postgres cluster runs there.
    for i, az in local.azs : "ha${i + 1}" => {
      instance_types = [var.instance_type]
      subnet_ids     = [module.vpc.public_subnets[i]]
      min_size       = 0
      max_size       = 2
      desired_size   = var.ha_nodes ? 1 : 0
      labels         = { "lab/role" = "ha", "lab/az-index" = tostring(i + 1) }
      taints         = { ha = { key = "lab/role", value = "ha", effect = "NO_SCHEDULE" } }
    }
  })
}

module "ebs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.48"

  role_name             = "${var.name}-ebs-csi"
  attach_ebs_csi_policy = true
  ebs_csi_kms_cmk_ids   = [aws_kms_key.ebs.arn]
  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:ebs-csi-controller-sa"]
    }
  }
}

# Customer managed key for the encryption drills. The drills disable it and remove the driver's
# access to it, so it is never used for anything else. 7 days is the shortest deletion window.
resource "aws_kms_key" "ebs" {
  description             = "${var.name} EBS encryption drills"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

resource "aws_kms_alias" "ebs" {
  name          = "alias/${var.name}-ebs"
  target_key_id = aws_kms_key.ebs.key_id
}

resource "aws_budgets_budget" "lab" {
  name         = "${var.name}-budget"
  budget_type  = "COST"
  limit_amount = tostring(var.budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = ["user:Project$${var.name}"]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 50
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alert_email]
  }
}

# Private registry for the images built here: the volumegrow controller (operator/) and the
# ackcheck writer (tools/ackcheck), and CloudNativePG builds of upstream PRs under test. Deleted
# with the lab.
resource "aws_ecr_repository" "images" {
  for_each             = toset(["volumegrow", "ackcheck", "cloudnative-pg"])
  name                 = "${var.name}/${each.key}"
  force_delete         = true
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration {
    scan_on_push = true
  }
  encryption_configuration {
    encryption_type = "KMS"
  }
}

moved {
  from = aws_ecr_repository.volumegrow
  to   = aws_ecr_repository.images["volumegrow"]
}

# Backups (backup-restore/): base backups and WAL in S3 through the barman-cloud plugin. The
# CNPG cluster "ha" in namespace "ha" runs as service account "ha"; IRSA gives it this role,
# limited to one prefix of one bucket. Versioning on, public access off, SSE-KMS with the lab key.
data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "backups" {
  bucket        = "${var.name}-backups-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "backups" {
  bucket = aws_s3_bucket.backups.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.backups.arn
    }
    bucket_key_enabled = true
  }
}

# A separate key from the EBS drills' key, which those drills disable.
resource "aws_kms_key" "backups" {
  description             = "${var.name} backup encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

resource "aws_s3_bucket_public_access_block" "backups" {
  bucket                  = aws_s3_bucket.backups.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_iam_policy" "backup" {
  name = "${var.name}-backup"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource  = aws_s3_bucket.backups.arn
        Condition = { StringLike = { "s3:prefix" = ["ha/", "ha/*"] } }
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.backups.arn}/ha/*"
      },
      {
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = aws_kms_key.backups.arn
      }
    ]
  })
}

module "backup_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.48"

  role_name        = "${var.name}-backup"
  role_policy_arns = { backup = aws_iam_policy.backup.arn }
  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["ha:ha", "ha:ha-restore"]
    }
  }
}
