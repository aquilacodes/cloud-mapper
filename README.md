# AWS inventory mind map

A read-only bash script that lists what is provisioned in an AWS account (Mumbai, `ap-south-1`, plus global services) and turns it into an interactive mind map.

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
| `MAX`    | `25`         | Items listed per service before "...and N more" |

The second argument sets the output file: `./aws-inventory.sh prod my-file.md`.

## What it scans

**Global:** S3 buckets, CloudFront distributions, Route 53 hosted zones, IAM users and roles.

**Region:** EC2 instances, Session Manager nodes, Auto Scaling groups, Lambda, ECS clusters and their services, EKS, Elastic Beanstalk, ECR, non-default VPCs, NAT gateways, load balancers, API Gateway (REST and HTTP/WebSocket), ACM certificates, RDS and Aurora, DynamoDB, ElastiCache, OpenSearch, EFS, SQS, SNS, Kinesis, Step Functions, EventBridge rules, and Secrets Manager secret names (never their values).

Services with nothing in them are left out. If your role is not allowed to read a service, that service is skipped.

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

`*-inventory.md` and `*-mindmap.html` list your account's internal names and account ID. They are in `.gitignore`. Keep them inside your organization, and render the mind map locally rather than on a public website.
