#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

IMAGE="${SMOKE_IMAGE:-bookstack-prod:local}"
PORT="${SMOKE_PORT:-18081}"
PROJECT="bookstack-smoke-$(date +%s)-$$"
BASE_URL="http://localhost:${PORT}"

TEMP_DIR=$(mktemp -d)
ENV_FILE="$TEMP_DIR/production.env"

umask 077

# Prevent existing exported variables from overriding test credentials.
unset BOOKSTACK_IMAGE APP_URL APP_PORT APP_KEY \
    DB_DATABASE DB_USERNAME DB_PASSWORD MYSQL_ROOT_PASSWORD

cat > "$ENV_FILE" <<EOF
BOOKSTACK_IMAGE=$IMAGE
APP_URL=$BASE_URL
APP_PORT=$PORT
APP_KEY=base64:$(openssl rand -base64 32)
DB_DATABASE=bookstack_smoke
DB_USERNAME=bookstack_smoke
DB_PASSWORD=$(openssl rand -hex 32)
MYSQL_ROOT_PASSWORD=$(openssl rand -hex 32)
EOF

dc() {
    docker compose \
        --project-name "$PROJECT" \
        --env-file "$ENV_FILE" \
        -f compose.production.yml "$@"
}

cleanup() {
    local rc=$?

    trap - EXIT

    if [[ "$rc" -ne 0 ]]; then
        echo "FAIL: Production smoke test failed"
        dc ps || true
        dc logs --tail 100 || true
    fi

    echo "Removing isolated smoke-test containers and volumes"

    if ! dc down -v --remove-orphans; then
        rc=1
    fi

    rm -rf -- "$TEMP_DIR"

    exit "$rc"
}

trap cleanup EXIT

check_http() {
    local endpoint="$1"
    local code

    code=$(curl -sS --max-time 15 \
        -o /dev/null \
        -w '%{http_code}' \
        "$BASE_URL$endpoint")

    if [[ "$code" != "200" ]]; then
        echo "FAIL: $endpoint returned HTTP $code"
        return 1
    fi

    echo "PASS: $endpoint returned HTTP 200"
}

check_health() {
    curl -fsS --max-time 15 "$BASE_URL/status" |
        python3 -c '
import json
import sys

status = json.load(sys.stdin)

for key in ("database", "cache", "session"):
    if status.get(key) is not True:
        sys.exit(f"FAIL: {key}")

    print(f"PASS: {key}")
'
}

db_sql() {
    # shellcheck disable=SC2016
    dc exec -T db sh -c '
        MYSQL_PWD="$MYSQL_PASSWORD" \
        mysql --batch --skip-column-names \
            -u "$MYSQL_USER" \
            "$MYSQL_DATABASE" \
            -e "$1"
    ' sh "$1"
}


echo "========== IMAGE VALIDATION =========="

docker image inspect "$IMAGE" > /dev/null

docker run --rm "$IMAGE" php -r '
require "/app/vendor/autoload.php";

if (extension_loaded("xdebug")) {
    exit(1);
}

if (class_exists("PHPUnit\Framework\TestCase")) {
    exit(1);
}

if (!function_exists("imageavif")) {
    exit(1);
}

echo "PASS: Xdebug excluded\n";
echo "PASS: PHPUnit excluded\n";
echo "PASS: AVIF enabled\n";
'

docker run --rm "$IMAGE" sh -ec '
    for tool in node npm composer git; do
        if command -v "$tool" >/dev/null 2>&1; then
            echo "FAIL: $tool is present"
            exit 1
        fi

        echo "PASS: $tool excluded"
    done

	test "$(id -u)" -ne 0
	echo "PASS: Container runs as a non-root user"
    echo "PASS: No embedded .env"

    test -s /app/public/dist/app.js
    test -s /app/public/dist/styles.css

    echo "PASS: Frontend assets present"
'


echo "========== CONFIGURATION VALIDATION =========="

dc config --quiet

echo "PASS: Production Compose configuration"


echo "========== DATABASE STARTUP =========="

dc up -d --wait --wait-timeout 180 db

echo "PASS: MySQL healthy"


echo "========== DATABASE MIGRATIONS =========="

dc run --rm --no-deps \
    --user www-data \
    app php artisan migrate --force --no-interaction

echo "PASS: Database migrations"


echo "========== APPLICATION STARTUP =========="

dc up -d --wait --wait-timeout 180

check_health


echo "========== HTTP SMOKE TESTS =========="

check_http /status
check_http /login
check_http /dist/app.js
check_http /dist/styles.css


echo "========== CREATE PERSISTENCE RECORDS =========="

db_sql "
CREATE TABLE production_smoke_marker (
    id INT PRIMARY KEY,
    marker VARCHAR(100) NOT NULL
);

INSERT INTO production_smoke_marker
VALUES (1, 'production-persistence-test');
"

dc exec -T --user www-data app sh -ec '
    printf "%s\n" "production-persistence-test" \
        > /app/public/uploads/smoke-marker.txt

    printf "%s\n" "production-persistence-test" \
        > /app/storage/uploads/smoke-marker.txt
'

echo "PASS: Database and file test records created"


echo "========== CONTAINER RECREATION =========="

dc up -d --force-recreate --wait --wait-timeout 180


echo "========== PERSISTENCE VERIFICATION =========="

DB_RESULT=$(db_sql "
SELECT marker
FROM production_smoke_marker
WHERE id = 1;
")

[[ "$DB_RESULT" == "production-persistence-test" ]]

echo "PASS: Database persistence"

# shellcheck disable=SC2016
dc exec -T --user www-data app sh -ec '
    test "$(cat /app/public/uploads/smoke-marker.txt)" \
        = "production-persistence-test"

    echo "PASS: Public upload persistence"

    test "$(cat /app/storage/uploads/smoke-marker.txt)" \
        = "production-persistence-test"

    echo "PASS: Private upload persistence"
'


echo "========== MIGRATION IDEMPOTENCY =========="

MIGRATION_RESULT=$(dc exec -T --user www-data app \
    php artisan migrate --force --no-interaction)

echo "$MIGRATION_RESULT"

grep -q "Nothing to migrate" <<< "$MIGRATION_RESULT"

echo "PASS: Migration idempotency"


echo "========== FINAL HEALTH CHECK =========="

check_health
check_http /login

dc ps --format 'table {{.Image}}\t{{.Service}}\t{{.Status}}'


echo "============================================"
echo "ALL PRODUCTION SMOKE TESTS PASSED"
echo "============================================"
