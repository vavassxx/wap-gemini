#!/usr/bin/env bash
# Полная установка WAP Gemini на Linux:
#   зависимости (curl, git, Docker + compose) -> .env -> сборка контейнера -> запуск -> проверка.
#
# Использование:
#   ./install.sh [-k GEMINI_API_KEY] [-p WAP_PASSWORD] [-P PORT] [-m MODEL] [-y]
#   -y  без вопросов (значения берутся из аргументов, переменных окружения или .env)
#
# Повторный запуск безопасен: обновит образ и перезапустит контейнер.
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/vavassxx/wap-gemini.git}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/wap-gemini}"

KEY="${GEMINI_API_KEY:-}"
PASS="${WAP_PASSWORD:-}"
PORT_ARG="${PORT:-}"
MODEL_ARG="${GEMINI_MODEL:-}"
YES=0

while getopts "k:p:P:m:yh" opt; do
  case "$opt" in
    k) KEY="$OPTARG" ;;
    p) PASS="$OPTARG" ;;
    P) PORT_ARG="$OPTARG" ;;
    m) MODEL_ARG="$OPTARG" ;;
    y) YES=1 ;;
    h|*) sed -n '2,10p' "$0"; exit 0 ;;
  esac
done

c_g='\033[1;32m'; c_y='\033[1;33m'; c_r='\033[1;31m'; c_0='\033[0m'
step() { printf "${c_g}==>${c_0} %s\n" "$*"; }
warn() { printf "${c_y}[!]${c_0} %s\n" "$*"; }
die()  { printf "${c_r}[x]${c_0} %s\n" "$*" >&2; exit 1; }

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || die "Нужны права root или sudo"
  SUDO="sudo"
fi

ask() { # ask "Вопрос" [скрыть=1]
  local ans=""
  if [ "$YES" -eq 1 ] || [ ! -r /dev/tty ]; then echo ""; return; fi
  if [ "${2:-0}" = 1 ]; then read -r -s -p "$1" ans </dev/tty; echo >&2
  else read -r -p "$1" ans </dev/tty; fi
  echo "$ans"
}

# ---------------------------------------------------------------- пакеты
PM=""
for p in apt-get dnf yum zypper pacman apk; do
  command -v "$p" >/dev/null 2>&1 && { PM="$p"; break; }
done

pkg_install() {
  case "$PM" in
    apt-get) $SUDO apt-get update -qq && $SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
    dnf)     $SUDO dnf install -y -q "$@" ;;
    yum)     $SUDO yum install -y -q "$@" ;;
    zypper)  $SUDO zypper -n install "$@" ;;
    pacman)  $SUDO pacman -Sy --noconfirm --needed "$@" ;;
    apk)     $SUDO apk add --no-cache "$@" ;;
    *)       die "Неизвестный пакетный менеджер, установите вручную: $*" ;;
  esac
}

step "Проверка базовых утилит"
for tool in curl git; do
  command -v "$tool" >/dev/null 2>&1 || pkg_install "$tool"
done

# ---------------------------------------------------------------- Docker
if ! command -v docker >/dev/null 2>&1; then
  step "Установка Docker"
  case "$PM" in
    pacman) pkg_install docker docker-compose ;;
    apk)    pkg_install docker docker-cli-compose ;;
    zypper) pkg_install docker docker-compose ;;
    *)      curl -fsSL https://get.docker.com | $SUDO sh ;;
  esac
else
  step "Docker уже установлен: $(docker --version)"
fi

step "Запуск службы Docker"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  $SUDO systemctl enable --now docker >/dev/null 2>&1 || true
elif command -v rc-service >/dev/null 2>&1; then
  $SUDO rc-update add docker default >/dev/null 2>&1 || true
  $SUDO rc-service docker start >/dev/null 2>&1 || true
else
  $SUDO service docker start >/dev/null 2>&1 || true
fi

# docker без sudo, если пользователь в группе docker; иначе через sudo
DOCKER="docker"
docker info >/dev/null 2>&1 || DOCKER="$SUDO docker"
for i in $(seq 1 30); do
  $DOCKER info >/dev/null 2>&1 && break
  [ "$i" -eq 30 ] && die "Docker daemon не запустился"
  sleep 2
done
if [ -n "$SUDO" ] && ! id -nG | grep -qw docker; then
  $SUDO usermod -aG docker "$USER" 2>/dev/null && \
    warn "Пользователь $USER добавлен в группу docker (вступит в силу после перелогина)"
fi

if $DOCKER compose version >/dev/null 2>&1; then
  COMPOSE="$DOCKER compose"
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE="$SUDO docker-compose"
else
  step "Установка docker compose plugin"
  pkg_install docker-compose-plugin 2>/dev/null || pkg_install docker-compose
  if $DOCKER compose version >/dev/null 2>&1; then COMPOSE="$DOCKER compose"
  else COMPOSE="$SUDO docker-compose"; fi
fi
step "Compose: $($COMPOSE version | head -n1)"

# ---------------------------------------------------------------- исходники
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"
if [ -f "$SCRIPT_DIR/server.py" ] && [ -f "$SCRIPT_DIR/Dockerfile" ]; then
  APP_DIR="$SCRIPT_DIR"
else
  APP_DIR="$INSTALL_DIR"
  if [ -d "$APP_DIR/.git" ]; then
    step "Обновление исходников в $APP_DIR"
    git -C "$APP_DIR" pull --ff-only
  else
    step "Клонирование $REPO_URL в $APP_DIR"
    git clone "$REPO_URL" "$APP_DIR"
  fi
fi
cd "$APP_DIR"
step "Каталог проекта: $APP_DIR"

# ---------------------------------------------------------------- .env
[ -f .env ] || cp .env.example .env
chmod 600 .env

env_get() { grep -E "^$1=" .env 2>/dev/null | tail -n1 | cut -d= -f2- || true; }
env_set() {
  local tmp; tmp="$(mktemp)"
  grep -vE "^$1=" .env > "$tmp" || true
  printf '%s=%s\n' "$1" "$2" >> "$tmp"
  cat "$tmp" > .env; rm -f "$tmp"
}

[ -n "$KEY" ] || KEY="$(env_get GEMINI_API_KEY)"
if [ -z "$KEY" ]; then
  KEY="$(ask 'Введите GEMINI_API_KEY (https://aistudio.google.com/apikey): ' 1)"
fi
[ -n "$KEY" ] || die "GEMINI_API_KEY не задан (используйте -k KEY)"
env_set GEMINI_API_KEY "$KEY"

if [ -z "$PASS" ] && [ -z "$(env_get WAP_PASSWORD)" ]; then
  PASS="$(ask 'Пароль для входа в WAP (Enter — без пароля): ' 1)"
fi
[ -n "$PASS" ] && env_set WAP_PASSWORD "$PASS"
[ -n "$PORT_ARG" ] && env_set PORT "$PORT_ARG"
[ -n "$MODEL_ARG" ] && env_set GEMINI_MODEL "$MODEL_ARG"
APP_PORT="$(env_get PORT)"; APP_PORT="${APP_PORT:-8080}"

# ---------------------------------------------------------------- сборка и запуск
step "Сборка и запуск контейнера"
$COMPOSE up -d --build --remove-orphans

step "Проверка работоспособности"
ok=0
for i in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:$APP_PORT/health" >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
if [ "$ok" -ne 1 ]; then
  $COMPOSE logs --tail=50 || true
  die "Сервис не отвечает на порту $APP_PORT"
fi

# ---------------------------------------------------------------- firewall
if command -v ufw >/dev/null 2>&1 && $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
  $SUDO ufw allow "$APP_PORT/tcp" >/dev/null && step "ufw: открыт порт $APP_PORT"
elif command -v firewall-cmd >/dev/null 2>&1 && $SUDO firewall-cmd --state >/dev/null 2>&1; then
  $SUDO firewall-cmd -q --permanent --add-port="$APP_PORT/tcp" && $SUDO firewall-cmd -q --reload \
    && step "firewalld: открыт порт $APP_PORT"
fi

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -n "$IP" ] || IP="$(ip -4 route get 1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
echo
printf "${c_g}Готово!${c_0} WAP Gemini запущен.\n"
echo "  Телефон:  http://${IP:-<IP-сервера>}:$APP_PORT/"
echo "  WML:      http://${IP:-<IP-сервера>}:$APP_PORT/wml"
echo "  Логи:     cd $APP_DIR && $COMPOSE logs -f"
echo "  Стоп:     cd $APP_DIR && $COMPOSE down"
