#!/usr/bin/env bash
# SWAT staging teardown — deletes EVERY resource the provision-*.sh scripts create,
# so the account can be closed with a predictable, final bill.
#
#   ./teardown-staging.sh --confirm-teardown
#
# IRREVERSIBLE: RDS is deleted WITHOUT a final snapshot, S3 buckets are emptied and
# deleted, ECR images are force-deleted. Staging is rebuildable from the committed
# legacy dump (provision-staging.sh → bootstrap-db.sh → reseed), so no data is kept.
#
# Idempotent: every step checks first, so a re-run after a partial failure resumes.
# Order follows dependencies: schedules (would restart things) → RDS + EC2 (the
# billable bulk) → their network/IAM leftovers → storage/registry → guardrails last.
#
# NOT deleted: the `dlhsby-swat-staging-cli` IAM user running this script, and the
# default VPC. Account closure (root, console) takes care of both.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=staging.config.sh
source ./staging.config.sh

[[ "${1:-}" == "--confirm-teardown" ]] || {
  echo "Refusing: this permanently deletes SWAT staging in account $ACCOUNT_ID ($REGION)." >&2
  echo "Re-run with --confirm-teardown." >&2
  exit 1
}
CALLER="$(aws sts get-caller-identity --query Account --output text)"
[[ "$CALLER" == "$ACCOUNT_ID" ]] || { echo "ERROR: profile $PROFILE is account $CALLER, expected $ACCOUNT_ID." >&2; exit 1; }

none() { [[ -z "$1" || "$1" == "None" ]]; }

# ---------------------------------------------------------------------------
say "EventBridge schedules + scheduler role"
for n in swat-rds-start swat-ec2-start swat-ec2-stop swat-rds-stop; do
  if have aws scheduler get-schedule --name "$n" --group-name default; then
    aws scheduler delete-schedule --name "$n" --group-name default && echo "deleted: schedule $n"
  fi
done

delete_role() { # name — inline + managed policies, instance profiles, then the role
  local role="$1" p
  have aws iam get-role --role-name "$role" || return 0
  for p in $(aws iam list-role-policies --role-name "$role" --query 'PolicyNames[]' --output text); do
    aws iam delete-role-policy --role-name "$role" --policy-name "$p"
  done
  for p in $(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name "$role" --policy-arn "$p"
  done
  for p in $(aws iam list-instance-profiles-for-role --role-name "$role" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
    aws iam remove-role-from-instance-profile --instance-profile-name "$p" --role-name "$role"
    aws iam delete-instance-profile --instance-profile-name "$p" && echo "deleted: instance profile $p"
  done
  aws iam delete-role --role-name "$role" && echo "deleted: role $role"
}
delete_role swat-scheduler

# ---------------------------------------------------------------------------
say "CloudWatch alarms"
aws cloudwatch delete-alarms --alarm-names swat-staging-rds-low-storage swat-staging-rds-low-memory
echo "deleted: rds alarms (if present)"

# ---------------------------------------------------------------------------
say "RDS ($RDS_ID) — no final snapshot"
RDS_STATUS="$(aws rds describe-db-instances --db-instance-identifier "$RDS_ID" \
  --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null || echo None)"
if ! none "$RDS_STATUS"; then
  echo "status: $RDS_STATUS"
  if [[ "$RDS_STATUS" != "deleting" ]]; then
    aws rds modify-db-instance --db-instance-identifier "$RDS_ID" --no-deletion-protection \
      --apply-immediately >/dev/null 2>&1 || true
    if ! aws rds delete-db-instance --db-instance-identifier "$RDS_ID" \
         --skip-final-snapshot --delete-automated-backups >/dev/null; then
      # A transitional state (starting/stopping) refuses delete: settle, then retry.
      echo "delete refused in state $RDS_STATUS — waiting for it to become available"
      [[ "$RDS_STATUS" == "stopped" ]] && aws rds start-db-instance --db-instance-identifier "$RDS_ID" >/dev/null
      aws rds wait db-instance-available --db-instance-identifier "$RDS_ID"
      aws rds delete-db-instance --db-instance-identifier "$RDS_ID" \
        --skip-final-snapshot --delete-automated-backups >/dev/null
    fi
  fi
  echo "waiting for $RDS_ID to be deleted (several minutes)…"
  aws rds wait db-instance-deleted --db-instance-identifier "$RDS_ID"
  echo "deleted: rds $RDS_ID"
fi
# Manual snapshots (deploy-staging.yml takes pre-deploy ones) bill until deleted.
for s in $(aws rds describe-db-snapshots --db-instance-identifier "$RDS_ID" --snapshot-type manual \
             --query 'DBSnapshots[].DBSnapshotIdentifier' --output text); do
  aws rds delete-db-snapshot --db-snapshot-identifier "$s" >/dev/null && echo "deleted: snapshot $s"
done
if have aws rds describe-db-subnet-groups --db-subnet-group-name swat-staging-subnets; then
  aws rds delete-db-subnet-group --db-subnet-group-name swat-staging-subnets && echo "deleted: swat-staging-subnets"
fi
if have aws rds describe-db-parameter-groups --db-parameter-group-name "$RDS_PARAM_GROUP"; then
  aws rds delete-db-parameter-group --db-parameter-group-name "$RDS_PARAM_GROUP" && echo "deleted: $RDS_PARAM_GROUP"
fi

# ---------------------------------------------------------------------------
say "EC2 ($INSTANCE_NAME) + Elastic IP"
IDS="$(aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=$INSTANCE_NAME" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
if ! none "$IDS"; then
  # shellcheck disable=SC2086
  aws ec2 terminate-instances --instance-ids $IDS >/dev/null
  echo "terminating: $IDS"
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --instance-ids $IDS
  echo "terminated: $IDS"
fi
for alloc in $(aws ec2 describe-addresses --filters "Name=tag:Name,Values=$INSTANCE_NAME" \
                 --query 'Addresses[].AllocationId' --output text); do
  assoc="$(aws ec2 describe-addresses --allocation-ids "$alloc" --query 'Addresses[0].AssociationId' --output text)"
  none "$assoc" || aws ec2 disassociate-address --association-id "$assoc"
  aws ec2 release-address --allocation-id "$alloc" && echo "released: eip $alloc"
done
# Root volume is DeleteOnTermination; catch anything detached/left behind anyway.
for v in $(aws ec2 describe-volumes --filters "Name=status,Values=available" \
             --query 'Volumes[].VolumeId' --output text); do
  aws ec2 delete-volume --volume-id "$v" && echo "deleted: volume $v"
done

# ---------------------------------------------------------------------------
say "Network: S3 gateway endpoint + security groups"
VPC_ID="$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)"
EP="$(aws ec2 describe-vpc-endpoints \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=service-name,Values=com.amazonaws.${REGION}.s3" \
  --query 'VpcEndpoints[].VpcEndpointId' --output text)"
if ! none "$EP"; then
  # shellcheck disable=SC2086
  aws ec2 delete-vpc-endpoints --vpc-endpoint-ids $EP >/dev/null && echo "deleted: endpoint $EP"
fi
# DB SG references the web SG, so revoke its ingress before deleting either.
for name in "$DB_SG_NAME" "$WEB_SG_NAME"; do
  sg="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$name" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo None)"
  none "$sg" && continue
  perms="$(aws ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions' --output json)"
  [[ "$perms" == "[]" ]] || aws ec2 revoke-security-group-ingress --group-id "$sg" --ip-permissions "$perms" >/dev/null
done
for name in "$DB_SG_NAME" "$WEB_SG_NAME"; do
  sg="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$name" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo None)"
  none "$sg" || { aws ec2 delete-security-group --group-id "$sg" && echo "deleted: sg $name ($sg)"; }
done

# ---------------------------------------------------------------------------
say "S3 buckets (emptied, all versions)"
for bucket in "$PHOTOS_BUCKET" "$REPORTS_BUCKET"; do
  have aws s3api head-bucket --bucket "$bucket" || continue
  aws s3 rm "s3://$bucket" --recursive --only-show-errors
  # Versioned objects + delete markers survive `s3 rm`; purge them page by page.
  while :; do
    batch="$(aws s3api list-object-versions --bucket "$bucket" --max-keys 1000 --output json \
      | jq -c '{Quiet: true, Objects: ([.Versions[]?, .DeleteMarkers[]?] | map({Key, VersionId}))}')"
    [[ "$(jq '.Objects | length' <<<"$batch")" -gt 0 ]] || break
    aws s3api delete-objects --bucket "$bucket" --delete "$batch" >/dev/null
  done
  aws s3api delete-bucket --bucket "$bucket" && echo "deleted: bucket $bucket"
done

# ---------------------------------------------------------------------------
say "ECR repositories"
for repo in "${ECR_REPOS[@]}"; do
  if have aws ecr describe-repositories --repository-names "$repo"; then
    aws ecr delete-repository --repository-name "$repo" --force >/dev/null && echo "deleted: ecr $repo"
  fi
done

# ---------------------------------------------------------------------------
say "SSM parameters ($SSM_PREFIX/*)"
mapfile -t PARAMS < <(aws ssm get-parameters-by-path --path "$SSM_PREFIX" --recursive \
  --query 'Parameters[].Name' --output text | tr '\t' '\n' | sed '/^$/d; /^None$/d')
# delete-parameters takes at most 10 names per call.
for ((i = 0; i < ${#PARAMS[@]}; i += 10)); do
  aws ssm delete-parameters --names "${PARAMS[@]:i:10}" >/dev/null
done
echo "deleted: ${#PARAMS[@]} parameters"

# ---------------------------------------------------------------------------
say "IAM: EC2 role, GitHub deploy role, OIDC provider"
delete_role "$EC2_ROLE_NAME"
delete_role "$GHA_ROLE_NAME"
OIDC_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"
if have aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN"; then
  aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" && echo "deleted: github oidc provider"
fi

# ---------------------------------------------------------------------------
say "Guardrails: SNS topic + budget (last, so alerts cover the teardown itself)"
TOPIC_ARN="arn:aws:sns:${REGION}:${ACCOUNT_ID}:${SNS_TOPIC_NAME}"
if have aws sns get-topic-attributes --topic-arn "$TOPIC_ARN"; then
  aws sns delete-topic --topic-arn "$TOPIC_ARN" && echo "deleted: sns $SNS_TOPIC_NAME"
fi
if command aws --profile "$PROFILE" budgets describe-budget --account-id "$ACCOUNT_ID" \
     --budget-name swat-staging-zero-spend >/dev/null 2>&1; then
  command aws --profile "$PROFILE" budgets delete-budget --account-id "$ACCOUNT_ID" \
    --budget-name swat-staging-zero-spend && echo "deleted: budget swat-staging-zero-spend"
fi

# ---------------------------------------------------------------------------
say "Leftover inventory ($REGION) — everything below should be empty"
echo "-- ec2 instances (not terminated):"
aws ec2 describe-instances --filters Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text
echo "-- elastic ips:";      aws ec2 describe-addresses --query 'Addresses[].PublicIp' --output text
echo "-- ebs volumes:";      aws ec2 describe-volumes --query 'Volumes[].VolumeId' --output text
echo "-- ebs snapshots:";    aws ec2 describe-snapshots --owner-ids self --query 'Snapshots[].SnapshotId' --output text
echo "-- rds instances:";    aws rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier' --output text
echo "-- rds snapshots:";    aws rds describe-db-snapshots --query 'DBSnapshots[].DBSnapshotIdentifier' --output text
echo "-- s3 buckets (global):"; aws s3api list-buckets --query 'Buckets[].Name' --output text
echo "-- ecr repos:";        aws ecr describe-repositories --query 'repositories[].repositoryName' --output text
echo "-- log groups:";       aws logs describe-log-groups --query 'logGroups[].logGroupName' --output text
echo "-- tagged resources:"; aws resourcegroupstaggingapi get-resources --query 'ResourceTagMappingList[].ResourceARN' --output text
echo
echo "Done. Next (manual): delete the swat./api.swat./docs.swat./adminer.swat DNS A records,"
echo "then sign in as root → Account → Close account. The final invoice for this month"
echo "arrives early next month."
