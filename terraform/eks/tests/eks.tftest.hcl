# Every run is a mocked plan, including failure cases. No AWS API calls.
mock_provider "aws" {
  override_during = plan
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["ap-southeast-2a", "ap-southeast-2b"] }
  }
  mock_data "aws_eks_addon_version" {
    defaults = { version = "v1.0.0-eksbuild.1" }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
}

override_resource {
  override_during = plan
  target          = aws_subnet.private[0]
  values          = { id = "subnet-00000000000000001" }
}
override_resource {
  override_during = plan
  target          = aws_subnet.private[1]
  values          = { id = "subnet-00000000000000002" }
}
override_resource {
  override_during = plan
  target          = aws_ecr_repository.app["vote"]
  values          = { arn = "arn:aws:ecr:ap-southeast-2:123456789012:repository/ballot-vote" }
}
override_resource {
  override_during = plan
  target          = aws_ecr_repository.app["worker"]
  values          = { arn = "arn:aws:ecr:ap-southeast-2:123456789012:repository/ballot-worker" }
}
override_resource {
  override_during = plan
  target          = aws_ecr_repository.app["result"]
  values          = { arn = "arn:aws:ecr:ap-southeast-2:123456789012:repository/ballot-result" }
}

variables {
  admin_principal_arn = "arn:aws:iam::123456789012:role/ballot-admin"
  admin_cidrs         = ["203.0.113.10/32"]
}

run "private_nodes_and_restricted_api" {
  command = plan
  assert {
    condition     = length(aws_subnet.private) == 2 && length(toset([for subnet in aws_subnet.private : subnet.availability_zone])) == 2 && alltrue([for subnet in aws_subnet.public : !subnet.map_public_ip_on_launch])
    error_message = "Use two AZs without automatically assigning public IPs."
  }
  assert {
    condition     = toset(aws_eks_node_group.this.subnet_ids) == toset(aws_subnet.private[*].id)
    error_message = "Worker nodes must use only private subnets."
  }
  assert {
    condition     = aws_eks_cluster.this.vpc_config[0].endpoint_private_access && toset(aws_eks_cluster.this.vpc_config[0].public_access_cidrs) == toset(var.admin_cidrs)
    error_message = "The EKS API must retain private access and restrict public access to admin CIDRs."
  }
  assert {
    condition     = aws_eks_cluster.this.access_config[0].authentication_mode == "API" && !aws_eks_cluster.this.access_config[0].bootstrap_cluster_creator_admin_permissions && aws_eks_access_entry.admin.principal_arn == var.admin_principal_arn
    error_message = "Use an explicit EKS access entry for the administrator."
  }
  assert {
    condition     = aws_launch_template.nodes.metadata_options[0].http_tokens == "required" && aws_launch_template.nodes.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "Ordinary Pods must not inherit EC2 node credentials through IMDS."
  }
}

run "ecr_scoped_ci_and_storage_identity" {
  command = plan
  assert {
    condition     = toset(keys(aws_ecr_repository.app)) == toset(["vote", "worker", "result"]) && alltrue([for repository in aws_ecr_repository.app : !repository.force_delete])
    error_message = "Retain the three application repositories and protect their images during destroy."
  }
  assert {
    condition     = alltrue([for policy in aws_ecr_lifecycle_policy.app : jsondecode(policy.policy).rules[0].selection.tagStatus == "untagged"])
    error_message = "Do not expire tagged releases needed by Git revert."
  }
  assert {
    condition     = jsondecode(aws_iam_role.github.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == var.github_oidc_subject && jsondecode(aws_iam_role.github.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:aud"] == "sts.amazonaws.com"
    error_message = "GitHub OIDC trust must match the exact main subject and STS audience."
  }
  assert {
    condition     = toset(jsondecode(aws_iam_role_policy.github.policy).Statement[1].Resource) == toset([for repository in aws_ecr_repository.app : repository.arn]) && !contains(jsondecode(aws_iam_role_policy.github.policy).Statement[1].Resource, "*") && alltrue([for statement in jsondecode(aws_iam_role_policy.github.policy).Statement : alltrue([for action in statement.Action : startswith(action, "ecr:")])])
    error_message = "CI may access only ECR, with repository operations scoped to these three repositories."
  }
  assert {
    condition     = length(aws_eks_addon.after_nodes["aws-ebs-csi-driver"].pod_identity_association) == 1 && jsondecode(aws_iam_role.ebs.assume_role_policy).Statement[0].Condition.StringEquals["aws:RequestTag/kubernetes-service-account"] == "ebs-csi-controller-sa"
    error_message = "EBS CSI must have a service-account-scoped Pod Identity."
  }
}

run "reuse_existing_github_provider" {
  command = plan
  variables {
    existing_github_oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  }
  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0 && jsondecode(aws_iam_role.github.assume_role_policy).Statement[0].Principal.Federated == var.existing_github_oidc_provider_arn
    error_message = "Reuse the existing account-wide GitHub provider instead of creating a duplicate."
  }
}

run "reject_internet_wide_api" {
  command = plan
  variables {
    admin_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.admin_cidrs]
}

run "reject_sts_session_as_admin" {
  command = plan
  variables {
    admin_principal_arn = "arn:aws:sts::123456789012:assumed-role/ballot-admin/session"
  }
  expect_failures = [var.admin_principal_arn]
}

run "reject_wildcard_github_subject" {
  command = plan
  variables {
    github_oidc_subject = "repo:NTQuang13/*:ref:refs/heads/main"
  }
  expect_failures = [var.github_oidc_subject]
}

run "reject_unrelated_oidc_provider" {
  command = plan
  variables {
    existing_github_oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/unrelated.example.com"
  }
  expect_failures = [var.existing_github_oidc_provider_arn]
}
