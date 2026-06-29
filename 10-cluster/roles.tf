module "account_roles" {
  source  = "terraform-redhat/rosa-hcp/rhcs//modules/account-iam-resources"
  version = "~> 1.7"

  account_role_prefix = var.account_role_prefix
  path                = var.path
  tags                = var.tags
}

module "oidc" {
  source  = "terraform-redhat/rosa-hcp/rhcs//modules/oidc-config-and-provider"
  version = "~> 1.7"

  managed = true
}

module "operator_roles" {
  source  = "terraform-redhat/rosa-hcp/rhcs//modules/operator-roles"
  version = "~> 1.7"

  operator_role_prefix = var.operator_role_prefix
  oidc_endpoint_url    = module.oidc.oidc_endpoint_url
  path                 = var.path
  tags                 = var.tags
}