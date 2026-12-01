output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}${var.profile == null ? "" : " --profile ${var.profile}"}"
}

output "node_az" {
  value = local.azs[0]
}

output "kms_key_arn" {
  value = aws_kms_key.ebs.arn
}

output "ebs_csi_role_name" {
  value = module.ebs_csi_irsa.iam_role_name
}

output "volumegrow_repository" {
  value = aws_ecr_repository.images["volumegrow"].repository_url
}

output "ackcheck_repository" {
  value = aws_ecr_repository.images["ackcheck"].repository_url
}

output "backup_bucket" {
  value = aws_s3_bucket.backups.bucket
}

output "backup_role_arn" {
  value = module.backup_irsa.iam_role_arn
}

output "cnpg_repository" {
  value = aws_ecr_repository.images["cloudnative-pg"].repository_url
}
