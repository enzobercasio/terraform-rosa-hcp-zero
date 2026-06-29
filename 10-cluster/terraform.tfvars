region                 = "ap-southeast-1"
cluster_name           = "lsb-hcp-ze"
openshift_version      = "4.20.25"
vpc_cidr_block         = "10.0.0.0/16"
availability_zones     = ["ap-southeast-1a", "ap-southeast-1b", "ap-southeast-1c"]
private_subnet_ids     = ["subnet-0124f3be859671f", "subnet-0e32372b028fb8c", "subnet-05d8e45858caf08"]
account_role_prefix    = "lsb-hcp-ze-acct"
operator_role_prefix   = "lsb-hcp-ze-op"
aws_billing_account_id = "123456789"
tags = {
  owner = "platform"
  env   = "prod"
}