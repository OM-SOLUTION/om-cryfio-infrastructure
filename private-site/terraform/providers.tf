# Connects Terraform to the k3s cluster through the kubeconfig named in the plan's merged config
# (build/<profile>/config.yaml). State is local and kept per plan: run `terraform init` with
#   -backend-config=path=../../state/<profile>/private-site.tfstate
# The `external` provider runs `sops decrypt` to read the encrypted secrets (secrets.tf); sops, jq and the age key
# must be available to the user running Terraform.
terraform {
  required_version = ">= 1.10"
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
    external = {
      source  = "hashicorp/external"
      version = "2.4.2"
    }
  }
  backend "local" {}
}

locals {
  cfg        = yamldecode(file(var.config_file))
  kubeconfig = pathexpand(local.cfg.private_site.kubeconfig)
}

provider "kubernetes" {
  config_path = local.kubeconfig
}

provider "helm" {
  kubernetes = {
    config_path = local.kubeconfig
  }
}
