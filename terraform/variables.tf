variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Name prefix for every resource"
  type        = string
  default     = "linux-ops-lab"
}

variable "instance_type" {
  description = "EC2 instance type. Prometheus + Grafana need about 2 GB of RAM"
  type        = string
  default     = "t3.small"
}

variable "root_volume_gb" {
  description = "Root disk size in GB"
  type        = number
  default     = 20
}

variable "ssh_public_key" {
  description = "Public key for the bootstrap user (ubuntu). Ansible then creates the real admin users"
  type        = string
}

variable "admin_cidrs" {
  description = "CIDR blocks allowed to reach SSH, for example your home IP as x.x.x.x/32"
  type        = list(string)

  validation {
    condition     = length(var.admin_cidrs) > 0 && !contains(var.admin_cidrs, "0.0.0.0/0")
    error_message = "Set at least one admin CIDR, and never 0.0.0.0/0: SSH must not be open to the internet."
  }
}
