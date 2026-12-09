variable "region" {
  type    = string
  default = "ap-southeast-2"
}

variable "cluster_name" {
  type    = string
  default = "ballot-eks"
  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{0,52}$", var.cluster_name))
    error_message = "Use 1-53 letters, digits, hyphens or underscores, starting with a letter or digit; IAM role names include this prefix."
  }
}

variable "kubernetes_version" {
  type    = string
  default = "1.37"
}

variable "admin_principal_arn" {
  description = "IAM user/role ARN that will administer Kubernetes; never an STS session ARN."
  type        = string
  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:(user|role)/.+$", var.admin_principal_arn))
    error_message = "Use an IAM user or role ARN."
  }
}

variable "admin_cidrs" {
  description = "Public IPv4 CIDRs allowed to reach the EKS API; usually your current IP/32."
  type        = list(string)
  validation {
    condition = length(var.admin_cidrs) > 0 && alltrue([
      for cidr in var.admin_cidrs : can(cidrnetmask(cidr)) && try(tonumber(split("/", cidr)[1]) >= 24, false)
    ])
    error_message = "Supply IPv4 CIDRs with prefix /24 or narrower; do not expose the API to the Internet."
  }
}

variable "node_instance_type" {
  type    = string
  default = "m7i-flex.large"
}

variable "github_oidc_subject" {
  description = "Exact GitHub OIDC sub for app main; newer repos include immutable owner/repo IDs."
  type        = string
  default     = "repo:NTQuang13@180521235/ballot-app@1488823375:ref:refs/heads/main"
  validation {
    condition     = startswith(var.github_oidc_subject, "repo:") && endswith(var.github_oidc_subject, ":ref:refs/heads/main") && !strcontains(var.github_oidc_subject, "*")
    error_message = "Restrict the exact subject to main without wildcards."
  }
}

variable "existing_github_oidc_provider_arn" {
  description = "Set if token.actions.githubusercontent.com already exists in this AWS account."
  type        = string
  default     = null
  validation {
    condition     = var.existing_github_oidc_provider_arn == null || can(regex("^arn:aws:iam::[0-9]{12}:oidc-provider/token\\.actions\\.githubusercontent\\.com$", var.existing_github_oidc_provider_arn))
    error_message = "Use the IAM OIDC provider ARN for token.actions.githubusercontent.com, or null to create it."
  }
}
