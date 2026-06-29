module "rosa_hcp" {
  source  = "terraform-redhat/rosa-hcp/rhcs"
  version = "~> 1.7"

  cluster_name           = var.cluster_name
  openshift_version      = var.openshift_version
  machine_cidr           = var.vpc_cidr_block
  aws_availability_zones = var.availability_zones
  aws_subnet_ids         = var.private_subnet_ids
  replicas               = length(var.private_subnet_ids)
  aws_billing_account_id = var.aws_billing_account_id

  # --- consume pre-created roles + OIDC ---
  create_account_roles  = false
  create_operator_roles = false
  create_oidc           = false
  account_role_prefix   = var.account_role_prefix
  operator_role_prefix  = var.operator_role_prefix
  path                  = var.path
  oidc_config_id        = module.oidc.oidc_config_id
  oidc_endpoint_url     = module.oidc.oidc_endpoint_url

  # --- egress zero ---
  private = true
  properties = {
    rosa_creator_arn = data.aws_caller_identity.current.arn
    zero_egress      = "true"
  }

  # --- customer-managed KMS ---
  kms_key_arn      = aws_kms_key.storage.arn
  etcd_encryption  = true
  etcd_kms_key_arn = aws_kms_key.etcd.arn

  tags = var.tags

  depends_on = [
    module.account_roles,
    module.operator_roles
  ]
}