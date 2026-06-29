variable "region" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "openshift_version" {
  type = string
}

variable "vpc_cidr_block" {
  type = string
}

variable "availability_zones" {
  type = list(string)
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "account_role_prefix" {
  type = string
}

variable "operator_role_prefix" {
  type = string
}

variable "path" {
  type    = string
  default = "/"
}

variable "aws_billing_account_id" {
  type    = string
  default = null
}

variable "tags" {
  type    = map(string)
  default = {}
}