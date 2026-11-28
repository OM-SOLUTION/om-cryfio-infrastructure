# Inputs of this stack. Everything else (domain, versions, TLS mode, kubeconfig) is read from the plan's merged
# config file, so there is one source of settings.
variable "config_file" {
  description = "The plan's merged config, written by `make plan PROFILE=<name>` (build/<profile>/config.yaml)."
  type        = string
}

variable "charts_dir" {
  description = "Folder holding the pinned third-party chart archives (build/charts), checked against their official index digests."
  type        = string
}
