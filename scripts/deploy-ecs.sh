#!/usr/bin/env bash

set -euo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
: "${AWS_ACCOUNT_ID:?AWS_ACCOUNT_ID is required}"
: "${ECS_CLUSTER:?ECS_CLUSTER is required}"
: "${ECS_SERVICE:?ECS_SERVICE is required}"
: "${IMAGE_URI:?IMAGE_URI is required}"

SERVICE_ARN="arn:aws:ecs:$AWS_REGION:$AWS_ACCOUNT_ID:service/$ECS_CLUSTER/$ECS_SERVICE"

CONFIG=$(aws ecs describe-express-gateway-service --service-arn $SERVICE_ARN --output json)

echo $CONFIG | jq -e '
    .service.status.statusCode == "ACTIVE" and
    ((.service.activeConfigurations // []) | length == 1) and
    ((.service.pendingConfigurations // []) | length == 0)
' > /dev/null

PRIMARY_CONTAINER=$(echo $CONFIG | jq -c \
    --arg image $IMAGE_URI '
    .service.activeConfigurations[0].primaryContainer
    | {
        image: $image,
        containerPort,
        awsLogsConfiguration,
        repositoryCredentials,
        command,
        environment,
        secrets
      }
    | with_entries(select(.value != null))
')

CURRENT_IMAGE=$(echo $CONFIG | jq -r \
    '.service.activeConfigurations[0].primaryContainer.image')

if [[ $CURRENT_IMAGE != $IMAGE_URI ]]; then

    REVISION=$(aws ecs update-express-gateway-service \
      --service-arn $SERVICE_ARN \
      --primary-container $PRIMARY_CONTAINER \
      --query 'service.targetConfiguration.serviceRevisionArn' \
      --output text
    )

    [[ $REVISION == arn:aws:ecs:* ]]

    echo "Target service revisions: " $REVISION

    SUCCESS=false

    for i in $(seq 1 90); do
        STATUS=$(aws ecs list-service-deployments \
          --cluster $ECS_CLUSTER \
          --service $ECS_SERVICE \
          --query "serviceDeployments[?targetServiceRevisionArn=='$REVISION'].status | [0]" \
          --output text
        )

        echo "Deployment Status: $STATUS"

        case $STATUS in 
            SUCCESSFUL)
                SUCCESS=true
                break
                ;;
            ROLLBACK_REQUESTED|ROLLBACK_IN_PROGRESS|ROLLBACK_SUCCESSFUL|ROLLBACK_FAILED|STOPPED|STOP_REQUESTED|STOP_IN_PROGRESS)
                echo "Deployment Unsuccessful"
                exit 1
                ;;
            esac

            sleep 20
        done

        if [[ $SUCCESS != "true" ]]; then
            echo "Deployment timed out"
            exit 1
        fi
    
    else
        echo "This image is already deployed"
        REVISION=$(echo $CONFIG | jq -r \
            '.service.activeConfigurations[0].serviceRevisionArn')
    fi

    CONFIG=$(aws ecs describe-express-gateway-service \
        --service-arn $SERVICE_ARN \
        --output json)
    
    APP_URL=$(echo $CONFIG | jq -er \
        --arg revision $REVISION \
        --arg image $IMAGE_URI '
            .service.activeConfigurations[]
            | select(
                .serviceRevisionArn == $revision and 
                .primaryContainer.image == $image
            )
            | .ingressPaths[0].endpoint
        ')
    
    [[ $APP_URL == https://* ]]

    curl --fail --silent --show-error \
        --retry 5 --retry-delay 5 --max-time 15 \
        "$APP_URL/api/v1/health"
    
    echo

    curl --fail --silent --show-error \
        --retry 5 --retry-delay 5 --max-time 15 \
        "$APP_URL/api/v1/ready"
    
    echo 
    echo "Deployment Verified: $IMAGE_URI"