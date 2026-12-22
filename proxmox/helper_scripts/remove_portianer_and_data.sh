#!/usr/bin/env bash
set -euo pipefail

CONTAINER_NAME="portainer"
VOLUME_NAME="portainer_data"
SERVER_NAME="${1:-$(hostname -s 2>/dev/null || echo "frigate-nvr")}"

read -r -p "are you sure you wanna remove portianer from ${SERVER_NAME} [y/N]: " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
  echo "Aborted."
  exit 0
fi

# 1. Stop and remove the container
if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
  echo "Stopping and removing container '$CONTAINER_NAME'..."
  docker stop "$CONTAINER_NAME" >/dev/null || true
  docker rm "$CONTAINER_NAME" >/dev/null
fi

# 2. Remove the named volume
if docker volume ls --format '{{.Name}}' | grep -qx "$VOLUME_NAME"; then
  echo "Removing volume '$VOLUME_NAME'..."
  docker volume rm "$VOLUME_NAME" >/dev/null
fi

# 3. Remove Portainer image(s) automatically
IMAGES=$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -i '^portainer/' || true)
if [[ -n "$IMAGES" ]]; then
  echo "Removing Portainer image(s)..."
  echo "$IMAGES" | xargs -r docker rmi
fi

echo "Done. Portainer, its data, and its image(s) have been removed from ${SERVER_NAME}."
