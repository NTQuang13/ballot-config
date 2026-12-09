#!/usr/bin/env bash
# Bootstrap ECR from the previously tested public GHCR images.
set -euo pipefail

if [[ $# -ne 1 || ! "$1" =~ ^sha-[a-f0-9]{40}-[0-9]+-[0-9]+$ ]]; then
  echo "Usage: bash scripts/seed-ecr.sh sha-<commit>-<run-id>-<attempt>" >&2
  exit 1
fi

image_tag="$1"
config_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
registry="$(terraform -chdir="$config_root/terraform/eks" output -raw ecr_registry)"
region="$(terraform -chdir="$config_root/terraform/eks" output -raw region)"
account="$(aws sts get-caller-identity --query Account --output text)"
if [[ "$registry" != "$account.dkr.ecr.$region.amazonaws.com" ]]; then
  echo "Current AWS account does not match Terraform ECR registry." >&2
  exit 1
fi

docker_auth_dir="$(mktemp -d)"
trap 'rm -rf -- "$docker_auth_dir"' EXIT
# --config hides Docker Desktop's selected context; preserve its daemon endpoint.
docker_host="${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}"
docker_command=(docker --host "$docker_host" --config "$docker_auth_dir")
aws ecr get-login-password --region "$region" |
  "${docker_command[@]}" login --username AWS --password-stdin "$registry"

for service in vote worker result; do
  source_image="ghcr.io/ntquang13/ballot-$service:$image_tag"
  target_image="$registry/ballot-$service:$image_tag"
  "${docker_command[@]}" pull --platform linux/amd64 "$source_image"
  "${docker_command[@]}" tag "$source_image" "$target_image"
  "${docker_command[@]}" push "$target_image"
done
