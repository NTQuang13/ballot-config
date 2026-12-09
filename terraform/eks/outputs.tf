output "cluster_name" {
  value = aws_eks_cluster.this.name
}
output "region" {
  value = var.region
}
output "ecr_registry" {
  value = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.region}.amazonaws.com"
}
output "ecr_repositories" {
  value = { for service, repo in aws_ecr_repository.app : service => repo.repository_url }
}
output "github_actions_role_arn" {
  value = aws_iam_role.github.arn
}
output "addon_versions" {
  value = { for name, addon in data.aws_eks_addon_version.this : name => addon.version }
}
output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${var.region} --name ${aws_eks_cluster.this.name} --alias ${var.cluster_name}"
}
