# AWS inventory mind map

Read-only scripts that show what is provisioned in an AWS account (Mumbai, `ap-south-1`, plus global services):

- `aws-inventory.sh` lists every resource and turns the list into an interactive mind map.
- `aws-network-map.py` draws the network topology: VPCs, subnets, gateways and how traffic is routed.

Every call it makes is a `describe`, `list` or `get`: nothing in the account is changed.

## Requirements

- AWS CLI v2, signed in through IAM Identity Center (SSO)
- bash (the version that ships with macOS works)
- Node.js, only for drawing the mind map

## Usage

```bash
aws sso login --profile prod
./aws-inventory.sh prod                 # writes prod-inventory.md
npx markmap-cli prod-inventory.md -o prod-mindmap.html --no-open
open prod-mindmap.html                  # Linux: xdg-open
```

Options, set as environment variables:

| Variable | Default      | Meaning                                         |
|----------|--------------|-------------------------------------------------|
| `REGION` | `ap-south-1` | Region to scan                                  |
| `JOBS`   | `10`         | AWS calls running at the same time               |

The second argument sets the output file: `./aws-inventory.sh prod my-file.md`.

## What it scans

Every resource is listed; nothing is cut off with "...and N more".

1. **Service by service.** About 160 kinds of resource in the region, grouped as compute, containers, storage (S3, EBS volumes and snapshots, EFS, FSx, Backup), databases, networking, messaging, analytics and machine learning, security, monitoring and developer tools. Secrets and parameters are listed by name only, never their values.
2. **Anything else.** Two AWS-wide indexes, the tagging API and Resource Explorer, are checked for resources in the region that step 1 did not cover. These appear under **Other resources**. The tagging API can include resources that were deleted recently.
3. **Global services.** CloudFront, Route 53, IAM, CloudFront certificates and WAF, and S3 buckets in other regions.

CloudFormation stacks and costs are not included.

**Could not be read** in the mind map lists every call that failed and why, for example `no permission`. A service that appears in neither place has nothing in it, or was never switched on.

Resource Explorer finds untagged resources in services the script does not know about. If it is not set up in the account, the script says so under **Could not be read**, and an administrator can turn it on for free.

## Network topology

`aws-network-map.py` draws the region's network as a diagram, using only EC2 `describe-*` calls.

```bash
python3 aws-network-map.py --profile prod      # writes prod-network.html and prod-network.mmd
open prod-network.html                         # Linux: xdg-open
```

The page shows:

- each VPC, with its subnets grouped as **public** (route to an internet gateway), **private** (internet through a NAT gateway) or **isolated** (no internet route)
- what runs in each subnet (EC2 instances, load balancers, RDS, ECS tasks, Lambda, ElastiCache, EFS...), found from its network interfaces, and how many public IPs it has
- arrows for where each subnet's route table sends traffic, labelled with the destinations: internet and NAT gateways, VPC endpoints, peering, transit gateways, VPNs, and dead (blackhole) routes
- a table of security groups that accept inbound traffic from the whole internet, with anything other than HTTP/HTTPS highlighted

Options: `--region` (default `ap-south-1`), `--out` (file name prefix), `--include-unused-default-vpc`.

Needs Python 3.8 or later (standard library only). The page loads the Mermaid library from cdn.jsdelivr.net to draw the diagram; `prod-network.mmd` can also be rendered offline with `npx @mermaid-js/mermaid-cli -i prod-network.mmd -o prod-network.svg`.

## Exploring by hand

```bash
aws sso login --profile prod
export AWS_PROFILE=prod
aws configure set region ap-south-1 --profile prod   # local config only
aws sts get-caller-identity                          # which account and role you are using
```

Each service follows the same pattern: `aws <service> describe-...` or `list-...`, with `--query` to choose fields and `--output table` to make it readable.

```bash
aws ec2 describe-instances \
  --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name]' \
  --output table
```

## Do not commit the output

`*-inventory.md`, `*-mindmap.html` and the `*-network.*` files list your account's internal names, IP ranges and account ID. They are in `.gitignore`. Keep them inside your organization, and render the mind map locally rather than on a public website.
