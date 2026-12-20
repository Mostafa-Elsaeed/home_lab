#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Ensure script is run as root (typical for a new LXC container)
if [ "$(id -u)" -ne 0 ]; then
  echo "Error: Run this script as root (no sudo needed)." >&2
  exit 1
fi

# 1. Update and upgrade existing packages
apt-get update
apt-get -y dist-upgrade

# 2. Install screen, rsync, and dependencies for Docker's APT repo
apt-get -y install \
  ca-certificates \
  curl \
  gnupg \
  rsync \
  screen

# 3. Remove any conflicting old Docker/container packages if present
for pkg in docker.io docker-doc docker-compose podman-docker containerd runc; do
  apt-get -y remove "$pkg" >/dev/null 2>&1 || true
done

# 4. Add Docker's official GPG key and APT repository
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

ARCH="$(dpkg --print-architecture)"
CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"

cat >/etc/apt/sources.list.d/docker.list <<EOF
deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${CODENAME} stable
EOF

# 5. Install Docker Engine, CLI, containerd, and Compose plugin
apt-get update
apt-get -y install \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

# 6. Enable and start Docker service
systemctl enable --now docker

# 7. Deploy Portainer Agent under /root/docker-apps/portainer-agent
APP_DIR="/root/docker-apps/portainer-agent"
mkdir -p "$APP_DIR"
cat >"$APP_DIR/docker-compose.yml" <<'EOF'
services:
  portainer_agent:
    image: portainer/agent:latest
    container_name: portainer_agent
    restart: always
    ports:
      - "9001:9001"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - /var/lib/docker/volumes:/var/lib/docker/volumes
      - /:/host
EOF

docker compose -f "$APP_DIR/docker-compose.yml" up -d

echo "Done! Installed screen, rsync, Docker, Docker Compose, and Portainer Agent in $APP_DIR."
