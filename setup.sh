#!/bin/bash
set -e

# Configure a fresh installation
if [ ! -f .env ]; then
    cp .env.example .env

    KEY=$(openssl rand -base64 32)

    sed -i "s|^APP_KEY=.*|APP_KEY=base64:$KEY|" .env

    echo "Environment configured successfully"
fi

# Start BookStack
docker compose up -d
