#!/usr/bin/env bash

set -euo pipefail

umask 077

DEPLOY_DIR="${DEPLOY_DIR:-/opt/bookstack}"

cd "$DEPLOY_DIR"

mkdir -p backups
chmod 700 backups

exec 9>.deployment.lock

if ! flock -n 9; then
    echo "Another deployment or backup is running"
    exit 1
fi

dc() {
    docker compose \
        --env-file .env.production \
        -f compose.production.yml "$@"
}

test -r .env.production
test -r compose.production.yml
test -r /etc/caddy/Caddyfile

dc config --quiet

APP_CONTAINER=$(dc ps -q app)
DB_CONTAINER=$(dc ps -q db)

test -n "$APP_CONTAINER"
test -n "$DB_CONTAINER"

test "$(docker inspect "$APP_CONTAINER" \
    --format '{{.State.Health.Status}}')" = "healthy"

test "$(docker inspect "$DB_CONTAINER" \
    --format '{{.State.Health.Status}}')" = "healthy"

IMAGE=$(docker inspect "$APP_CONTAINER" \
    --format '{{.Config.Image}}')

DB_IMAGE=$(docker inspect "$DB_CONTAINER" \
    --format '{{.Config.Image}}')

AVAILABLE_KB=$(df -Pk "$DEPLOY_DIR" | awk 'NR==2 {print $4}')

UPLOAD_KB=$(docker exec "$APP_CONTAINER" \
    du -sk /app/public/uploads /app/storage/uploads |
    awk '{sum += $1} END {print sum+0}')

DB_KB=$(docker exec "$DB_CONTAINER" \
    du -sk /var/lib/mysql |
    awk '{print $1}')

REQUIRED_KB=$((524288 + UPLOAD_KB + DB_KB))

if [ "$AVAILABLE_KB" -lt "$REQUIRED_KB" ]; then
    echo "Insufficient disk space for a safe backup"
    exit 1
fi

TIMESTAMP=$(date -u +%Y%m%d-%H%M%S)

BACKUP_DIR="$DEPLOY_DIR/backups/bookstack-$TIMESTAMP"

test ! -e "$BACKUP_DIR"

STAGING_DIR=$(mktemp -d \
    "$DEPLOY_DIR/backups/.pending.XXXXXXXX")

APP_STOPPED=0

cleanup() {
    RESULT=$?

    trap - EXIT

    if [ "$APP_STOPPED" -eq 1 ]; then
        echo "Restoring application availability"

        dc up -d \
            --no-deps \
            --no-build \
            --pull never \
            --wait \
            --wait-timeout 120 \
            app || RESULT=1
    fi

    if [ -d "$STAGING_DIR" ]; then
        rm -rf -- "$STAGING_DIR"
    fi

    exit "$RESULT"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Starting BookStack backup: $TIMESTAMP"

echo "Pausing application"

APP_STOPPED=1

dc stop app

echo "Backing up MySQL database"

docker exec "$DB_CONTAINER" sh -ec '
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" \
    mysqldump \
        -u root \
        --single-transaction \
        --quick \
        --no-tablespaces \
        --set-gtid-purged=OFF \
        --routines \
        --events \
        --triggers \
        --databases "$MYSQL_DATABASE"
' | gzip > "$STAGING_DIR/database.sql.gz"

test -s "$STAGING_DIR/database.sql.gz"

echo "Backing up uploaded files"

docker run --rm \
    --pull never \
    --network none \
    --read-only \
    --user 0:0 \
    --volumes-from "$APP_CONTAINER":ro \
    --entrypoint /bin/tar \
    "$IMAGE" \
    -czf - \
    -C /app \
    public/uploads \
    storage/uploads \
    > "$STAGING_DIR/uploads.tar.gz"

echo "Backing up deployment configuration"

cp .env.production \
    "$STAGING_DIR/.env.production"

cp compose.production.yml \
    "$STAGING_DIR/compose.production.yml"

cp /etc/caddy/Caddyfile \
    "$STAGING_DIR/Caddyfile"

{
    printf 'BACKUP_CREATED_UTC=%s\n' "$TIMESTAMP"
    printf 'BOOKSTACK_IMAGE=%s\n' "$IMAGE"
    printf 'MYSQL_IMAGE=%s\n' "$DB_IMAGE"
    printf 'PLATFORM=%s\n' "$(uname -m)"

    docker inspect "$APP_CONTAINER" \
        --format 'APP_IMAGE_ID={{.Image}}'

    docker inspect "$DB_CONTAINER" \
        --format 'DB_IMAGE_ID={{.Image}}'

} > "$STAGING_DIR/metadata.txt"

echo "Verifying backup archives"

gzip -t "$STAGING_DIR/database.sql.gz"

tar -tzf "$STAGING_DIR/uploads.tar.gz" > /dev/null

(
    cd "$STAGING_DIR"

    sha256sum \
        database.sql.gz \
        uploads.tar.gz \
        .env.production \
        compose.production.yml \
        Caddyfile \
        metadata.txt \
        > SHA256SUMS

    sha256sum -c SHA256SUMS
)

mv -T "$STAGING_DIR" "$BACKUP_DIR"

echo "Restarting application"

dc up -d \
    --no-deps \
    --no-build \
    --pull never \
    --wait \
    --wait-timeout 120 \
    app

APP_STOPPED=0

curl -fsS \
    --max-time 20 \
    http://127.0.0.1:8081/status

echo
echo "Backup completed successfully"

du -sh "$BACKUP_DIR"

echo "Backup location: $BACKUP_DIR"

KEEP_BACKUPS=3

mapfile -t BACKUP_NAMES < <(
    find "$DEPLOY_DIR/backups" \
        -regextype posix-extended \
        -maxdepth 1 \
        -type d \
        -regex '.*/bookstack-[0-9]{8}-[0-9]{6}' \
        -printf '%f\n' |
        LC_ALL=C sort -r
)

if (( ${#BACKUP_NAMES[@]} > KEEP_BACKUPS )); then

    echo "Verifying retained backups"

    for ((i=0; i<KEEP_BACKUPS; i++)); do
        (
            cd "$DEPLOY_DIR/backups/${BACKUP_NAMES[$i]}"
            sha256sum -c --strict --status SHA256SUMS
        )
    done

    echo "Removing expired backups"

    for ((i=KEEP_BACKUPS; i<${#BACKUP_NAMES[@]}; i++)); do
        OLD_BACKUP="$DEPLOY_DIR/backups/${BACKUP_NAMES[$i]}"

        echo "Removing: $OLD_BACKUP"

        rm -rf -- "$OLD_BACKUP"
    done
fi
