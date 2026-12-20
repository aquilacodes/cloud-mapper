#!/usr/bin/env bash
# aws-inventory.sh - read-only inventory of an AWS account, written as a mind map.
#
# Usage:
#   aws sso login --profile prod
#   ./aws-inventory.sh prod            # scans Mumbai (ap-south-1) plus global services
#   npx markmap-cli prod-inventory.md -o prod-mindmap.html --no-open
#
# The script only makes describe / list / get calls: nothing in the account is changed.
# Works with the bash that ships with macOS (3.2) and with Linux bash.

set -uo pipefail

PROFILE="${1:-prod}"
OUT="${2:-${PROFILE}-inventory.md}"
MAX="${MAX:-25}"   # items listed per service before "...and N more"
export AWS_PROFILE="$PROFILE"
export AWS_PAGER=""

if ! ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null); then
  echo "Not logged in. Run: aws sso login --profile $PROFILE" >&2
  exit 1
fi

REGION="${REGION:-ap-south-1}"   # Mumbai

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# a ...  -> aws call in the region being scanned
a() { aws --region "$R" "$@"; }

# add "Label" <aws command whose --query returns one row per resource>
# Prints "- Label (count)" with one child per row. Prints nothing when empty.
add() {
  local label="$1"; shift
  local res n i=0
  res=$("$@" --output text 2>/dev/null | tr '\t' ' ' \
        | grep -v -e '^None$' -e '^[[:space:]]*$' | sed 's/^None /(no name) /')
  [ -z "$res" ] && return 0
  n=$(printf '%s\n' "$res" | wc -l | tr -d ' ')
  echo "- $label ($n)"
  while IFS= read -r line; do
    i=$((i+1))
    if [ "$i" -gt "$MAX" ]; then echo "  - ...and $((n-MAX)) more"; break; fi
    echo "  - $line"
  done <<EOF
$res
EOF
}

scan_region() {
  local R="$1"
  # Compute
  add "EC2 instances"        a ec2 describe-instances --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceId,InstanceType,State.Name]'
  add "Session Manager nodes" a ssm describe-instance-information --query 'InstanceInformationList[].[ComputerName,InstanceId,PlatformName,PingStatus]'
  add "Auto Scaling groups"  a autoscaling describe-auto-scaling-groups --query 'AutoScalingGroups[].[AutoScalingGroupName,MinSize,DesiredCapacity,MaxSize]'
  add "Lambda functions"     a lambda list-functions --query 'Functions[].[FunctionName,Runtime]'
  add "EKS clusters"         a eks list-clusters --query 'clusters[].[@]'
  add "Elastic Beanstalk envs" a elasticbeanstalk describe-environments --query 'Environments[?Status!=`Terminated`].[EnvironmentName,Status]'
  add "ECR repositories"     a ecr describe-repositories --query 'repositories[].[repositoryName]'

  # ECS: clusters with their services as children
  local clusters c
  clusters=$(a ecs list-clusters --query 'clusterArns[].[@]' --output text 2>/dev/null | grep -v '^None$')
  if [ -n "$clusters" ]; then
    echo "- ECS clusters ($(printf '%s\n' "$clusters" | wc -l | tr -d ' '))"
    for c in $clusters; do
      echo "  - ${c##*/}"
      a ecs list-services --cluster "$c" --query 'serviceArns[].[@]' --output text 2>/dev/null \
        | grep -v '^None$' | sed 's#.*/#    - #'
    done
  fi

  # Networking
  add "VPCs (non-default)"   a ec2 describe-vpcs --filters Name=is-default,Values=false --query 'Vpcs[].[Tags[?Key==`Name`]|[0].Value,VpcId,CidrBlock]'
  add "NAT gateways"         a ec2 describe-nat-gateways --filter Name=state,Values=available --query 'NatGateways[].[NatGatewayId,VpcId]'
  add "Load balancers"       a elbv2 describe-load-balancers --query 'LoadBalancers[].[LoadBalancerName,Type,Scheme]'
  add "API Gateway REST APIs" a apigateway get-rest-apis --query 'items[].[name,id]'
  add "API Gateway HTTP/WS APIs" a apigatewayv2 get-apis --query 'Items[].[Name,ProtocolType]'
  add "ACM certificates"     a acm list-certificates --query 'CertificateSummaryList[].[DomainName,Status]'

  # Data
  add "RDS instances"        a rds describe-db-instances --query 'DBInstances[].[DBInstanceIdentifier,Engine,DBInstanceClass]'
  add "RDS / Aurora clusters" a rds describe-db-clusters --query 'DBClusters[].[DBClusterIdentifier,Engine]'
  add "DynamoDB tables"      a dynamodb list-tables --query 'TableNames[].[@]'
  add "ElastiCache clusters" a elasticache describe-cache-clusters --query 'CacheClusters[].[CacheClusterId,Engine,CacheNodeType]'
  add "OpenSearch domains"   a opensearch list-domain-names --query 'DomainNames[].[DomainName]'
  add "EFS file systems"     a efs describe-file-systems --query 'FileSystems[].[Name,FileSystemId]'

  # Messaging and integration
  add "SQS queues"           a sqs list-queues --query 'QueueUrls[].[@]'
  add "SNS topics"           a sns list-topics --query 'Topics[].[TopicArn]'
  add "Kinesis streams"      a kinesis list-streams --query 'StreamNames[].[@]'
  add "Step Functions"       a stepfunctions list-state-machines --query 'stateMachines[].[name]'
  add "EventBridge rules"    a events list-rules --query 'Rules[].[Name,State]'

  # Management
  add "Secrets (names only)" a secretsmanager list-secrets --query 'SecretList[].[Name]'
}

scan_global() {
  local R="us-east-1"
  add "S3 buckets"           aws s3api list-buckets --query 'Buckets[].[Name]'
  add "CloudFront distributions" a cloudfront list-distributions --query 'DistributionList.Items[].[DomainName,Aliases.Items[0],Comment]'
  add "Route 53 hosted zones" aws route53 list-hosted-zones --query 'HostedZones[].[Name,Config.PrivateZone]'
  add "IAM users"            aws iam list-users --query 'Users[].[UserName]'
  add "IAM roles"            aws iam list-roles --query 'Roles[].[RoleName]'
}

echo "Account $ACCOUNT, profile $PROFILE, region $REGION" >&2
echo "Scanning global services and $REGION..." >&2
scan_global > "$TMP/_global.md" &
scan_region "$REGION" > "$TMP/region.md" &
wait

{
  cat <<EOF
---
markmap:
  initialExpandLevel: 2
---

# AWS $ACCOUNT ($PROFILE)

EOF
  echo "## Global"
  cat "$TMP/_global.md"; echo
  echo "## $REGION (Mumbai)"
  cat "$TMP/region.md"
} > "$OUT"

echo "Wrote $OUT" >&2
echo "Mind map: npx markmap-cli \"$OUT\" -o \"${OUT%.md}-mindmap.html\" --no-open" >&2
