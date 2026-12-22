#!/usr/bin/env bash
# aws-inventory.sh - read-only inventory of an AWS account, written as a mind map.
#
# Usage:
#   aws sso login --profile prod
#   ./aws-inventory.sh prod            # scans Mumbai (ap-south-1) plus global services
#   npx markmap-cli prod-inventory.md -o prod-mindmap.html --no-open
#
# How it finds things:
#   1. It asks each service listed below for everything it has.
#   2. It then asks two AWS-wide indexes (the tagging API and Resource Explorer) for
#      anything else in the region, and lists what step 1 did not cover.
#   Calls that fail are listed in the mind map under "Could not be read", so a missing
#   permission never looks like "nothing there".
#
# The script only makes describe / list / get calls: nothing in the account is changed.
# Works with the bash that ships with macOS (3.2) and with Linux bash.

set -uo pipefail

PROFILE="${1:-prod}"
OUT="${2:-${PROFILE}-inventory.md}"
REGION="${REGION:-ap-south-1}"   # Mumbai
JOBS="${JOBS:-10}"               # AWS calls running at the same time
export AWS_PROFILE="$PROFILE"
export AWS_PAGER=""
export AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=6

if ! ACCOUNT=$(aws sts get-caller-identity --region "$REGION" --query Account --output text); then
  echo "Could not sign in. Run: aws sso login --profile $PROFILE" >&2
  exit 1
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
N=0
R="$REGION"

# ---------- helpers ----------

next_file() { N=$((N+1)); F="$TMP/$(printf '%04d' "$N")"; }

throttle() {
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 0.1; done
}

section() { next_file; echo "$1" > "$F.section"; }

# Tab-separated CLI output -> "name · id · type". Shortens ARNs, drops empty fields,
# and escapes characters that Markdown would otherwise treat as formatting.
fmt() {
  awk -F'\t' '
    /^[[:space:]]*$/ || $0 == "None" { next }
    { out = ""
      for (i = 1; i <= NF; i++) {
        v = $i
        if (v == "None" || v == "") { if (i == 1 && NF > 1) v = "(no name)"; else continue }
        if (v ~ /^arn:aws/) { sub(/^arn:[^:]*:[^:]*:[^:]*:[^:]*:/, "", v); sub(/^.*[\/]/, "", v) }
        if (v ~ /^https:\/\/sqs\./) sub(/^.*\//, "", v)
        out = out (out == "" ? "" : " · ") v
      }
      print out }' | sed -e 's/[][\\`*_<>~$]/\\&/g'
}

# log_error "Label" stderr-file
log_error() {
  local msg
  msg=$(grep -v '^[[:space:]]*$' "$2" | tail -1)
  case "$msg" in
    # The service was never switched on, so it has nothing to list
    *"not subscribed"*|*"is not enabled"*|*SubscriptionRequired*|*OptInRequired*|*AWSOrganizationsNotInUse*) return 0 ;;
    *AccessDenied*|*UnauthorizedOperation*|*"not authorized"*|*AuthorizationError*) msg="no permission" ;;
    *"Invalid choice"*|*"argument operation"*|*"argument command"*) msg="needs a newer AWS CLI" ;;
  esac
  printf '%s\t%s\n' "$1" "$(printf '%s' "$msg" | cut -c1-160)" >> "$F.err"
}

# q "Label" "arn-types" 'query' <service> <operation> [args]
# Lists one kind of resource. "arn-types" (service:type, comma separated) records what the
# call covers, so that the AWS-wide lookup at the end does not list it a second time.
q() { next_file; throttle; run_q "$@" & }
run_q() {
  local label="$1" covers="$2" query="$3" n; shift 3
  if aws "$@" --region "$R" --query "$query" --output text > "$F.raw" 2> "$F.stderr"; then
    printf '%s\n' "$covers" | tr ',' '\n' > "$F.cov"
  else
    log_error "$label" "$F.stderr"
  fi
  fmt < "$F.raw" | sort -f > "$F.rows"
  n=$(wc -l < "$F.rows" | tr -d ' ')
  echo "$n" > "$F.n"
  [ "$n" -eq 0 ] && return 0
  { echo "- $label ($n)"; sed 's/^/  - /' "$F.rows"; } > "$F.md"
}

# tree "Label" "arn-types" 'query' "<service> <operation>" [ "Child label" 'query' "<command with {}>" ]...
# Like q, with children under each item. {} is replaced by the first column of the parent.
tree() { next_file; throttle; run_tree "$@" & }
run_tree() {
  local label="$1" covers="$2" query="$3" cmd="$4" n total key row; shift 4
  # shellcheck disable=SC2086
  if ! aws $cmd --region "$R" --query "$query" --output text > "$F.raw" 2> "$F.stderr"; then
    log_error "$label" "$F.stderr"; return 0
  fi
  printf '%s\n' "$covers" | tr ',' '\n' > "$F.cov"
  grep -v -e '^None$' -e '^[[:space:]]*$' "$F.raw" | sort -f > "$F.parents"
  n=$(wc -l < "$F.parents" | tr -d ' ')
  total=$n
  if [ "$n" -gt 0 ]; then
    echo "- $label ($n)" > "$F.md"
    while IFS= read -r row; do
      key=$(printf '%s' "$row" | cut -f1)
      printf '%s\n' "$row" | fmt | sed 's/^/  - /' >> "$F.md"
      local i=1 clabel cquery ccmd c
      while [ "$i" -lt "$#" ]; do
        clabel="${!i}"; i=$((i+1)); cquery="${!i}"; i=$((i+1)); ccmd="${!i}"; i=$((i+1))
        # shellcheck disable=SC2086
        aws ${ccmd//\{\}/$key} --region "$R" --query "$cquery" --output text \
          > "$F.craw" 2> "$F.stderr" < /dev/null || { log_error "$label: $clabel" "$F.stderr"; rm -f "$F.cov"; }
        fmt < "$F.craw" | sort -f > "$F.crows"
        c=$(wc -l < "$F.crows" | tr -d ' ')
        [ "$c" -eq 0 ] && continue
        total=$((total+c))
        { echo "    - $clabel ($c)"; sed 's/^/      - /' "$F.crows"; } >> "$F.md"
      done
    done < "$F.parents"
  fi
  echo "$total" > "$F.n"
}

# Prints "region<TAB>bucket" for one bucket
bucket_region() {
  local loc
  loc=$(aws s3api get-bucket-location --bucket "$1" --region "$REGION" \
          --query LocationConstraint --output text 2>/dev/null) || loc="unknown"
  [ "$loc" = "None" ] && loc="us-east-1"   # S3 reports us-east-1 as empty
  printf '%s\t%s\n' "$loc" "$1"
}

# S3 buckets, split into this region and everywhere else (one call lists all of them)
s3_buckets() {
  next_file; local here="$F"; next_file; OTHER_BUCKETS="$F"; F="$here"
  # --page-size makes S3 return each bucket's region; older CLIs do not have it
  if ! aws s3api list-buckets --region "$R" --page-size 1000 \
         --query 'Buckets[].[BucketRegion,Name]' --output text > "$F.raw" 2> "$F.stderr" \
     && ! aws s3api list-buckets --region "$R" --query 'Buckets[].[`null`,Name]' \
         --output text > "$F.raw" 2> "$F.stderr"; then
    log_error "S3 buckets" "$F.stderr"; return 0
  fi
  echo "s3" > "$F.cov"
  # Look the region up bucket by bucket where the list did not include it
  local i=0 region name
  mkdir "$F.loc"
  while IFS="$(printf '\t')" read -r region name; do
    [ -z "$name" ] && continue
    i=$((i+1))
    if [ "$region" = "None" ]; then
      throttle; bucket_region "$name" > "$F.loc/$i" < /dev/null &
    else
      printf '%s\t%s\n' "$region" "$name" > "$F.loc/$i"
    fi
  done < "$F.raw"
  wait
  find "$F.loc" -type f -exec cat {} + > "$F.all"
  # A bucket whose region cannot be read stays in the main list, marked as such
  awk -F'\t' -v r="$REGION" '$1 == r { print $2 } $1 == "unknown" { print $2 "\tregion could not be read" }' \
    "$F.all" | fmt | sort -f > "$F.rows"
  awk -F'\t' -v r="$REGION" '$1 != r && $1 != "unknown" { print $2 "\t" $1 }' \
    "$F.all" | fmt | sort -f > "$OTHER_BUCKETS.rows"
  local f label
  for f in "$here" "$OTHER_BUCKETS"; do
    label="S3 buckets"; [ "$f" = "$OTHER_BUCKETS" ] && label="S3 buckets outside $REGION"
    wc -l < "$f.rows" | tr -d ' ' > "$f.n"
    [ -s "$f.rows" ] && { echo "- $label ($(cat "$f.n"))"; sed 's/^/  - /' "$f.rows"; } > "$f.md"
  done
  return 0
}

echo "Account $ACCOUNT, profile $PROFILE, region $REGION" >&2
echo "Listing resources service by service (usually a minute or two)..." >&2

# ---------- resources in the region ----------

section "Compute"
q "EC2 instances" ec2:instance 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceId,InstanceType,State.Name,PrivateIpAddress,PublicIpAddress]' ec2 describe-instances
q "Auto Scaling groups" autoscaling:autoScalingGroup 'AutoScalingGroups[].[AutoScalingGroupName,join(``,[`min `,to_string(MinSize)]),join(``,[`desired `,to_string(DesiredCapacity)]),join(``,[`max `,to_string(MaxSize)])]' autoscaling describe-auto-scaling-groups
q "Launch configurations" autoscaling:launchConfiguration 'LaunchConfigurations[].[LaunchConfigurationName,InstanceType]' autoscaling describe-launch-configurations
q "Launch templates" ec2:launch-template 'LaunchTemplates[].[LaunchTemplateName,LaunchTemplateId]' ec2 describe-launch-templates
q "AMIs owned by this account" ec2:image 'Images[].[Name,ImageId,CreationDate]' ec2 describe-images --owners self
q "EC2 key pairs" ec2:key-pair 'KeyPairs[].[KeyName,KeyPairId]' ec2 describe-key-pairs
q "Spot instance requests" ec2:spot-instances-request 'SpotInstanceRequests[].[SpotInstanceRequestId,State]' ec2 describe-spot-instance-requests
q "Spot fleets" ec2:spot-fleet-request 'SpotFleetRequestConfigs[].[SpotFleetRequestId,SpotFleetRequestState]' ec2 describe-spot-fleet-requests
q "EC2 fleets" ec2:fleet 'Fleets[].[FleetId,FleetState]' ec2 describe-fleets
q "Reserved Instances" ec2:reserved-instances 'ReservedInstances[?State==`active`].[ReservedInstancesId,InstanceType,InstanceCount,End]' ec2 describe-reserved-instances
q "Capacity reservations" ec2:capacity-reservation 'CapacityReservations[].[CapacityReservationId,InstanceType,State]' ec2 describe-capacity-reservations
q "Placement groups" ec2:placement-group 'PlacementGroups[].[GroupName,Strategy]' ec2 describe-placement-groups
q "Dedicated hosts" ec2:dedicated-host 'Hosts[].[HostId,State]' ec2 describe-hosts
q "Lambda functions" lambda:function 'Functions[].[FunctionName,Runtime,PackageType]' lambda list-functions
q "Lambda layers" lambda:layer 'Layers[].[LayerName]' lambda list-layers
q "Lambda event source mappings" lambda:event-source-mapping 'EventSourceMappings[].[FunctionArn,EventSourceArn,State]' lambda list-event-source-mappings
q "Elastic Beanstalk applications" elasticbeanstalk:application 'Applications[].[ApplicationName]' elasticbeanstalk describe-applications
q "Elastic Beanstalk environments" elasticbeanstalk:environment 'Environments[?Status!=`Terminated`].[EnvironmentName,Status]' elasticbeanstalk describe-environments
q "Batch compute environments" batch:compute-environment 'computeEnvironments[].[computeEnvironmentName,state]' batch describe-compute-environments
q "Batch job queues" batch:job-queue 'jobQueues[].[jobQueueName,state]' batch describe-job-queues
q "Batch job definitions" batch:job-definition 'jobDefinitions[].[jobDefinitionName,revision]' batch describe-job-definitions --status ACTIVE
q "Lightsail instances" lightsail:Instance 'instances[].[name,state.name]' lightsail get-instances

section "Containers"
tree "ECS clusters" ecs:cluster,ecs:service,ecs:task,ecs:container-instance 'clusterArns[].[@]' "ecs list-clusters" \
  "Services" 'serviceArns[].[@]' "ecs list-services --cluster {}" \
  "Running tasks" 'taskArns[].[@]' "ecs list-tasks --cluster {}" \
  "Container instances" 'containerInstanceArns[].[@]' "ecs list-container-instances --cluster {}"
q "ECS task definitions (active)" ecs:task-definition 'taskDefinitionArns[].[@]' ecs list-task-definitions --status ACTIVE
tree "EKS clusters" eks:cluster,eks:nodegroup,eks:addon,eks:fargateprofile 'clusters[].[@]' "eks list-clusters" \
  "Node groups" 'nodegroups[].[@]' "eks list-nodegroups --cluster-name {}" \
  "Fargate profiles" 'fargateProfileNames[].[@]' "eks list-fargate-profiles --cluster-name {}" \
  "Add-ons" 'addons[].[@]' "eks list-addons --cluster-name {}"
q "ECR repositories" ecr:repository 'repositories[].[repositoryName]' ecr describe-repositories
q "App Runner services" apprunner:service 'ServiceSummaryList[].[ServiceName,Status]' apprunner list-services

section "Storage"
s3_buckets
q "EBS volumes" ec2:volume 'Volumes[].[Tags[?Key==`Name`]|[0].Value,VolumeId,join(``,[to_string(Size),` GiB`]),VolumeType,State,Attachments[0].InstanceId]' ec2 describe-volumes
q "EBS snapshots" ec2:snapshot 'Snapshots[].[Tags[?Key==`Name`]|[0].Value,SnapshotId,VolumeId,join(``,[to_string(VolumeSize),` GiB`]),StartTime]' ec2 describe-snapshots --owner-ids self
q "Snapshot lifecycle policies" dlm:policy 'Policies[].[Description,PolicyId,State]' dlm get-lifecycle-policies
q "EFS file systems" elasticfilesystem:file-system 'FileSystems[].[Name,FileSystemId,LifeCycleState]' efs describe-file-systems
q "EFS access points" elasticfilesystem:access-point 'AccessPoints[].[Name,AccessPointId,FileSystemId]' efs describe-access-points
q "FSx file systems" fsx:file-system 'FileSystems[].[FileSystemId,FileSystemType,Lifecycle]' fsx describe-file-systems
q "S3 access points" s3:accesspoint 'AccessPointList[].[Name,Bucket]' s3control list-access-points --account-id "$ACCOUNT"
q "Backup plans" backup:backup-plan 'BackupPlansList[].[BackupPlanName,BackupPlanId]' backup list-backup-plans
q "Backup vaults" backup:backup-vault 'BackupVaultList[].[BackupVaultName,join(``,[to_string(NumberOfRecoveryPoints),` recovery points`])]' backup list-backup-vaults
q "Storage gateways" storagegateway:gateway 'Gateways[].[GatewayName,GatewayType]' storagegateway list-gateways
q "Transfer (SFTP) servers" transfer:server 'Servers[].[ServerId,State]' transfer list-servers
q "DataSync tasks" datasync:task 'Tasks[].[Name,TaskArn,Status]' datasync list-tasks

section "Databases"
q "RDS instances" rds:db 'DBInstances[].[DBInstanceIdentifier,Engine,DBInstanceClass,DBInstanceStatus]' rds describe-db-instances
q "RDS, Aurora, DocumentDB and Neptune clusters" rds:cluster 'DBClusters[].[DBClusterIdentifier,Engine,Status]' rds describe-db-clusters
q "RDS snapshots" rds:snapshot 'DBSnapshots[].[DBSnapshotIdentifier,SnapshotType,DBInstanceIdentifier]' rds describe-db-snapshots
q "RDS cluster snapshots" rds:cluster-snapshot 'DBClusterSnapshots[].[DBClusterSnapshotIdentifier,SnapshotType,DBClusterIdentifier]' rds describe-db-cluster-snapshots
q "RDS proxies" rds:db-proxy 'DBProxies[].[DBProxyName,Status]' rds describe-db-proxies
q "RDS subnet groups" rds:subgrp 'DBSubnetGroups[].[DBSubnetGroupName,VpcId]' rds describe-db-subnet-groups
q "RDS parameter groups" rds:pg 'DBParameterGroups[].[DBParameterGroupName,DBParameterGroupFamily]' rds describe-db-parameter-groups
q "RDS cluster parameter groups" rds:cluster-pg 'DBClusterParameterGroups[].[DBClusterParameterGroupName,DBParameterGroupFamily]' rds describe-db-cluster-parameter-groups
q "RDS option groups" rds:og 'OptionGroupsList[].[OptionGroupName,EngineName]' rds describe-option-groups
q "RDS event subscriptions" rds:es 'EventSubscriptionsList[].[CustSubscriptionId,Status]' rds describe-event-subscriptions
q "DynamoDB tables" dynamodb:table 'TableNames[].[@]' dynamodb list-tables
q "DynamoDB backups" dynamodb:backup 'BackupSummaries[].[BackupName,TableName]' dynamodb list-backups
q "ElastiCache clusters" elasticache:cluster 'CacheClusters[].[CacheClusterId,Engine,CacheNodeType,CacheClusterStatus]' elasticache describe-cache-clusters
q "ElastiCache replication groups" elasticache:replicationgroup 'ReplicationGroups[].[ReplicationGroupId,Status]' elasticache describe-replication-groups
q "ElastiCache serverless caches" elasticache:serverlesscache 'ServerlessCaches[].[ServerlessCacheName,Engine]' elasticache describe-serverless-caches
q "ElastiCache snapshots" elasticache:snapshot 'Snapshots[].[SnapshotName,SnapshotStatus]' elasticache describe-snapshots
q "ElastiCache subnet groups" elasticache:subnetgroup 'CacheSubnetGroups[].[CacheSubnetGroupName,VpcId]' elasticache describe-cache-subnet-groups
q "MemoryDB clusters" memorydb:cluster 'Clusters[].[Name,NodeType,Status]' memorydb describe-clusters
q "Redshift clusters" redshift:cluster 'Clusters[].[ClusterIdentifier,NodeType,ClusterStatus]' redshift describe-clusters
q "Redshift Serverless workgroups" redshift-serverless:workgroup 'workgroups[].[workgroupName,status]' redshift-serverless list-workgroups
q "OpenSearch domains" es:domain 'DomainNames[].[DomainName,EngineType]' opensearch list-domain-names
q "OpenSearch Serverless collections" aoss:collection 'collectionSummaries[].[name,id,status]' opensearchserverless list-collections
q "DMS replication instances" dms:rep 'ReplicationInstances[].[ReplicationInstanceIdentifier,ReplicationInstanceClass]' dms describe-replication-instances
q "DMS replication tasks" dms:task 'ReplicationTasks[].[ReplicationTaskIdentifier,Status]' dms describe-replication-tasks

section "Networking"
q "VPCs" ec2:vpc 'Vpcs[].[Tags[?Key==`Name`]|[0].Value,VpcId,CidrBlock,IsDefault&&`default`||`None`]' ec2 describe-vpcs
q "Subnets" ec2:subnet 'Subnets[].[Tags[?Key==`Name`]|[0].Value,SubnetId,CidrBlock,AvailabilityZone,VpcId]' ec2 describe-subnets
q "Route tables" ec2:route-table 'RouteTables[].[Tags[?Key==`Name`]|[0].Value,RouteTableId,VpcId]' ec2 describe-route-tables
q "Internet gateways" ec2:internet-gateway 'InternetGateways[].[Tags[?Key==`Name`]|[0].Value,InternetGatewayId,Attachments[0].VpcId]' ec2 describe-internet-gateways
q "Egress-only internet gateways" ec2:egress-only-internet-gateway 'EgressOnlyInternetGateways[].[EgressOnlyInternetGatewayId]' ec2 describe-egress-only-internet-gateways
q "NAT gateways" ec2:natgateway 'NatGateways[?State!=`deleted`].[Tags[?Key==`Name`]|[0].Value,NatGatewayId,VpcId,State]' ec2 describe-nat-gateways
q "Elastic IPs" ec2:elastic-ip 'Addresses[].[Tags[?Key==`Name`]|[0].Value,PublicIp,AllocationId,AssociationId&&`in use`||`NOT IN USE`]' ec2 describe-addresses
q "Security groups" ec2:security-group,ec2:security-group-rule 'SecurityGroups[].[GroupName,GroupId,VpcId]' ec2 describe-security-groups
q "Network ACLs" ec2:network-acl 'NetworkAcls[].[Tags[?Key==`Name`]|[0].Value,NetworkAclId,VpcId]' ec2 describe-network-acls
q "Network interfaces" ec2:network-interface 'NetworkInterfaces[].[NetworkInterfaceId,PrivateIpAddress,Description,Status]' ec2 describe-network-interfaces
q "VPC endpoints" ec2:vpc-endpoint 'VpcEndpoints[].[VpcEndpointId,ServiceName,VpcEndpointType,VpcId]' ec2 describe-vpc-endpoints
q "VPC endpoint services" ec2:vpc-endpoint-service 'ServiceConfigurations[].[ServiceName,ServiceState]' ec2 describe-vpc-endpoint-service-configurations
q "VPC peering connections" ec2:vpc-peering-connection 'VpcPeeringConnections[].[Tags[?Key==`Name`]|[0].Value,VpcPeeringConnectionId,Status.Code]' ec2 describe-vpc-peering-connections
q "VPC flow logs" ec2:vpc-flow-log 'FlowLogs[].[FlowLogId,ResourceId,LogDestinationType]' ec2 describe-flow-logs
q "DHCP option sets" ec2:dhcp-options 'DhcpOptions[].[Tags[?Key==`Name`]|[0].Value,DhcpOptionsId]' ec2 describe-dhcp-options
q "Managed prefix lists" ec2:prefix-list 'PrefixLists[?OwnerId!=`AWS`].[PrefixListName,PrefixListId]' ec2 describe-managed-prefix-lists
q "Transit gateways" ec2:transit-gateway 'TransitGateways[].[Tags[?Key==`Name`]|[0].Value,TransitGatewayId,State]' ec2 describe-transit-gateways
q "Transit gateway attachments" ec2:transit-gateway-attachment 'TransitGatewayAttachments[].[TransitGatewayAttachmentId,ResourceType,ResourceId,State]' ec2 describe-transit-gateway-attachments
q "Transit gateway route tables" ec2:transit-gateway-route-table 'TransitGatewayRouteTables[].[TransitGatewayRouteTableId,TransitGatewayId]' ec2 describe-transit-gateway-route-tables
q "VPN connections" ec2:vpn-connection 'VpnConnections[?State!=`deleted`].[Tags[?Key==`Name`]|[0].Value,VpnConnectionId,State]' ec2 describe-vpn-connections
q "Virtual private gateways" ec2:vpn-gateway 'VpnGateways[?State!=`deleted`].[Tags[?Key==`Name`]|[0].Value,VpnGatewayId,State]' ec2 describe-vpn-gateways
q "Customer gateways" ec2:customer-gateway 'CustomerGateways[?State!=`deleted`].[Tags[?Key==`Name`]|[0].Value,CustomerGatewayId,IpAddress]' ec2 describe-customer-gateways
q "Client VPN endpoints" ec2:client-vpn-endpoint 'ClientVpnEndpoints[].[Description,ClientVpnEndpointId,Status.Code]' ec2 describe-client-vpn-endpoints
q "Direct Connect connections" directconnect:dxcon 'connections[].[connectionName,connectionId,connectionState]' directconnect describe-connections
q "Load balancers (ALB, NLB, GWLB)" elasticloadbalancing:loadbalancer/app,elasticloadbalancing:loadbalancer/net,elasticloadbalancing:loadbalancer/gwy 'LoadBalancers[].[LoadBalancerName,Type,Scheme,DNSName]' elbv2 describe-load-balancers
q "Classic load balancers" elasticloadbalancing:loadbalancer 'LoadBalancerDescriptions[].[LoadBalancerName,Scheme]' elb describe-load-balancers
q "Target groups" elasticloadbalancing:targetgroup 'TargetGroups[].[TargetGroupName,Protocol,Port,TargetType]' elbv2 describe-target-groups
q "API Gateway REST APIs" apigateway:restapis 'items[].[name,id]' apigateway get-rest-apis
q "API Gateway HTTP and WebSocket APIs" apigateway:apis 'Items[].[Name,ApiId,ProtocolType]' apigatewayv2 get-apis
q "API Gateway custom domains" apigateway:domainnames 'items[].[domainName]' apigateway get-domain-names
q "API Gateway VPC links (REST)" apigateway:vpclinks 'items[].[name,id,status]' apigateway get-vpc-links
q "API Gateway VPC links (HTTP)" "" 'Items[].[Name,VpcLinkId,VpcLinkStatus]' apigatewayv2 get-vpc-links
q "Route 53 Resolver endpoints" route53resolver:resolver-endpoint 'ResolverEndpoints[].[Name,Id,Direction]' route53resolver list-resolver-endpoints
q "Route 53 Resolver rules" route53resolver:resolver-rule 'ResolverRules[?OwnerId!=`Route 53 Resolver`].[Name,Id,DomainName]' route53resolver list-resolver-rules
q "Cloud Map namespaces" servicediscovery:namespace 'Namespaces[].[Name,Id,Type]' servicediscovery list-namespaces
q "Cloud Map services" servicediscovery:service 'Services[].[Name,Id]' servicediscovery list-services
q "Network Firewalls" network-firewall:firewall 'Firewalls[].[FirewallName]' network-firewall list-firewalls
q "App Mesh meshes" appmesh:mesh 'meshes[].[meshName]' appmesh list-meshes
q "VPC Lattice service networks" vpc-lattice:servicenetwork 'items[].[name,id]' vpc-lattice list-service-networks

section "Messaging and integration"
q "SQS queues" sqs 'QueueUrls[].[@]' sqs list-queues
q "SNS topics" sns 'Topics[].[TopicArn]' sns list-topics
q "SNS subscriptions" "sns:*" 'Subscriptions[].[TopicArn,Protocol,Endpoint]' sns list-subscriptions
tree "EventBridge buses and rules" events:event-bus,events:rule 'EventBuses[].[Name]' "events list-event-buses" \
  "Rules" 'Rules[].[Name,State,ScheduleExpression]' "events list-rules --event-bus-name {}"
q "EventBridge schedules" scheduler:schedule 'Schedules[].[Name,GroupName,State]' scheduler list-schedules
q "EventBridge pipes" pipes:pipe 'Pipes[].[Name,CurrentState]' pipes list-pipes
q "Step Functions state machines" states:stateMachine 'stateMachines[].[name,type]' stepfunctions list-state-machines
q "Kinesis streams" kinesis:stream 'StreamNames[].[@]' kinesis list-streams
q "Firehose streams" firehose:deliverystream 'DeliveryStreamNames[].[@]' firehose list-delivery-streams
q "MSK (Kafka) clusters" kafka:cluster 'ClusterInfoList[].[ClusterName,ClusterType,State]' kafka list-clusters-v2
q "Amazon MQ brokers" mq:broker 'BrokerSummaries[].[BrokerName,EngineType,BrokerState]' mq list-brokers
q "SES identities" ses:identity 'EmailIdentities[].[IdentityName,IdentityType]' sesv2 list-email-identities
q "SES configuration sets" ses:configuration-set 'ConfigurationSets[].[@]' sesv2 list-configuration-sets
q "AppSync APIs" appsync:apis 'graphqlApis[].[name,apiId]' appsync list-graphql-apis

section "Analytics and machine learning"
q "Glue databases" glue:database 'DatabaseList[].[Name]' glue get-databases
q "Glue jobs" glue:job 'Jobs[].[Name]' glue get-jobs
q "Glue crawlers" glue:crawler 'Crawlers[].[Name,State]' glue get-crawlers
q "Athena workgroups" athena:workgroup 'WorkGroups[].[Name,State]' athena list-work-groups
q "EMR clusters (running)" elasticmapreduce:cluster 'Clusters[].[Name,Id,Status.State]' emr list-clusters --active
q "EMR Serverless applications" emr-serverless:applications 'applications[].[name,id,state]' emr-serverless list-applications
q "Managed Airflow environments" airflow:environment 'Environments[].[@]' mwaa list-environments
q "SageMaker endpoints" sagemaker:endpoint 'Endpoints[].[EndpointName,EndpointStatus]' sagemaker list-endpoints
q "SageMaker notebook instances" sagemaker:notebook-instance 'NotebookInstances[].[NotebookInstanceName,InstanceType,NotebookInstanceStatus]' sagemaker list-notebook-instances
q "SageMaker domains" sagemaker:domain 'Domains[].[DomainName,DomainId,Status]' sagemaker list-domains
q "SageMaker models" sagemaker:model 'Models[].[ModelName]' sagemaker list-models
q "Bedrock agents" bedrock:agent 'agentSummaries[].[agentName,agentId,agentStatus]' bedrock-agent list-agents
q "Bedrock knowledge bases" bedrock:knowledge-base 'knowledgeBaseSummaries[].[name,knowledgeBaseId,status]' bedrock-agent list-knowledge-bases

section "Security and identity"
q "Secrets Manager secrets (names only)" secretsmanager:secret 'SecretList[].[Name]' secretsmanager list-secrets
q "KMS key aliases (customer keys)" kms:alias 'Aliases[?!starts_with(AliasName,`alias/aws/`)].[AliasName,TargetKeyId]' kms list-aliases
q "KMS keys (including AWS-managed)" kms:key 'Keys[].[KeyId]' kms list-keys
q "ACM certificates" acm:certificate 'CertificateSummaryList[].[DomainName,Status,NotAfter]' acm list-certificates --includes keyTypes=RSA_1024,RSA_2048,RSA_3072,RSA_4096,EC_prime256v1,EC_secp384r1,EC_secp521r1
q "Cognito user pools" cognito-idp:userpool 'UserPools[].[Name,Id]' cognito-idp list-user-pools --max-results 60
q "Cognito identity pools" cognito-identity:identitypool 'IdentityPools[].[IdentityPoolName,IdentityPoolId]' cognito-identity list-identity-pools --max-results 60
q "WAF web ACLs (regional)" wafv2:regional/webacl 'WebACLs[].[Name,Id]' wafv2 list-web-acls --scope REGIONAL
q "WAF IP sets (regional)" wafv2:regional/ipset 'IPSets[].[Name,Id]' wafv2 list-ip-sets --scope REGIONAL
q "WAF rule groups (regional)" wafv2:regional/rulegroup 'RuleGroups[].[Name,Id]' wafv2 list-rule-groups --scope REGIONAL
q "GuardDuty detectors" guardduty:detector 'DetectorIds[].[@]' guardduty list-detectors
q "Security Hub" securityhub:hub '[[HubArn]]' securityhub describe-hub
q "IAM Access Analyzers" access-analyzer:analyzer 'analyzers[].[name,type,status]' accessanalyzer list-analyzers
q "Directory Service directories" ds:directory 'DirectoryDescriptions[].[Name,DirectoryId,Type]' ds describe-directories

section "Management and monitoring"
q "Session Manager nodes" ssm:managed-instance 'InstanceInformationList[].[ComputerName,InstanceId,PlatformName,PingStatus]' ssm describe-instance-information
q "Parameter Store parameters (names only)" ssm:parameter 'Parameters[].[Name,Type]' ssm describe-parameters
q "SSM documents owned by this account" ssm:document 'DocumentIdentifiers[].[Name,DocumentType]' ssm list-documents --filters Key=Owner,Values=Self
q "SSM maintenance windows" ssm:maintenancewindow 'WindowIdentities[].[Name,WindowId]' ssm describe-maintenance-windows
q "CloudWatch alarms" cloudwatch:alarm '[MetricAlarms,CompositeAlarms][][].[AlarmName,StateValue]' cloudwatch describe-alarms --alarm-types MetricAlarm CompositeAlarm
q "CloudWatch dashboards" cloudwatch:dashboard 'DashboardEntries[].[DashboardName]' cloudwatch list-dashboards
q "CloudWatch log groups" logs:log-group 'logGroups[].[logGroupName,retentionInDays&&join(``,[to_string(retentionInDays),` days`])||`never expires`]' logs describe-log-groups
q "CloudWatch Synthetics canaries" synthetics:canary 'Canaries[].[Name,Status.State]' synthetics describe-canaries
q "CloudTrail trails" cloudtrail:trail 'trailList[].[Name,HomeRegion,S3BucketName]' cloudtrail describe-trails
q "AWS Config recorders" config:configuration-recorder 'ConfigurationRecorders[].[name]' configservice describe-configuration-recorders
q "AWS Config rules" config:config-rule 'ConfigRules[].[ConfigRuleName,ConfigRuleState]' configservice describe-config-rules
q "Managed Prometheus workspaces" aps:workspace 'workspaces[].[alias,workspaceId,status.statusCode]' amp list-workspaces
q "Service Catalog portfolios" catalog:portfolio 'PortfolioDetails[].[DisplayName,Id]' servicecatalog list-portfolios

section "Developer tools"
q "CodePipeline pipelines" codepipeline 'pipelines[].[name]' codepipeline list-pipelines
q "CodeBuild projects" codebuild:project 'projects[].[@]' codebuild list-projects
q "CodeDeploy applications" codedeploy:application 'applications[].[@]' deploy list-applications
q "CodeCommit repositories" codecommit 'repositories[].[repositoryName]' codecommit list-repositories
q "CodeArtifact repositories" codeartifact:repository 'repositories[].[name,domainName]' codeartifact list-repositories
q "CodeConnections (GitHub, GitLab...)" codestar-connections:connection,codeconnections:connection 'Connections[].[ConnectionName,ProviderType,ConnectionStatus]' codestar-connections list-connections
q "Amplify apps" amplify:apps 'apps[].[name,appId,defaultDomain]' amplify list-apps

wait

# ---------- everything else in the region ----------
# Resources of a type that no successful call above covered, from two AWS-wide indexes.

echo "Looking for anything those calls did not cover..." >&2
section "Other resources"
next_file
aws resourcegroupstaggingapi get-resources --region "$REGION" \
  --query 'ResourceTagMappingList[].[ResourceARN]' --output text > "$F.tagged" 2> "$F.stderr" \
  || log_error "AWS-wide lookup by tag" "$F.stderr"
TAGGED="$F.tagged"
next_file
aws resource-explorer-2 list-resources --region "$REGION" --filters "FilterString=region:$REGION" \
  --query 'Resources[].[Arn]' --output text > "$F.explorer" 2> "$F.stderr" \
  || printf '%s\t%s\n' "AWS-wide lookup with Resource Explorer" \
       "not available, so untagged resources in services this script does not list could be missing" > "$F.err"
{ echo "covered"; cat "$TMP"/*.cov 2>/dev/null; } | grep -v '^$' | sort -u > "$TMP/covered"
cat "$TAGGED" "$F.explorer" | grep '^arn:' | sort -u | awk '
  NR == FNR { cov[tolower($0)] = 1; next }
  { split($0, p, ":"); svc = p[3]
    rest = $0; sub(/^[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:/, "", rest)
    path = rest; sub(/^\//, "", path)
    n = split(path, t, /[\/:]/)
    key = (n > 1) ? svc ":" t[1] : svc                     # ec2:instance, or sqs
    two = (n > 2) ? key "/" t[2] : key                     # loadbalancer/app
    if (svc == "elasticloadbalancing" && (t[2] == "app" || t[2] == "net" || t[2] == "gwy")) key = two
    if (svc == "wafv2") key = two
    if (tolower(key) in cov || tolower(svc ":*") in cov && n > 1) next
    # services whose ARNs carry a name and no type
    if ((svc == "s3" || svc == "sqs" || svc == "codepipeline" || svc == "codecommit") && svc in cov && key !~ /accesspoint/) next
    label = (n > 1) ? svc " " t[1] : svc
    print label "\t" rest }' "$TMP/covered" - > "$F.left"
if [ -s "$F.left" ]; then
  wc -l < "$F.left" | tr -d ' ' > "$F.n"
  sed -e 's/[][\\`*_<>~$]/\\&/g' "$F.left" | sort -f | awk -F'\t' '
    { if (!($1 in c)) order[++k] = $1; c[$1]++; rows[$1] = rows[$1] "  - " $2 "\n" }
    END { for (i = 1; i <= k; i++) printf "- %s (%d)\n%s", order[i], c[order[i]], rows[order[i]] }' > "$F.md"
fi

# ---------- global services ----------

echo "Listing global services..." >&2
next_file; echo "GLOBAL" > "$F.global"
R="us-east-1"   # the region that answers for global services
[ -f "$OTHER_BUCKETS.md" ] && { next_file; mv "$OTHER_BUCKETS.md" "$F.md"; mv "$OTHER_BUCKETS.n" "$F.n"; }
q "CloudFront distributions" "" 'DistributionList.Items[].[Id,DomainName,Aliases.Items[0],Comment]' cloudfront list-distributions
q "Route 53 hosted zones" "" 'HostedZones[].[Name,Config.PrivateZone&&`private`||`public`,join(``,[to_string(ResourceRecordSetCount),` records`])]' route53 list-hosted-zones
q "Route 53 health checks" "" 'HealthChecks[].[Id,HealthCheckConfig.Type,HealthCheckConfig.FullyQualifiedDomainName]' route53 list-health-checks
q "Registered domains" "" 'Domains[].[DomainName,Expiry]' route53domains list-domains
q "ACM certificates for CloudFront (us-east-1)" "" 'CertificateSummaryList[].[DomainName,Status,NotAfter]' acm list-certificates --includes keyTypes=RSA_1024,RSA_2048,RSA_3072,RSA_4096,EC_prime256v1,EC_secp384r1,EC_secp521r1
q "WAF web ACLs for CloudFront" "" 'WebACLs[].[Name,Id]' wafv2 list-web-acls --scope CLOUDFRONT
q "IAM users" "" 'Users[].[UserName]' iam list-users
q "IAM groups" "" 'Groups[].[GroupName]' iam list-groups
q "IAM roles" "" 'Roles[].[RoleName]' iam list-roles
q "IAM policies (customer-managed)" "" 'Policies[].[PolicyName]' iam list-policies --scope Local
q "IAM instance profiles" "" 'InstanceProfiles[].[InstanceProfileName]' iam list-instance-profiles
q "IAM SAML providers" "" 'SAMLProviderList[].[Arn]' iam list-saml-providers
q "IAM OIDC providers" "" 'OpenIDConnectProviderList[].[Arn]' iam list-open-id-connect-providers
wait

# ---------- write the mind map ----------

{
  cat <<HEAD
---
markmap:
  initialExpandLevel: 3
---

# AWS $ACCOUNT ($PROFILE)

## $REGION$([ "$REGION" = ap-south-1 ] && echo " (Mumbai)")
HEAD
  pending=""
  for f in "$TMP"/[0-9]*; do
    case "$f" in
      *.section) pending="### $(cat "$f")" ;;
      *.global)  pending="## Global" ;;
      *.md)      [ -n "$pending" ] && { echo; echo "$pending"; pending=""; }
                 cat "$f" ;;
    esac
  done
  if ls "$TMP"/*.err >/dev/null 2>&1; then
    sort -u "$TMP"/*.err > "$TMP/errors"
    echo; echo "## Could not be read ($(wc -l < "$TMP/errors" | tr -d ' '))"
    cat "$TMP/errors" | awk -F'\t' '{ print "- " $1 ": " $2 }' | sed -e 's/[][\\`*_<>~$]/\\&/g'
  fi
} > "$OUT"

echo "Found $(cat "$TMP"/*.n | awk '{ s += $1 } END { print s + 0 }') resources. Wrote $OUT" >&2
if [ -s "$TMP/errors" ]; then
  echo "Could not be read (also listed in the mind map):" >&2
  cat "$TMP/errors" | awk -F'\t' '{ print "  - " $1 ": " $2 }' >&2
fi
echo "Mind map: npx markmap-cli \"$OUT\" -o \"${OUT%.md}-mindmap.html\" --no-open" >&2
