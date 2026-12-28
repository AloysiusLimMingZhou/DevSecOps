#!/usr/bin/env bash

set -Eeuo pipefail

trap 'rc=$?; echo "Migration script failed at line $LINENO (exit $rc)" >&2' ERR

: "${IMAGE_URI:?IMAGE_URI required}"
: "${ECS_CLUSTER:?ECS_CLUSTER required}"
: "${MIGRATION_TEMPLATE:?Migration template required}"
: "${MIGRATION_SUBNETS:?Migration subnets required}"
: "${MIGRATION_SECURITY_GROUP:?Migration SG required}"
: "${MIGRATION_ASSIGN_PUBLIC_IP:?Public IP setting required}"

# Prevent duplicate migration tasks
RUNNING=$(aws ecs list-tasks \
  --cluster "$ECS_CLUSTER" \
  --family devsecops-migration \
  --desired-status RUNNING \
  --query 'length(taskArns)' \
  --output text)

if [[ "$RUNNING" != "0" ]]; then
    echo "Another migration task already exists."
    exit 1
fi

# Retrieve the reviewed migration template
TEMPLATE=$(aws ecs describe-task-definition \
  --task-definition "$MIGRATION_TEMPLATE" \
  --output json)

# Create a new revision using the release image
TASK_CONFIG=$(jq -e --arg image "$IMAGE_URI" '
  .taskDefinition
  | select(.family == "devsecops-migration")
  | select(.executionRoleArn ==
      "arn:aws:iam::067257064450:role/devsecops-migration-execution-role")
  | select(.taskRoleArn == null)
  | select((.containerDefinitions | length) == 1)
  | select(.containerDefinitions[0].name == "migration")
  | {
      family,
      executionRoleArn,
      networkMode,
      containerDefinitions,
      requiresCompatibilities,
      cpu,
      memory,
      runtimePlatform
    }
  | with_entries(select(.value != null))
  | .containerDefinitions[0].image = $image
  | .containerDefinitions[0].command = [
      "node",
      "node_modules/typeorm/cli.js",
      "migration:run",
      "-d",
      "dist/database/data-source.js"
    ]
' <<< "$TEMPLATE")

# Register migration task definition
TASK_DEFINITION=$(aws ecs register-task-definition \
  --cli-input-json "$TASK_CONFIG" \
  --query 'taskDefinition.taskDefinitionArn' \
  --output text)

echo "Migration task definition: $TASK_DEFINITION"

# Configure networking
NETWORK_CONFIG=$(jq -n \
  --arg subnets "$MIGRATION_SUBNETS" \
  --arg sg "$MIGRATION_SECURITY_GROUP" \
  --arg ip "$MIGRATION_ASSIGN_PUBLIC_IP" \
  '{
    awsvpcConfiguration: {
      subnets: ($subnets | split(",")),
      securityGroups: [$sg],
      assignPublicIp: $ip
    }
  }')

# Run exactly one migration task
RESULT=$(aws ecs run-task \
  --cluster "$ECS_CLUSTER" \
  --task-definition "$TASK_DEFINITION" \
  --launch-type FARGATE \
  --count 1 \
  --network-configuration "$NETWORK_CONFIG" \
  --output json)

if ! jq -e '
  (.failures | length) == 0 and
  (.tasks | length) == 1
' <<< "$RESULT" > /dev/null; then
    echo "Unable to launch migration task"
    jq '.failures' <<< "$RESULT"
    exit 1
fi

TASK_ARN=$(jq -er '.tasks[0].taskArn' <<< "$RESULT")

echo "Migration task: $TASK_ARN"

# Wait until the task exits
aws ecs wait tasks-stopped \
  --cluster "$ECS_CLUSTER" \
  --tasks "$TASK_ARN"

# Retrieve the result
FINAL=$(aws ecs describe-tasks \
  --cluster "$ECS_CLUSTER" \
  --tasks "$TASK_ARN" \
  --output json)

jq '.tasks[] | {
  status: .lastStatus,
  stoppedReason,
  containers: [.containers[] | {name, exitCode, reason}]
}' <<< "$FINAL"

if ! jq -e '
  (.failures | length) == 0 and
  (.tasks | length) == 1 and
  .tasks[0].lastStatus == "STOPPED" and
  any(.tasks[0].containers[];
      .name == "migration" and .exitCode == 0)
' <<< "$FINAL" > /dev/null; then
    echo "Database migration failed. Deployment blocked."
    exit 1
fi

echo "Database migration successful."