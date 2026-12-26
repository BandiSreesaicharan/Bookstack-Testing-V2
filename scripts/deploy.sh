#!/usr/bin/env bash

set -euo pipefail

IMAGE="${1:?Image digest required}"
EXPECTED_ID="${2:?Image ID required}"
COMPOSE_CHECKSUM="${3:?Compose checksum required}"

cd /opt/bookstack

umask 077

exec 9>.deployment.lock
flock -n 9

[[ "$IMAGE" =~ ^ghcr\.io/bandisreesaicharan/bookstack-testing-v2@sha256:[a-f0-9]{64}$ ]]
[[ "$EXPECTED_ID" =~ ^sha256:[a-f0-9]{64}$ ]]
[[ "$COMPOSE_CHECKSUM" =~ ^[a-f0-9]{64}$ ]]

test "$(uname -m)" = "x86_64"

test -f compose.production.yml
test -f .env.production
test "$(stat -c '%a' .env.production)" = "600"

printf '%s  compose.production.yml\n' "$COMPOSE_CHECKSUM" \
  | sha256sum --check --strict

export BOOKSTACK_IMAGE="$IMAGE"

dc() {
    docker compose \
      --env-file .env.production \
      -f compose.production.yml "$@"
}

dc config --quiet

if [ -n "$(dc ps -aq)" ]; then
    echo "Existing deployment detected."
    echo "Upgrade requires backup and rollback support."
    exit 1
fi

for volume in \
    bookstack-production_db-data \
    bookstack-production_public-uploads \
    bookstack-production_private-uploads
do
    if docker volume inspect "$volume" > /dev/null 2>&1; then
        echo "Existing volume detected: $volume"
        exit 1
    fi
done

echo "Pulling validated production images"

dc pull db app

echo "Verifying downloaded production image"

ACTUAL_ID=$(docker image inspect "$IMAGE" \
  --format '{{.Id}}')

PLATFORM=$(docker image inspect "$IMAGE" \
  --format '{{.Os}}/{{.Architecture}}')

MANIFEST_DIGEST="${IMAGE##*@}"

if ! CONFIG_DIGEST=$(docker buildx imagetools inspect --raw "$IMAGE" \
  | jq -er '.config.digest'); then
    echo "ERROR: Unable to retrieve registry configuration digest"
    exit 1
fi

echo "Expected configuration digest: $EXPECTED_ID"
echo "Registry configuration digest: $CONFIG_DIGEST"
echo "Registry manifest digest: $MANIFEST_DIGEST"
echo "Local Docker image ID: $ACTUAL_ID"
echo "Image platform: $PLATFORM"

if [ "$CONFIG_DIGEST" != "$EXPECTED_ID" ]; then
    echo "ERROR: Published image configuration does not match CI"
    exit 1
fi

if ! docker image inspect "$IMAGE" \
  | jq -e --arg image "$IMAGE" \
    '.[0].RepoDigests | index($image) != null' > /dev/null; then
    echo "ERROR: Local image repository digest mismatch"
    exit 1
fi

if [ "$ACTUAL_ID" != "$EXPECTED_ID" ] &&
   [ "$ACTUAL_ID" != "$MANIFEST_DIGEST" ]; then
    echo "ERROR: Local image identity mismatch"
    exit 1
fi

if [ "$PLATFORM" != "linux/amd64" ]; then
    echo "ERROR: Unsupported image platform: $PLATFORM"
    exit 1
fi

echo "Production image verification passed"

AVAILABLE_DISK=$(df -Pk / | awk 'NR==2 {print $4}')

if [ "$AVAILABLE_DISK" -lt 524288 ]; then
    echo "Insufficient remaining disk space"
    exit 1
fi

cleanup() {
    RESULT=$?

    if [ "$RESULT" -ne 0 ]; then
        echo "Deployment failed. Preserving database and files."
        dc stop app || true
        dc ps || true
    fi
}

trap cleanup EXIT

echo "Starting database"

dc up -d \
  --no-build \
  --pull never \
  --wait \
  --wait-timeout 300 \
  db

echo "Executing database migrations"

dc run --rm \
  -T \
  --interactive=false \
  --no-deps \
  --pull never \
  --user www-data \
  app php artisan migrate --force < /dev/null

echo "Starting BookStack"

dc up -d \
  --no-deps \
  --no-build \
  --pull never \
  --wait \
  --wait-timeout 180 \
  app

echo "Verifying application health"

curl -fsS \
  --retry 5 \
  --retry-delay 5 \
  --max-time 15 \
  http://127.0.0.1:8081/status

HTTP_CODE=$(curl -sS \
  --max-time 15 \
  -o /dev/null \
  -w '%{http_code}' \
  http://127.0.0.1:8081/login)

test "$HTTP_CODE" = "200"

APP_CONTAINER=$(dc ps -q app)

RUNNING_ID=$(docker inspect "$APP_CONTAINER" --format '{{.Image}}')
RUNNING_IMAGE=$(docker inspect "$APP_CONTAINER" --format '{{.Config.Image}}')

if [ "$RUNNING_IMAGE" != "$IMAGE" ]; then
    echo "ERROR: Container is not using the validated image reference"
    exit 1
fi

if [ "$RUNNING_ID" != "$ACTUAL_ID" ] &&
   [ "$RUNNING_ID" != "$EXPECTED_ID" ]; then
    echo "ERROR: Running container image identity mismatch"
    exit 1
fi

echo "Running production image verified"

test "$(grep -c '^BOOKSTACK_IMAGE=' .env.production)" = "1"

TEMP_ENV=$(mktemp .env.production.XXXXXX)

sed "s|^BOOKSTACK_IMAGE=.*|BOOKSTACK_IMAGE=$IMAGE|" \
  .env.production > "$TEMP_ENV"

chmod 600 "$TEMP_ENV"

mv "$TEMP_ENV" .env.production

echo "Deployment successful"

dc ps

docker stats --no-stream

df -h /

printf 'BOOKSTACK_DEPLOYMENT_COMPLETE:%s\n' "$IMAGE"
