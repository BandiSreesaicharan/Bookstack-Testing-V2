#!/usr/bin/env bash

set -euo pipefail

umask 077

BACKUP_DIR=$(realpath "${1:?Backup directory required}")

RESTORE_DB_IMAGE="${2:?MySQL digest reference required}"

EXPECTED_HOST="${RESTORE_EXPECTED_HOST:?Expected Docker host required}"

PROJECT="${RESTORE_PROJECT:-bookstack-restore-test}"

RESTORE_PORT="${RESTORE_PORT:-18082}"

if ! [[ "$PROJECT" =~ ^bookstack-restore-test(-[a-z0-9]+)*$ ]]; then
    echo "Invalid restore project name"
    exit 1
fi

if ! [[ "$RESTORE_PORT" =~ ^[1-9][0-9]{3,4}$ ]] ||
    (( RESTORE_PORT < 1024 || RESTORE_PORT > 65535 )); then
    echo "Invalid restore port"
    exit 1
fi

RESTORE_DIR="$HOME/$PROJECT"

RESTORE_URL="http://localhost:$RESTORE_PORT"

docker_local() {
    docker --context default "$@"
}

ACTUAL_HOST=$(docker_local info --format '{{.Name}}')

if [ "$ACTUAL_HOST" != "$EXPECTED_HOST" ]; then
    echo "Incorrect Docker host: $ACTUAL_HOST"
    exit 1
fi

if ! [[ "$RESTORE_DB_IMAGE" =~ ^(docker.io/library/)?mysql@sha256:[a-f0-9]{64}$ ]]; then
    echo "MySQL image must be pinned by digest"
    exit 1
fi

if [ -e "$RESTORE_DIR" ]; then
    echo "Restore directory already exists"
    exit 1
fi

if [ -n "$(docker_local ps -aq \
    --filter "label=com.docker.compose.project=$PROJECT")" ]; then
    echo "Restore project containers already exist"
    exit 1
fi

for volume in \
    db-data \
    public-uploads \
    private-uploads
do
    if docker_local volume inspect \
        "${PROJECT}_${volume}" >/dev/null 2>&1; then
        echo "Restore volume already exists: ${PROJECT}_${volume}"
        exit 1
    fi
done

if docker_local network inspect \
    "${PROJECT}_bookstack-network" >/dev/null 2>&1; then
    echo "Restore project network already exists"
    exit 1
fi

echo "Verifying backup integrity"

(
    cd "$BACKUP_DIR"

    sha256sum -c --strict SHA256SUMS

    gzip -t database.sql.gz

    tar -tzf uploads.tar.gz >/dev/null
)

OLD_URL=$(sed -n 's/^APP_URL=//p' \
    "$BACKUP_DIR/.env.production")

IMAGE=$(sed -n 's/^BOOKSTACK_IMAGE=//p' \
    "$BACKUP_DIR/.env.production")

test -n "$OLD_URL"

if ! [[ "$IMAGE" =~ ^ghcr\.io/bandisreesaicharan/bookstack-testing-v2@sha256:[a-f0-9]{64}$ ]]; then
    echo "Invalid BookStack image reference"
    exit 1
fi

grep -Fxq "BOOKSTACK_IMAGE=$IMAGE" \
    "$BACKUP_DIR/metadata.txt"

mkdir -m 700 "$RESTORE_DIR"

cp "$BACKUP_DIR/.env.production" \
    "$RESTORE_DIR/.env.production"

cp "$BACKUP_DIR/compose.production.yml" \
    "$RESTORE_DIR/compose.production.yml"

chmod 600 "$RESTORE_DIR/.env.production"

sed -i \
    "s|^APP_URL=.*|APP_URL=$RESTORE_URL|" \
    "$RESTORE_DIR/.env.production"

sed -i \
    "s|^APP_PORT=.*|APP_PORT=$RESTORE_PORT|" \
    "$RESTORE_DIR/.env.production"

cat > "$RESTORE_DIR/compose.restore.yml" <<EOF
services:
  db:
    image: $RESTORE_DB_IMAGE
EOF

unset BOOKSTACK_IMAGE APP_URL APP_PORT APP_KEY
unset DB_DATABASE DB_USERNAME DB_PASSWORD MYSQL_ROOT_PASSWORD
unset MYSQL_BUFFER_POOL_SIZE MYSQL_MAX_CONNECTIONS
unset MYSQL_PERFORMANCE_SCHEMA

dc() {
    docker_local compose \
        --project-name "$PROJECT" \
        --env-file "$RESTORE_DIR/.env.production" \
        -f "$RESTORE_DIR/compose.production.yml" \
        -f "$RESTORE_DIR/compose.restore.yml" "$@"
}

dc config --quiet

echo "Downloading pinned production images"

dc pull db app

echo "Starting isolated database"

dc up -d \
    --no-build \
    --pull never \
    --wait \
    --wait-timeout 300 \
    db

echo "Restoring database"

# shellcheck disable=SC2016
gzip -dc "$BACKUP_DIR/database.sql.gz" |
    dc exec -T db sh -ec '
        MYSQL_PWD="$MYSQL_ROOT_PASSWORD" \
        mysql -u root
    '

echo "Restoring uploaded files"

dc run --rm \
    -T \
    --no-deps \
    --pull never \
    --user 0:0 \
    --entrypoint /bin/tar \
    app \
    -xzpf - -C /app \
    < "$BACKUP_DIR/uploads.tar.gz"

echo "Updating restored application URL"

dc run --rm \
    -T \
    --interactive=false \
    --no-deps \
    --pull never \
    --user www-data \
    --entrypoint php \
    app \
    /app/artisan bookstack:update-url \
    "$OLD_URL" "$RESTORE_URL" \
    --force \
    --no-interaction \
    < /dev/null

echo "Starting restored BookStack"

dc up -d \
    --no-build \
    --pull never \
    --wait \
    --wait-timeout 180 \
    app

echo "Verifying restored application"

curl -fsS \
    --max-time 20 \
    "http://127.0.0.1:$RESTORE_PORT/status"

echo

dc ps

echo "Restoration completed"

echo "Restore URL: $RESTORE_URL"

echo "Restore directory: $RESTORE_DIR"
