# ROSA HCP Zero-Egress — Terraform Install Guide

End-to-end walkthrough for deploying a **ROSA HCP (Hosted Control Plane)** cluster in zero-egress mode using Terraform.
The cluster runs in a fully private VPC with no internet gateway. All traffic flows through VPC interface/gateway endpoints.

```
00-vpc/zero-egress/      # step 1 — VPC + private subnets + VPC endpoints
01-checks/prereq.sh      # step 2 — full prerequisite check (including VPC/endpoint sections)
10-cluster/              # step 3 — IAM roles, OIDC, KMS, ROSA HCP cluster
02-connect/access.sh     # optional — Windows jump host for private API access
01-checks/health.sh      # step 4 — post-install health check
```

---

## Prerequisites

### Required tools (minimum versions)

| Tool        | Minimum version | Install reference |
|-------------|-----------------|-------------------|
| `terraform` | 1.5.7           | [developer.hashicorp.com](https://developer.hashicorp.com/terraform/install) |
| `rosa`      | 1.2.45          | [console.redhat.com/openshift/downloads](https://console.redhat.com/openshift/downloads) |
| `aws`       | 2.0.0           | [docs.aws.amazon.com/cli](https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html) |
| `oc`        | 4.17.0          | [mirror.openshift.com](https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/) |
| `jq`        | any             | `brew install jq` / `apt install jq` |

### AWS account requirements

- Standard vCPU (On-Demand) quota `L-1216C47A` must be **≥ 100** in the target region.
- `AWSServiceRoleForElasticLoadBalancing` service-linked role must exist.
- ROSA must be **enabled** in the AWS Console (ROSA → Get started).
- `ocm-role` and `user-role` must be **linked** in OCM.

### Authentication

```bash
# 1. AWS credentials
aws configure                      # or export AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY

# 2. Red Hat / OCM token (get from https://console.redhat.com/openshift/token)
rosa login --token="<your-token>"

# 3. RHCS Terraform provider token (same offline token)
export RHCS_TOKEN="<your-token>"
```

---

## Step 1 — Provision the VPC

Creates a private VPC with three subnets (one per AZ) and all VPC endpoints required for zero-egress:
`ecr.api`, `ecr.dkr`, `sts`, `kms`, `ec2` (Interface) and `s3` (Gateway).

The VPC must exist before running the full prerequisite check so that sections C (VPC/subnets/DNS) and D (VPC endpoints) can be verified.

```bash
cd lab/terraform-cluster/00-vpc/zero-egress
```

Copy the sample vars file and edit it:

```bash
cp sample.tfvars terraform.tfvars
```

`terraform.tfvars` example:

```hcl
region             = "ap-southeast-1"
vpc_cidr_block     = "10.0.0.0/16"
availability_zones = ["ap-southeast-1a", "ap-southeast-1b", "ap-southeast-1c"]
private_subnets    = ["10.0.0.0/24", "10.0.1.0/24", "10.0.2.0/24"]
cluster_name       = "myenv-hcp-ze"   # max 15 chars (VPC naming validation)
```

Apply:

```bash
terraform init
terraform plan -out vpc.tfplan
terraform apply vpc.tfplan
```

Capture the outputs — you will need them in the next steps:

```bash
terraform output vpc_id
terraform output private_subnet_ids
```

---

## Step 2 — Run the prerequisite check

With the VPC in place, run the full prerequisite check (sections A–F, including VPC and endpoint verification).
The script is read-only and safe to run repeatedly.

```bash
cd lab/terraform-cluster/01-checks
cp prereq.env prereq.env.local        # never commit credentials
```

Edit `prereq.env.local` with the VPC outputs from Step 1:

```bash
REGION="ap-southeast-1"
INSTALL_PATH="terraform"              # enables the Terraform version check

VPC_ID="<vpc_id from Step 1>"
EXPECTED_PRIVATE_SUBNETS="3"

ACCOUNT_ROLES_PREFIX="ManagedOpenShift"
OPERATOR_ROLES_PREFIX="<prefix>-op"  # e.g. myenv-hcp-ze-op
OIDC_ID=""                            # auto-derived if blank

CLUSTER_NAME="<your-cluster>"        # max 26 chars
MACHINE_CIDR="10.0.0.0/16"
AWS_SUBNET_IDS="<subnet-aaa>,<subnet-bbb>,<subnet-ccc>"   # from Step 1
```

Run the check:

```bash
./prereq.sh --config prereq.env.local --install-path terraform

# Run a single section only:
./prereq.sh --config prereq.env.local --section A   # Bastion & Tooling
./prereq.sh --config prereq.env.local --section B   # Red Hat & AWS Account
./prereq.sh --config prereq.env.local --section C   # VPC, subnets, DNS
./prereq.sh --config prereq.env.local --section D   # VPC endpoints
./prereq.sh --config prereq.env.local --section E   # IAM / OIDC

# Save a CSV report:
./prereq.sh --config prereq.env.local --report prereq-report.csv
```

**All FAILs must be resolved before proceeding.** MANUAL and WARN items need human review but do not block the script exit code.

Exit codes: `0` = no failures, `1` = one or more FAIL items.

---

## Step 3 — Install the ROSA HCP Cluster

Creates account-wide STS roles, an OIDC config + provider, operator roles, customer-managed KMS keys (for etcd and worker EBS), and the ROSA HCP cluster itself.

```bash
cd lab/terraform-cluster/10-cluster
```

Edit `terraform.tfvars` with values from Steps 1 and 2:

```hcl
region                 = "ap-southeast-1"
cluster_name           = "myenv-hcp-ze"
openshift_version      = "4.20.25"
vpc_cidr_block         = "10.0.0.0/16"
availability_zones     = ["ap-southeast-1a", "ap-southeast-1b", "ap-southeast-1c"]

# Paste the subnet IDs from Step 1
private_subnet_ids     = ["subnet-aaa", "subnet-bbb", "subnet-ccc"]

account_role_prefix    = "myenv-hcp-ze-acct"
operator_role_prefix   = "myenv-hcp-ze-op"
aws_billing_account_id = "<your-aws-account-id>"

tags = {
  owner = "platform"
  env   = "prod"
}
```

The `RHCS_TOKEN` environment variable must be set (see Prerequisites → Authentication).

Apply:

```bash
terraform init
terraform plan -out rosa-hcp-ze-kms.tfplan
terraform apply rosa-hcp-ze-kms.tfplan
```

Cluster provisioning typically takes **15–25 minutes**. Monitor progress:

```bash
rosa describe cluster -c myenv-hcp-ze
rosa logs install -c myenv-hcp-ze --watch
```

Wait until the state is `ready` before proceeding.

---

## Step 4 (Optional) — Connect via Windows Jump Host

Because the cluster API is private, you need a host inside the VPC to run `oc` and `rosa` commands.
`02-connect/access.sh` provisions a private Windows Server 2022 instance reachable only via AWS Systems Manager (no inbound ports, no public IP).

```bash
cd lab/terraform-cluster/02-connect
```

Stage the CLI installers in S3 first (zero-egress — no internet from the jump host):

```
s3://<your-bucket>/rosa-cli/AWSCLIV2.msi
s3://<your-bucket>/rosa-cli/openshift-client-windows.zip
s3://<your-bucket>/rosa-cli/rosa-windows.zip
```

Launch the jump host:

```bash
export REGION="ap-southeast-1"
export CLUSTER_NAME="myenv-hcp-ze"     # auto-discovers VPC + subnet
export INSTALL_SOURCE="s3"
export INSTALL_BUCKET="<your-bucket>"

./access.sh up
```

Check status (bootstrap takes ~5–8 minutes):

```bash
./access.sh status
```

Open an RDP tunnel to `localhost:13389`:

```bash
./access.sh connect   # blocks while tunnel is open
```

Get the Administrator password (requires the `.pem` key file):

```bash
./access.sh password
```

RDP to `localhost:13389` as `Administrator`. The CLIs (`aws`, `oc`, `rosa`) are on the system PATH.

Tear down when done:

```bash
./access.sh down           # terminate only
./access.sh down --purge   # terminate + remove SG / IAM role / key pair
```

---

## Step 5 — Log in to the cluster

From the jump host (or any host with private access to the API):

```bash
# Get the cluster API URL
rosa describe cluster -c myenv-hcp-ze | grep "API URL"

# Create a cluster-admin user
rosa create admin -c myenv-hcp-ze

# Log in with oc
oc login <API_URL> --username cluster-admin --password <generated-password>
```

---

## Step 6 — Post-install health check

Validates cluster state, nodes, cluster operators, zero-egress posture, ingress, and storage.
The script is read-only by default; pass `--smoke-test` to also exercise dynamic PVC provisioning.

```bash
cd lab/terraform-cluster/01-checks
cp health.env health.env.local
```

Edit `health.env.local`:

```bash
CLUSTER_NAME="myenv-hcp-ze"
REGION="ap-southeast-1"
EXPECTED_WORKERS="3"
EXPECTED_INSTANCE_TYPE="m5.2xlarge"
ECR_MIRROR_MATCH="dkr.ecr.ap-southeast-1.amazonaws.com"
CORE_NS_PREFIX="openshift-"
SMOKE_TIMEOUT="60"
```

Run the check:

```bash
./health.sh --config health.env.local

# Targeted sections:
./health.sh --config health.env.local --section E   # Zero-Egress Integrity only
./health.sh --config health.env.local --section C   # Nodes & Machine Pools only

# With the optional PVC smoke test:
./health.sh --config health.env.local --smoke-test

# Save a CSV report:
./health.sh --config health.env.local --report health-report.csv
```

### Health check sections

| Section | What it verifies |
|---------|-----------------|
| A       | `oc` and `rosa` login, API server `/healthz` |
| B       | Cluster state = `ready`, HCP confirmed, ClusterVersion healthy |
| C       | All nodes Ready, worker count, instance type, no resource pressure |
| D       | All cluster operators Available and not Degraded |
| E       | `zero_egress=true` property, private API listener, ECR image mirror, no image-pull failures |
| F       | Ingress controller pods, console route, identity provider, no CrashLoopBackOff core pods |
| G       | Default StorageClass, EBS CSI driver pods, optional PVC smoke test |

Exit codes: `0` = no failures, `1` = one or more FAIL items.

---

## Teardown

To destroy all resources in reverse order:

```bash
# 1. Cluster + roles + KMS
cd lab/terraform-cluster/10-cluster
terraform destroy

# 2. VPC + endpoints
cd ../00-vpc/zero-egress
terraform destroy
```

---

## Directory reference

```
lab/terraform-cluster/
├── 00-vpc/zero-egress/     Terraform — VPC, private subnets, VPC endpoints
│   ├── main.tf             VPC module + endpoint resources
│   ├── variables.tf        region, AZs, subnet CIDRs, cluster_name
│   ├── outputs.tf          vpc_id, private_subnet_ids
│   ├── provider.tf         AWS provider + version constraints
│   └── sample.tfvars       copy to terraform.tfvars and edit
├── 01-checks/
│   ├── prereq.sh           Pre-install prerequisite checker (sections A-F)
│   ├── prereq.env          Default config for prereq.sh
│   ├── health.sh           Post-install health checker (sections A-G)
│   └── health.env          Default config for health.sh
├── 02-connect/
│   └── access.sh           Windows jump host (SSM) for private API access
└── 10-cluster/
    ├── main.tf             rosa_hcp module — cluster definition
    ├── roles.tf            account-roles, OIDC, operator-roles modules
    ├── kms.tf              KMS keys (etcd + EBS) + key policies
    ├── variables.tf        all cluster variables
    ├── versions.tf         provider version constraints + RHCS_TOKEN config
    └── terraform.tfvars    your cluster-specific values (do not commit secrets)
```
