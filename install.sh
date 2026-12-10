#!/usr/bin/env bash
set -euo pipefail

# Tail-Pass (ts-reserve) Lightweight Bootstrap, Port Selector & Systemd Service Installer
# Usage:
#   ./install.sh                  Interactive setup (installs deps, configures port, prompts for systemd service)
#   ./install.sh --service        Non-interactive systemd service install (auto-selects free port if 8080 busy)
#   ./install.sh --port 8085      Specify target port (can combine with --service / --yes)
#   ./install.sh --no-start       Install dependencies and .venv only

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

NO_START=false
AUTO_SERVICE=false
AUTO_YES=false
CLI_PORT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-start)
            NO_START=true
            shift
            ;;
        --service)
            AUTO_SERVICE=true
            AUTO_YES=true
            shift
            ;;
        -y|--yes)
            AUTO_YES=true
            shift
            ;;
        --port)
            CLI_PORT="${2:-}"
            shift 2
            ;;
        *)
            echo -e "${RED}Unknown option: $1${NC}"
            echo "Usage: ./install.sh [--service] [--yes|-y] [--port PORT] [--no-start]"
            exit 1
            ;;
    esac
done

echo -e "${CYAN}=========================================================${NC}"
echo -e "${CYAN}  Tail-Pass (ts-reserve) — Setup & Dependency Installer  ${NC}"
echo -e "${CYAN}=========================================================${NC}"

install_system_packages() {
    local pkgs=("$@")
    echo -e "${YELLOW}Running: sudo apt-get update && sudo apt-get install -y ${pkgs[*]}${NC}"
    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update
        sudo apt-get install -y "${pkgs[@]}"
    elif command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y python3 python3-pip
    elif command -v pacman >/dev/null 2>&1; then
        sudo pacman -Sy --noconfirm python python-pip
    else
        echo -e "${RED}Unsupported package manager. Please install: ${pkgs[*]} manually.${NC}"
        exit 1
    fi
}

port_in_use() {
    local p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tuln | grep -qE ":${p}[[:space:]]"
    elif command -v lsof >/dev/null 2>&1; then
        lsof -iTCP:"${p}" -sTCP:LISTEN >/dev/null 2>&1
    else
        ./.venv/bin/python -c "import socket; s=socket.socket(); res=s.connect_ex(('127.0.0.1', int('${p}'))); s.close(); exit(0 if res==0 else 1)"
    fi
}

install_systemd_service() {
    local target_port="$1"
    local service_user service_group service_file
    service_user="$(id -un)"
    service_group="$(id -gn)"
    service_file="/etc/systemd/system/tail-pass.service"

    echo -e "${CYAN}Installing systemd service to ${service_file} (using sudo)...${NC}"
    sudo tee "$service_file" > /dev/null <<EOF
[Unit]
Description=Tail-Pass (ts-reserve) Tailnet Seat Checkout & ACL Gateway
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
Type=simple
User=${service_user}
Group=${service_group}
WorkingDirectory=${SCRIPT_DIR}
EnvironmentFile=${SCRIPT_DIR}/.env
ExecStart=${SCRIPT_DIR}/.venv/bin/python -m uvicorn app.main:app --host \$HOST --port \$PORT
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    sudo systemctl daemon-reload
    sudo systemctl enable tail-pass.service
    sudo systemctl restart tail-pass.service

    echo -n -e "${CYAN}Waiting for Tail-Pass to start listening on port ${target_port}...${NC}"
    for _ in $(seq 1 30); do
        if port_in_use "$target_port"; then
            break
        fi
        echo -n "."
        sleep 1
    done
    echo ""

    local host_ip
    host_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || echo 'localhost')"
    host_ip="${host_ip:-localhost}"

    echo ""
    echo -e "${GREEN}=========================================================${NC}"
    echo -e "${GREEN}✓ Tail-Pass is now installed and running as a service!${NC}"
    echo -e "  • Web UI:      ${CYAN}http://${host_ip}:${target_port}${NC}"
    echo -e "  • Admin Page:  ${CYAN}http://${host_ip}:${target_port}/admin${NC}"
    echo -e "  • Status:      ${CYAN}sudo systemctl status tail-pass${NC}"
    echo -e "  • Live Logs:   ${CYAN}sudo journalctl -u tail-pass -f${NC}"
    echo -e "  • Restart:     ${CYAN}sudo systemctl restart tail-pass${NC}"
    echo -e "${GREEN}=========================================================${NC}"
}

MISSING_PKGS=()

# 1. Check for python3
if ! command -v python3 >/dev/null 2>&1; then
    MISSING_PKGS+=("python3")
fi

# 2. Check for python3-venv and ensurepip
if command -v python3 >/dev/null 2>&1; then
    if ! python3 -c "import venv, ensurepip" >/dev/null 2>&1; then
        MISSING_PKGS+=("python3-venv" "python3-pip")
    fi
else
    MISSING_PKGS+=("python3-venv" "python3-pip")
fi

# 3. Prompt user to install missing system packages via sudo
if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    echo -e "${YELLOW}Missing required system packages:${NC} ${MISSING_PKGS[*]}"
    if [[ "$AUTO_YES" == true ]]; then
        response="Y"
    else
        read -r -p "Would you like to install them now using sudo? [Y/n] " response
        response="${response:-Y}"
    fi
    if [[ "$response" =~ ^([yY][eE][sS]|[yY])$ ]]; then
        install_system_packages "${MISSING_PKGS[@]}"
    else
        echo -e "${RED}Cannot proceed without ${MISSING_PKGS[*]}. Exiting.${NC}"
        exit 1
    fi
else
    echo -e "${GREEN}✓ python3 and python3-venv are installed.${NC}"
fi

# 4. Create or repair .venv
if [ ! -x ".venv/bin/python" ] || [ ! -x ".venv/bin/pip" ]; then
    if [ -d ".venv" ]; then
        echo -e "${YELLOW}Detected incomplete .venv (missing pip/uvicorn inside venv). Rebuilding .venv...${NC}"
        rm -rf .venv
    else
        echo -e "${CYAN}Creating Python virtual environment (.venv)...${NC}"
    fi
    python3 -m venv .venv
fi

echo -e "${GREEN}✓ Virtual environment (.venv) is ready.${NC}"

# 5. Install Python dependencies explicitly into .venv
echo -e "${CYAN}Installing Python packages from requirements.txt into .venv...${NC}"
./.venv/bin/python -m pip install --upgrade pip
./.venv/bin/pip install -r requirements.txt

echo -e "${GREEN}✓ All Tail-Pass dependencies (FastAPI, Uvicorn, SQLModel, AsyncSSH, etc.) installed!${NC}"

if [[ "$NO_START" == true ]]; then
    exit 0
fi

# 6. Load existing .env if present, and temporarily stop tail-pass.service if re-installing
if [ -f ".env" ]; then
    set -a
    # shellcheck disable=SC1091
    source .env || true
    set +a
fi

PORT="${CLI_PORT:-${PORT:-8080}}"

if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet tail-pass.service 2>/dev/null; then
    echo -e "${YELLOW}Stopping existing tail-pass.service temporarily for port check & upgrade...${NC}"
    sudo systemctl stop tail-pass.service
fi

while port_in_use "$PORT"; do
    echo ""
    echo -e "${YELLOW}⚠️  Port ${PORT} is currently in use on this machine:${NC}"
    if command -v ss >/dev/null 2>&1; then
        sudo ss -tulnp | grep -E ":${PORT}[[:space:]]" || true
    fi

    SUGGESTED_PORT=8085
    while port_in_use "$SUGGESTED_PORT"; do
        SUGGESTED_PORT=$((SUGGESTED_PORT + 1))
    done

    if [[ "$AUTO_YES" == true ]]; then
        echo -e "${CYAN}Auto-selecting free port ${SUGGESTED_PORT}...${NC}"
        PORT="$SUGGESTED_PORT"
        break
    fi

    echo ""
    echo "Options:"
    echo "  1) Use port ${SUGGESTED_PORT} instead (Recommended if Headscale or another service uses ${PORT})"
    echo "  2) Kill the process currently listening on port ${PORT} (via sudo fuser -k ${PORT}/tcp)"
    echo "  3) Enter a custom port"
    read -r -p "Select an option [1/2/3] (default: 1): " choice
    choice="${choice:-1}"

    case "$choice" in
        1)
            PORT="$SUGGESTED_PORT"
            break
            ;;
        2)
            echo -e "${YELLOW}Stopping process on port ${PORT}...${NC}"
            sudo fuser -k "${PORT}/tcp" || true
            sleep 1
            ;;
        3)
            read -r -p "Enter custom port number: " custom_port
            PORT="${custom_port:-$SUGGESTED_PORT}"
            ;;
        *)
            PORT="$SUGGESTED_PORT"
            break
            ;;
    esac
done

cat > .env <<EOF
PORT=${PORT}
HOST=0.0.0.0
TAILPASS_DB_PATH=${SCRIPT_DIR}/tailpass.db
TAILPASS_BASE_URL=http://localhost:${PORT}
EOF

echo -e "${GREEN}✓ Saved port configuration (PORT=${PORT}) to .env${NC}"

# 7. Install and start as a systemd background service
if ! command -v systemctl >/dev/null 2>&1; then
    echo -e "${YELLOW}systemd (systemctl) not found on this host. Starting in foreground via ./run.sh...${NC}"
    exec ./run.sh "$PORT"
fi

if [[ "$AUTO_SERVICE" == true ]]; then
    install_systemd_service "$PORT"
    exit 0
fi

echo ""
read -r -p "Would you like to install and run Tail-Pass as a background systemd service (auto-starts on boot)? [Y/n] " svc_resp
svc_resp="${svc_resp:-Y}"

if [[ "$svc_resp" =~ ^([yY][eE][sS]|[yY])$ ]]; then
    install_systemd_service "$PORT"
else
    echo ""
    read -r -p "Would you like to start Tail-Pass in the foreground now on port ${PORT}? [Y/n] " fg_resp
    fg_resp="${fg_resp:-Y}"
    if [[ "$fg_resp" =~ ^([yY][eE][sS]|[yY])$ ]]; then
        exec ./run.sh "$PORT"
    else
        echo -e "You can start Tail-Pass anytime with: ${CYAN}./run.sh${NC}"
    fi
fi
