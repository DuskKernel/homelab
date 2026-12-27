#!/bin/bash
set -euo pipefail

# =============================================================================
# Ubuntu Server Setup — Traefik + Pi-hole + Watchtower
# Safe to re-run: preserves OVH .env keys and Pi-hole data.
# On re-run: Docker is fully purged and reinstalled, Traefik acme.json is reset, containers redeployed.
# =============================================================================

# --- Configuration -----------------------------------------------------------

# Credentials storage for final summary
TRAEFIK_ADMIN_USER=""
TRAEFIK_ADMIN_PASSWORD=""
PIHOLE_ADMIN_USER=""
PIHOLE_ADMIN_PASSWORD=""
DOCKER_DIR="${DOCKER_DIR:-}"       # Optional override via environment
LOCAL_BASE_DOMAIN="local.kosuiroom.ovh"
TRAEFIK_COMPOSE_FILE=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIHOLE_CNAME_SYNC_SCRIPT="$SCRIPT_DIR/sync_pihole_cnames.sh"

# --- Helpers -----------------------------------------------------------------
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# Detect the real user even when called with sudo
if [[ -n "${SUDO_USER:-}" ]]; then
    CURRENT_USER="$SUDO_USER"
elif command -v logname &>/dev/null && logname &>/dev/null 2>&1; then
    CURRENT_USER="$(logname)"
else
    CURRENT_USER="$USER"
fi

CURRENT_HOME="$(getent passwd "$CURRENT_USER" | cut -d: -f6)"
[[ -z "$CURRENT_HOME" ]] && CURRENT_HOME="$HOME"
DOCKER_DIR="${DOCKER_DIR:-$CURRENT_HOME/docker}"
TRAEFIK_COMPOSE_FILE="$DOCKER_DIR/traefik/docker-compose.yaml"

if [[ "$EUID" -ne 0 ]] && ! command -v sudo &>/dev/null; then
    error "This script needs sudo for system changes, but sudo was not found"
    exit 1
fi

run_root() {
    if [[ "$EUID" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

docker_cli() {
    if groups "$CURRENT_USER" | grep -qw docker; then
        docker "$@"
    else
        run_root docker "$@"
    fi
}

docker_compose_cli() {
    docker_cli compose "$@"
}

ensure_user_ownership() {
    run_root chown "$CURRENT_USER":"$CURRENT_USER" "$@"
}

ACME_SRC="$DOCKER_DIR/traefik/data/acme.json"

reset_acme() {
    run_root mkdir -p "$(dirname "$ACME_SRC")"

    if [[ -f "$ACME_SRC" ]]; then
        run_root rm -f "$ACME_SRC"
        info "Removed existing acme.json and re-creating with correct permissions"
    else
        info "acme.json does not exist yet — creating a fresh file with correct permissions"
    fi

    run_root touch "$ACME_SRC"
    run_root chmod 600 "$ACME_SRC"
    ensure_user_ownership "$ACME_SRC"
    info "Created fresh acme.json with correct permissions"
}

detect_server_ip() {
    local server_ip

    server_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}')
    [[ -z "$server_ip" ]] && server_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    printf '%s\n' "$server_ip"
}

get_traefik_dashboard_domain() {
    local traefik_domain

    traefik_domain=$(grep -oP 'traefik\.http\.routers\.traefik(?:-secure)?\.rule=Host\(`\K[^`]+' "$TRAEFIK_COMPOSE_FILE" | head -1)
    [[ -z "$traefik_domain" ]] && traefik_domain="traefik-dashboard.${LOCAL_BASE_DOMAIN}"
    printf '%s\n' "$traefik_domain"
}

build_ftl_array() {
    local item
    local output="["

    for item in "$@"; do
        [[ -z "$item" ]] && continue
        output+="\"${item}\", "
    done

    output="${output%, }"
    output+="]"
    printf '%s\n' "$output"
}

sync_pihole_local_dns() {
    local server_ip
    local traefik_domain
    local desired_host
    local desired_cname
    local current_hosts
    local current_cnames
    local cleaned_hosts
    local cleaned_cnames
    local entry
    local -a host_entries=()
    local -a cname_entries=()
    local -a updated_hosts=()
    local -a updated_cnames=()

    server_ip="$(detect_server_ip)"
    if [[ -z "$server_ip" ]]; then
        warn "Could not determine server IP - skipping Pi-hole local DNS setup"
        return 1
    fi

    traefik_domain="$(get_traefik_dashboard_domain)"
    desired_host="${server_ip} ${LOCAL_BASE_DOMAIN}"
    desired_cname="${traefik_domain},${LOCAL_BASE_DOMAIN}"

    current_hosts="$(docker_cli exec pihole pihole-FTL --config dns.hosts 2>/dev/null || true)"
    cleaned_hosts="${current_hosts#\[ }"
    cleaned_hosts="${cleaned_hosts% \]}"
    if [[ -n "$cleaned_hosts" ]]; then
        while IFS= read -r entry; do
            [[ -n "$entry" ]] && host_entries+=("$entry")
        done < <(printf '%s\n' "$cleaned_hosts" | sed 's/, /\n/g')
    fi

    for entry in "${host_entries[@]}"; do
        [[ "$entry" == *" ${LOCAL_BASE_DOMAIN}"* ]] && continue
        updated_hosts+=("$entry")
    done
    updated_hosts+=("$desired_host")

    current_cnames="$(docker_cli exec pihole pihole-FTL --config dns.cnameRecords 2>/dev/null || true)"
    cleaned_cnames="${current_cnames#\[ }"
    cleaned_cnames="${cleaned_cnames% \]}"
    if [[ -n "$cleaned_cnames" ]]; then
        while IFS= read -r entry; do
            [[ -n "$entry" ]] && cname_entries+=("$entry")
        done < <(printf '%s\n' "$cleaned_cnames" | sed 's/, /\n/g')
    fi

    for entry in "${cname_entries[@]}"; do
        [[ "$entry" == "${traefik_domain},"* ]] && continue
        updated_cnames+=("$entry")
    done
    updated_cnames+=("$desired_cname")

     if docker_cli exec pihole pihole-FTL --config dns.hosts "$(build_ftl_array "${updated_hosts[@]}")" &>/dev/null && \
         docker_cli exec pihole pihole-FTL --config dns.cnameRecords "$(build_ftl_array "${updated_cnames[@]}")" &>/dev/null; then
        info "Configured Pi-hole local DNS record: ${LOCAL_BASE_DOMAIN} -> ${server_ip}"
        info "Configured Pi-hole CNAME: ${traefik_domain} -> ${LOCAL_BASE_DOMAIN}"
        return 0
    fi

    warn "Failed to configure Pi-hole local DNS records"
    return 1
}

sync_pihole_cnames_from_traefik() {
    local pihole_toml
    local before_hash
    local after_hash

    pihole_toml="$DOCKER_DIR/pihole/etc-pihole/pihole.toml"

    if [[ ! -x "$PIHOLE_CNAME_SYNC_SCRIPT" ]]; then
        warn "Pi-hole CNAME sync script not found or not executable: $PIHOLE_CNAME_SYNC_SCRIPT"
        return 1
    fi

    if [[ ! -f "$pihole_toml" ]]; then
        warn "Pi-hole config not found - skipping CNAME sync: $pihole_toml"
        return 1
    fi

    before_hash="$(sha256sum "$pihole_toml" | awk '{print $1}')"

    if "$PIHOLE_CNAME_SYNC_SCRIPT" "$DOCKER_DIR" "$pihole_toml" "$LOCAL_BASE_DOMAIN"; then
        after_hash="$(sha256sum "$pihole_toml" | awk '{print $1}')"
        if [[ "$before_hash" != "$after_hash" ]]; then
            info "Synced Pi-hole CNAME records from Traefik host rules (changes detected)"
            return 0
        fi
        info "Pi-hole CNAME records already up to date"
        return 2
    fi

    warn "Failed to sync Pi-hole CNAME records from Traefik host rules"
    return 1
}

install_pihole_cname_sync_automation() {
        local runner_script="/usr/local/bin/pihole-cname-sync-runner.sh"
        local service_file="/etc/systemd/system/pihole-cname-sync.service"
    local path_file="/etc/systemd/system/pihole-cname-sync.path"
    local traefik_dynamic_config="${DOCKER_DIR}/traefik/data/config.yml"
    local traefik_compose_config="${DOCKER_DIR}/traefik/docker-compose.yaml"

    info "Installing automatic Pi-hole CNAME sync automation (systemd path trigger)..."

        run_root tee "$runner_script" > /dev/null <<EOF
#!/usr/bin/env bash
set -euo pipefail

SYNC_SCRIPT="${PIHOLE_CNAME_SYNC_SCRIPT}"
DOCKER_DIR="${DOCKER_DIR}"
PIHOLE_TOML="${DOCKER_DIR}/pihole/etc-pihole/pihole.toml"
TARGET="${LOCAL_BASE_DOMAIN}"

if [[ ! -x "\$SYNC_SCRIPT" ]]; then
    echo "[WARN] sync script not executable: \$SYNC_SCRIPT"
    exit 0
fi

if [[ ! -f "\$PIHOLE_TOML" ]]; then
    echo "[WARN] Pi-hole config missing: \$PIHOLE_TOML"
    exit 0
fi

before_hash="\$(sha256sum "\$PIHOLE_TOML" | awk '{print \$1}')"
"\$SYNC_SCRIPT" "\$DOCKER_DIR" "\$PIHOLE_TOML" "\$TARGET"
after_hash="\$(sha256sum "\$PIHOLE_TOML" | awk '{print \$1}')"

if [[ "\$before_hash" != "\$after_hash" ]]; then
    echo "[INFO] CNAME updates detected"
else
    echo "[INFO] No CNAME changes detected"
fi
EOF

        run_root chmod 755 "$runner_script"

        run_root tee "$service_file" > /dev/null <<EOF
[Unit]
Description=Sync Pi-hole CNAME records from Traefik host rules
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${runner_script}
EOF

    run_root tee "$path_file" > /dev/null <<EOF
[Unit]
Description=Watch Traefik config changes and sync Pi-hole CNAME records

[Path]
PathChanged=${traefik_dynamic_config}
PathModified=${traefik_dynamic_config}
PathChanged=${traefik_compose_config}
PathModified=${traefik_compose_config}
Unit=pihole-cname-sync.service

[Install]
WantedBy=multi-user.target
EOF

    # Cleanup from previous timer-based setup if it exists.
    run_root systemctl disable --now pihole-cname-sync.timer 2>/dev/null || true
    run_root rm -f /etc/systemd/system/pihole-cname-sync.timer

        run_root systemctl daemon-reload
    run_root systemctl enable --now pihole-cname-sync.path
    info "Enabled trigger: pihole-cname-sync.path (runs when Traefik config changes)"
}

generate_traefik_dashboard_credentials() {
    local env_file="$1"
    local username="admin"
    local plain_password
    local hashed_credentials

    plain_password="$(openssl rand -base64 18 | tr -d '\n')"
    hashed_credentials="$(htpasswd -nbB "$username" "$plain_password" | sed 's/\$/\$\$/g')"

    if grep -q '^TRAEFIK_DASHBOARD_CREDENTIALS=' "$env_file"; then
        sed -i "s|^TRAEFIK_DASHBOARD_CREDENTIALS=.*|TRAEFIK_DASHBOARD_CREDENTIALS=${hashed_credentials}|" "$env_file"
    else
        printf '\nTRAEFIK_DASHBOARD_CREDENTIALS=%s\n' "$hashed_credentials" >> "$env_file"
    fi

    info "Generated Traefik dashboard credentials"
    TRAEFIK_ADMIN_USER="admin"
    TRAEFIK_ADMIN_PASSWORD="$plain_password"
    warn "Traefik dashboard username: $username"
    warn "Traefik dashboard password: $plain_password"
}

set_pihole_password() {
    local plain_password
    local attempt
    
    plain_password="$(openssl rand -base64 18 | tr -d '\n')"

    for attempt in {1..10}; do
        if docker_cli exec pihole pihole setpassword "$plain_password" &>/dev/null; then
            info "Set Pi-hole admin password using pihole setpassword"
            PIHOLE_ADMIN_USER="admin"
            PIHOLE_ADMIN_PASSWORD="$plain_password"
            warn "Pi-hole admin username: admin"
            warn "Pi-hole admin password: $plain_password"
            return 0
        fi
        warn "Pi-hole not ready for password update yet (attempt ${attempt}/10)"
        sleep 2
    done

    warn "Failed to set Pi-hole password after multiple attempts"
}

missing_ovh_keys() {
    local env_file="$1"
    local key
    local missing=()

    for key in OVH_ENDPOINT OVH_APPLICATION_KEY OVH_APPLICATION_SECRET OVH_CONSUMER_KEY; do
        if ! grep -Eq "^${key}=.+$" "$env_file"; then
            missing+=("$key")
        fi
    done

    [[ ${#missing[@]} -gt 0 ]] && printf '%s\n' "${missing[@]}"
}

is_docker_installed() {
    command -v docker &>/dev/null
}

# =============================================================================
# Phase 1 — System Update & Base Packages
# =============================================================================
info "=== Phase 1: System update ==="

run_root apt update -y
run_root apt upgrade -y
run_root apt install -y cifs-utils ca-certificates curl ufw apache2-utils

# =============================================================================
# Phase 2 — Docker Install / Reinstall
# =============================================================================
info "=== Phase 2: Docker ==="

DOCKER_GROUP_ADDED=false
TRAEFIK_ENV_CREATED=false

if is_docker_installed; then
    warn "Docker $(docker_cli --version) is already installed — performing reinstall"

    info "Stopping compose stacks (errors ignored if not running)..."
    docker_compose_cli -f "$DOCKER_DIR/traefik/docker-compose.yaml"   down 2>/dev/null || true
    docker_compose_cli -f "$DOCKER_DIR/pihole/docker-compose.yaml"    down 2>/dev/null || true
    docker_compose_cli -f "$DOCKER_DIR/watchtower/docker-compose.yaml" down 2>/dev/null || true

    info "Purging existing Docker packages..."
    run_root apt purge -y docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin 2>/dev/null || true
    run_root apt autoremove -y

    run_root rm -f /etc/apt/keyrings/docker.asc
    run_root rm -f /etc/apt/sources.list.d/docker.sources
    info "Removed Docker apt source and GPG key"
fi

info "Adding Docker GPG key and apt repository..."
run_root install -m 0755 -d /etc/apt/keyrings
run_root curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
run_root chmod a+r /etc/apt/keyrings/docker.asc

. /etc/os-release
run_root tee /etc/apt/sources.list.d/docker.sources > /dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${UBUNTU_CODENAME:-$VERSION_CODENAME}
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF

run_root apt update -y
run_root apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

run_root systemctl enable --now docker containerd
info "Docker services enabled and started"

if groups "$CURRENT_USER" | grep -qw docker; then
    info "User '$CURRENT_USER' is already in the docker group — skipping"
else
    run_root usermod -aG docker "$CURRENT_USER"
    DOCKER_GROUP_ADDED=true
    info "Added '$CURRENT_USER' to the docker group"
fi

info "Validating Docker installation..."
docker_cli run --rm hello-world

# =============================================================================
# Phase 3 — Infrastructure
# =============================================================================
info "=== Phase 3: Infrastructure ==="

# --- Disable systemd-resolved stub listener (conflicts with Pi-hole port 53) -
RESOLVED_CONF="/etc/systemd/resolved.conf"
if grep -qE '^\s*DNSStubListener\s*=\s*no' "$RESOLVED_CONF" 2>/dev/null; then
    info "systemd-resolved stub listener already disabled — skipping"
else
    info "Disabling systemd-resolved stub listener (frees port 53 for Pi-hole)..."
    if grep -q '^\[Resolve\]' "$RESOLVED_CONF"; then
        if grep -q 'DNSStubListener' "$RESOLVED_CONF"; then
            run_root sed -i 's/^#\?\s*DNSStubListener\s*=.*/DNSStubListener=no/' "$RESOLVED_CONF"
        else
            run_root sed -i '/^\[Resolve\]/a DNSStubListener=no' "$RESOLVED_CONF"
        fi
    else
        printf '\n[Resolve]\nDNSStubListener=no\n' | run_root tee -a "$RESOLVED_CONF" > /dev/null
    fi
    run_root systemctl restart systemd-resolved
    run_root ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
    info "systemd-resolved restarted, resolv.conf symlink updated"
fi

if docker_cli network inspect proxy &>/dev/null; then
    info "Docker network 'proxy' already exists — skipping"
else
    docker_cli network create proxy
    info "Created Docker network 'proxy'"
fi

reset_acme

TRAEFIK_ENV="$DOCKER_DIR/traefik/.env"
TRAEFIK_DATA_ENV="$DOCKER_DIR/traefik/data/.env"

if [[ -f "$TRAEFIK_DATA_ENV" ]]; then
    if [[ -f "$TRAEFIK_ENV" ]]; then
        warn "Found misplaced $TRAEFIK_DATA_ENV (ignored because $TRAEFIK_ENV already exists)"
    else
        run_root mv "$TRAEFIK_DATA_ENV" "$TRAEFIK_ENV"
        ensure_user_ownership "$TRAEFIK_ENV"
        warn "Moved misplaced $TRAEFIK_DATA_ENV to $TRAEFIK_ENV"
    fi
fi

if [[ -f "$TRAEFIK_ENV" ]]; then
    info "Traefik .env already exists — not overwriting"
else
    warn "Traefik .env is missing — creating template at $TRAEFIK_ENV"
    cat > "$TRAEFIK_ENV" <<'EOF'
# Traefik environment — fill in before starting containers
OVH_ENDPOINT=
OVH_APPLICATION_KEY=
OVH_APPLICATION_SECRET=
OVH_CONSUMER_KEY=
# Generate with: echo $(htpasswd -nB user) | sed -e 's/\$/\$\$/g'
TRAEFIK_DASHBOARD_CREDENTIALS=
EOF
    TRAEFIK_ENV_CREATED=true
    warn "Created .env template at $TRAEFIK_ENV"
    warn "Set these values before re-running the script: OVH_ENDPOINT, OVH_APPLICATION_KEY, OVH_APPLICATION_SECRET, OVH_CONSUMER_KEY"
fi

ensure_user_ownership "$TRAEFIK_ENV"

generate_traefik_dashboard_credentials "$TRAEFIK_ENV"

# =============================================================================
# Phase 4 — Firewall (UFW)
# =============================================================================
info "=== Phase 4: Firewall ==="

# Allow SSH first to avoid locking yourself out
run_root ufw allow 22/tcp    comment 'SSH'
run_root ufw allow 80/tcp    comment 'HTTP (Traefik)'
run_root ufw allow 443/tcp   comment 'HTTPS (Traefik)'
run_root ufw allow 53/tcp    comment 'DNS (Pi-hole)'
run_root ufw allow 53/udp    comment 'DNS (Pi-hole)'
run_root ufw --force enable
info "UFW enabled with rules for SSH, HTTP, HTTPS, DNS"

# =============================================================================
# Phase 5 — Deploy Containers
# =============================================================================
info "=== Phase 5: Deploying containers ==="

# Check if Traefik .env is still a blank template
if [[ "$TRAEFIK_ENV_CREATED" == true ]]; then
    warn "Traefik .env was created during this run — skipping container deployment"
    warn "Update $TRAEFIK_ENV with your OVH values, then re-run this script"
else
    mapfile -t MISSING_OVH_KEYS < <(missing_ovh_keys "$TRAEFIK_ENV")
    if [[ ${#MISSING_OVH_KEYS[@]} -gt 0 ]]; then
        warn "Traefik .env has missing OVH credentials: ${MISSING_OVH_KEYS[*]}"
        warn "Fill in $TRAEFIK_ENV and re-run this script, or run 'docker compose --env-file $TRAEFIK_ENV up -d' manually"
    else
    info "Starting Traefik..."
    docker_compose_cli -f "$DOCKER_DIR/traefik/docker-compose.yaml" pull
    docker_compose_cli -f "$DOCKER_DIR/traefik/docker-compose.yaml" up -d

    info "Starting Pi-hole..."
    docker_compose_cli -f "$DOCKER_DIR/pihole/docker-compose.yaml" pull
    docker_compose_cli -f "$DOCKER_DIR/pihole/docker-compose.yaml" up -d

    info "Starting Watchtower..."
    docker_compose_cli -f "$DOCKER_DIR/watchtower/docker-compose.yaml" pull
    docker_compose_cli -f "$DOCKER_DIR/watchtower/docker-compose.yaml" up -d
    
    info "Waiting for Pi-hole to be ready..."
    sleep 3
    fi
fi

# =============================================================================
# Phase 5a — Pi-hole Local DNS Setup
# =============================================================================
info "=== Phase 5a: Pi-hole local DNS setup ==="

if docker_cli inspect pihole &>/dev/null; then
    if docker_cli inspect --format '{{.State.Running}}' pihole 2>/dev/null | grep -q true; then
        cname_sync_status=0
        sync_pihole_local_dns || true
        sync_pihole_cnames_from_traefik || cname_sync_status=$?
        if [[ $cname_sync_status -eq 0 ]]; then
            info "CNAME records were updated"
        elif [[ $cname_sync_status -eq 2 ]]; then
            info "CNAME records were already up to date"
        fi
    else
        warn "Pi-hole container exists but is not running - skipping local DNS setup"
        sync_pihole_cnames_from_traefik || true
    fi
else
    warn "Pi-hole container not found - skipping local DNS setup"
    sync_pihole_cnames_from_traefik || true
fi

# =============================================================================
# Phase 5b — Pi-hole Password Setup
# =============================================================================
info "=== Phase 5b: Pi-hole password setup ==="

if docker_cli inspect pihole &>/dev/null; then
    if docker_cli inspect --format '{{.State.Running}}' pihole 2>/dev/null | grep -q true; then
        set_pihole_password
    else
        warn "Pi-hole container exists but is not running - skipping password setup"
    fi
else
    warn "Pi-hole container not found - skipping password setup"
fi

# =============================================================================
# Phase 5c — Traefik Container Validation
# =============================================================================
info "=== Phase 5c: Traefik container validation ==="

if docker_cli inspect traefik &>/dev/null; then
    info "Running diagnostic checks on Traefik container..."
    echo ""
    
    info "Container status:"
    docker_cli ps --filter "name=traefik" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
    echo ""
    
    info "Recent logs (last 20 lines):"
    docker_cli logs --tail 20 traefik 2>/dev/null || warn "Could not retrieve logs"
    echo ""
    
    info "Checking container internals..."
    
    # Check acme.json
    if docker_cli exec traefik test -f /acme.json 2>/dev/null; then
        if docker_cli exec traefik test -s /acme.json 2>/dev/null; then
            info "acme.json exists and has content"
        else
            warn "acme.json exists but is empty"
        fi
    else
        warn "acme.json file not found in container"
    fi
    
    # Check traefik.yml config
    if docker_cli exec traefik test -f /traefik.yml 2>/dev/null; then
        info "traefik.yml configuration found"
    else
        warn "traefik.yml not found in container"
    fi
    
    # Check environment variables
    DASHBOARD_CREDS=$(docker_cli exec traefik sh -c 'echo $TRAEFIK_DASHBOARD_CREDENTIALS' 2>/dev/null || echo "NOT SET")
    if [[ "$DASHBOARD_CREDS" == "NOT SET" ]] || [[ -z "$DASHBOARD_CREDS" ]]; then
        warn "TRAEFIK_DASHBOARD_CREDENTIALS not set in container"
    else
        info "Dashboard credentials are configured"
    fi
    
    # Check OVH endpoint
    OVH_EP=$(docker_cli exec traefik sh -c 'echo $OVH_ENDPOINT' 2>/dev/null || echo "NOT SET")
    if [[ "$OVH_EP" == "NOT SET" ]] || [[ -z "$OVH_EP" ]]; then
        warn "OVH_ENDPOINT not set - DNS challenges may fail"
    else
        info "OVH_ENDPOINT is set to: $OVH_EP"
    fi
    
    # Check secrets directory
    if docker_cli exec traefik test -d /run/secrets 2>/dev/null; then
        SECRETS_COUNT=$(docker_cli exec traefik sh -c 'ls /run/secrets 2>/dev/null | wc -l' 2>/dev/null || echo "0")
        info "Secrets directory exists with $SECRETS_COUNT items"
    else
        info "No /run/secrets directory found (expected if not using Docker secrets)"
    fi
    
    echo ""
else
    warn "Traefik container not found - skipping diagnostics"
fi

# =============================================================================
# Phase 5d — Pi-hole CNAME Sync Automation
# =============================================================================
info "=== Phase 5d: Pi-hole CNAME sync automation ==="
install_pihole_cname_sync_automation

# =============================================================================
# Phase 6 — Summary
# =============================================================================
info "=== Phase 6: Summary ==="

# Returns a colored emoji status string for a named container
container_status() {
    local name="$1"
    if docker_cli inspect --format '{{.State.Running}}' "$name" 2>/dev/null | grep -q true; then
        echo -e "${GREEN}✅ Running${NC}"
    elif docker_cli inspect "$name" &>/dev/null; then
        echo -e "${RED}❌ Stopped${NC}"
    else
        echo -e "${YELLOW}⚠️  Missing${NC}"
    fi
}

# OSC 8 hyperlinks — clickable in modern terminals, plain text in others
link() { printf "\e]8;;%s\e\\\\%s\e]8;;\e\\\\\n" "$1" "$2"; }

# Detect the primary LAN IP of this machine
SERVER_IP=$(detect_server_ip)
[[ -z "$SERVER_IP" ]] && SERVER_IP="<server-ip>"

BAR="${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo -e "$BAR"
echo -e "  ${CYAN}CONTAINER STATUS${NC}"
echo -e "$BAR"
printf "  %-14s  %s\n" "traefik"     "$(container_status traefik)"
printf "  %-14s  %s\n" "pihole"      "$(container_status pihole)"
printf "  %-14s  %s\n" "watchtower"  "$(container_status watchtower)"
echo -e "$BAR"
echo -e "  ${CYAN}SERVICE URLS  (via IP — use once DNS/Traefik is configured)${NC}"
echo -e "$BAR"
printf "  🔗  "; link "http://${SERVER_IP}:8118/admin" "Pi-hole Admin      →  http://${SERVER_IP}:8118/admin"
printf "  🔗  "; link "http://${SERVER_IP}:80"         "Traefik (HTTP)     →  http://${SERVER_IP}:80"
echo -e "$BAR"
echo ""

if [[ "$DOCKER_GROUP_ADDED" == true ]]; then
    warn "ACTION REQUIRED: Log out and back in (or run 'newgrp docker') for docker group to take effect for '$CURRENT_USER'"
fi

mapfile -t MISSING_OVH_KEYS < <(missing_ovh_keys "$TRAEFIK_ENV")
if [[ ${#MISSING_OVH_KEYS[@]} -gt 0 ]]; then
    warn "ACTION REQUIRED: Fill in OVH API credentials in $TRAEFIK_ENV (${MISSING_OVH_KEYS[*]}), then re-run this script or start containers manually"
fi


# Display login credentials
echo ""
echo -e "$BAR"
echo -e "  ${CYAN}LOGIN CREDENTIALS${NC}"
echo -e "$BAR"

if [[ -n "$TRAEFIK_ADMIN_USER" && -n "$TRAEFIK_ADMIN_PASSWORD" ]]; then
    echo -e "  ${GREEN}Traefik Dashboard${NC}"
    printf "  %-30s  %s
" "Username:" "$TRAEFIK_ADMIN_USER"
    printf "  %-30s  %s
" "Password:" "$TRAEFIK_ADMIN_PASSWORD"
    printf "  %-30s  %s
" "URL (HTTP):" "http://${SERVER_IP}:80/dashboard/"
    printf "  %-30s  %s
" "URL (HTTPS):" "https://traefik-dashboard.local.kosuiroom.ovh"
    echo ""
else
    echo -e "  ${YELLOW}Traefik Dashboard${NC}: Credentials not configured"
    echo ""
fi

if [[ -n "$PIHOLE_ADMIN_USER" && -n "$PIHOLE_ADMIN_PASSWORD" ]]; then
    echo -e "  ${GREEN}Pi-hole Admin Panel${NC}"
    printf "  %-30s  %s
" "Username:" "$PIHOLE_ADMIN_USER"
    printf "  %-30s  %s
" "Password:" "$PIHOLE_ADMIN_PASSWORD"
    printf "  %-30s  %s
" "URL:" "http://${SERVER_IP}:8118/admin"
    echo ""
else
    echo -e "  ${YELLOW}Pi-hole Admin Panel${NC}: Password not set"
    echo ""
fi

echo -e "$BAR"
echo -e "  ${CYAN}GENERAL INFORMATION${NC}"
echo -e "$BAR"
printf "  %-30s  %s
" "Server IP:" "$SERVER_IP"
printf "  %-30s  %s
" "Docker Version:" "$(docker_cli --version 2>/dev/null || echo "N/A")"
printf "  %-30s  %s
" "Traefik Config:" "$DOCKER_DIR/traefik/.env"
printf "  %-30s  %s
" "Pi-hole Data:" "$DOCKER_DIR/pihole/etc-pihole"
printf "  %-30s  %s
" "Timezone:" "Europe/Stockholm"
echo -e "$BAR"


info "Pi-hole WEBPASSWORD is managed by the setup script using 'pihole setpassword'"

info "Setup complete."