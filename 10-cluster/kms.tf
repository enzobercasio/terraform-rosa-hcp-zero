locals {
  installer_arn = module.account_roles.account_roles_arn["HCP-ROSA-Installer"]

  # Map each operator-role ARN to its role name (everything after ":role/"),
  # then strip the operator_role_prefix to get a stable short key.
  op = {
    for arn in module.operator_roles.operator_roles_arn :
    trimprefix(regex(":role/(.+)$", arn)[0], "${var.operator_role_prefix}-") => arn
  }
}

resource "aws_kms_key" "etcd" {
  description             = "${var.cluster_name} etcd CMK"
  deletion_window_in_days = 30
  enable_key_rotation     = true
}

resource "aws_kms_key" "storage" {
  description             = "${var.cluster_name} worker EBS CMK"
  deletion_window_in_days = 30
  enable_key_rotation     = true
}

data "aws_iam_policy_document" "cmk" {
  statement {
    sid       = "EnableIAMUserPermissions"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "InstallerPermissions"
    effect    = "Allow"
    actions   = ["kms:CreateGrant", "kms:DescribeKey", "kms:GenerateDataKeyWithoutPlaintext"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = [local.installer_arn]
    }
  }

  statement {
    sid       = "KubeControllerManagerPermissions"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = [local.op["kube-system-kube-controller-manager"]]
    }
  }

  statement {
    sid       = "KMSProviderPermissions"
    effect    = "Allow"
    actions   = ["kms:Encrypt", "kms:Decrypt", "kms:DescribeKey"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = [local.op["kube-system-kms-provider"]]
    }
  }

  statement {
    sid       = "NodeManagerPermissions"
    effect    = "Allow"
    actions   = ["kms:DescribeKey", "kms:GenerateDataKeyWithoutPlaintext", "kms:CreateGrant"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = [local.op["kube-system-capa-controller-manager"]]
    }
  }
}

resource "aws_kms_key_policy" "etcd" {
  key_id = aws_kms_key.etcd.id
  policy = data.aws_iam_policy_document.cmk.json
}

resource "aws_kms_key_policy" "storage" {
  key_id = aws_kms_key.storage.id
  policy = data.aws_iam_policy_document.cmk.json
}