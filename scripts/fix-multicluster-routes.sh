#!/usr/bin/env bash
# fix-multicluster-routes.sh
#
# Добавляет маршруты между pod-сетями cluster-1 и cluster-2 по фактическим
# Calico BlockAffinity. Скрипт запускается на admin, читает оба kubeconfig
# через env.sh, сам находит узлы и блоки и выполняет ip route replace по ssh
# на всех узлах обоих кластеров. Имена узлов, IP и подсети не зашиты.
#
# Использование:
#   bash ~/istio-course/scripts/fix-multicluster-routes.sh --dry-run
#   bash ~/istio-course/scripts/fix-multicluster-routes.sh
#
# Маршруты не сохраняются после перезагрузки узлов: для постоянного хранения
# добавьте их в netplan/systemd (setup-guide, разделы 8.2a и 18).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=env.sh
source "$SCRIPT_DIR/env.sh"

SSH_USER="${SSH_USER:-engineer}"
SSH_TIMEOUT="${SSH_TIMEOUT:-5}"
DRY_RUN=0
ERRORS=0

declare -A NODE_IP1
declare -A NODE_IP2
NODE_NAMES1=()
NODE_NAMES2=()
ROUTES1=()
ROUTES2=()

usage() {
  cat <<'EOF'
Использование: fix-multicluster-routes.sh [--dry-run] [--help]

  --dry-run, -n   показать команды, ничего не менять на узлах
  --help, -h      эта справка

Переменные окружения:
  SSH_USER        пользователь для запасного входа по IP (по умолчанию engineer)
  SSH_TIMEOUT     таймаут ssh в секундах (по умолчанию 5)

Скрипт читает blockaffinities Calico в cluster-1 и cluster-2, находит владельца
каждого блока и добавляет на всех узлах другого кластера маршруты к блокам
через InternalIP узла-владельца. Нужны ssh и sudo -n без пароля на узлах;
запускать на admin.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -n|--dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Неизвестный аргумент: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

for tool in kubectl ssh awk; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ОШИБКА: не найдена команда $tool" >&2
    exit 1
  fi
done

is_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

is_cidr() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]{1,2})$ ]]
}

load_nodes() {
  local cluster="$1"
  local name status roles age version node_ip rest

  if [ "$cluster" = "1" ]; then
    while read -r name status roles age version node_ip rest || [ -n "${name:-}" ]; do
      [ -n "$name" ] || continue
      if ! is_ipv4 "$node_ip"; then
        echo "ОШИБКА: у узла cluster-1/$name не найден InternalIP ('$node_ip')" >&2
        ERRORS=$((ERRORS + 1))
        continue
      fi
      NODE_NAMES1+=("$name")
      NODE_IP1["$name"]="$node_ip"
    done < <(k1 get nodes -o wide --no-headers)
  else
    while read -r name status roles age version node_ip rest || [ -n "${name:-}" ]; do
      [ -n "$name" ] || continue
      if ! is_ipv4 "$node_ip"; then
        echo "ОШИБКА: у узла cluster-2/$name не найден InternalIP ('$node_ip')" >&2
        ERRORS=$((ERRORS + 1))
        continue
      fi
      NODE_NAMES2+=("$name")
      NODE_IP2["$name"]="$node_ip"
    done < <(k2 get nodes -o wide --no-headers)
  fi
}

read_blocks() {
  local cluster="$1"
  if [ "$cluster" = "1" ]; then
    k1 get blockaffinities.crd.projectcalico.org \
      -o custom-columns=CIDR:.spec.cidr,NODE:.spec.node --no-headers
  else
    k2 get blockaffinities.crd.projectcalico.org \
      -o custom-columns=CIDR:.spec.cidr,NODE:.spec.node --no-headers
  fi
}

load_nodes 1
load_nodes 2

if [ "${#NODE_NAMES1[@]}" -eq 0 ] || [ "${#NODE_NAMES2[@]}" -eq 0 ]; then
  echo "ОШИБКА: не удалось прочитать узлы обоих кластеров (k1/k2 и env.sh)" >&2
  exit 1
fi

if ! BLOCKS1="$(read_blocks 1)"; then
  echo "ОШИБКА: не удалось получить blockaffinities в cluster-1" >&2
  exit 1
fi
if ! BLOCKS2="$(read_blocks 2)"; then
  echo "ОШИБКА: не удалось получить blockaffinities в cluster-2" >&2
  exit 1
fi

# Блоки cluster-2 -> маршруты на узлах cluster-1
while read -r cidr node || [ -n "${cidr:-}" ]; do
  [ -n "${cidr:-}" ] || continue
  if ! is_cidr "$cidr"; then
    echo "ВНИМАНИЕ: пропускаю не-CIDR блок '$cidr' в cluster-2" >&2
    continue
  fi
  via="${NODE_IP2[$node]:-}"
  if [ -z "$via" ]; then
    echo "ВНИМАНИЕ: блок $cidr принадлежит неизвестному узлу cluster-2 '$node'" >&2
    continue
  fi
  ROUTES1+=("$cidr $via")
done <<< "$BLOCKS2"

# Блоки cluster-1 -> маршруты на узлах cluster-2
while read -r cidr node || [ -n "${cidr:-}" ]; do
  [ -n "${cidr:-}" ] || continue
  if ! is_cidr "$cidr"; then
    echo "ВНИМАНИЕ: пропускаю не-CIDR блок '$cidr' в cluster-1" >&2
    continue
  fi
  via="${NODE_IP1[$node]:-}"
  if [ -z "$via" ]; then
    echo "ВНИМАНИЕ: блок $cidr принадлежит неизвестному узлу cluster-1 '$node'" >&2
    continue
  fi
  ROUTES2+=("$cidr $via")
done <<< "$BLOCKS1"

echo "cluster-1: ${NODE_NAMES1[*]}"
echo "cluster-2: ${NODE_NAMES2[*]}"
echo "Маршруты на cluster-1 к pod-блокам cluster-2:"
for route in "${ROUTES1[@]}"; do
  read -r cidr via <<< "$route"
  echo "  $cidr via $via"
done
echo "Маршруты на cluster-2 к pod-блокам cluster-1:"
for route in "${ROUTES2[@]}"; do
  read -r cidr via <<< "$route"
  echo "  $cidr via $via"
done

ssh_run() {
  ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" "$@"
}

resolve_target() {
  local node="$1"
  local node_ip="$2"

  if ssh_run "$node" "sudo -n true" >/dev/null 2>&1; then
    printf '%s\n' "$node"
    return 0
  fi
  if [ -n "$SSH_USER" ] && \
     ssh_run "${SSH_USER}@${node_ip}" "sudo -n true" >/dev/null 2>&1; then
    printf '%s\n' "${SSH_USER}@${node_ip}"
    return 0
  fi
  return 1
}

apply_cluster() {
  local cluster="$1"
  local -n nodes_ref="$2"
  local -n routes_ref="$3"
  local -n ips_ref="$4"
  local node node_ip target route cidr via count

  [ "${#routes_ref[@]}" -gt 0 ] || return 0

  echo
  echo "== Маршруты на узлах cluster-$cluster =="
  for node in "${nodes_ref[@]}"; do
    node_ip="${ips_ref[$node]}"
    if [ "$DRY_RUN" -eq 1 ]; then
      target="$node"
    elif ! target="$(resolve_target "$node" "$node_ip")"; then
      echo "ОШИБКА: нет ssh/sudo до cluster-$cluster/$node ($node_ip)" >&2
      ERRORS=$((ERRORS + 1))
      continue
    fi

    count=0
    for route in "${routes_ref[@]}"; do
      read -r cidr via <<< "$route"
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "  ssh $target: sudo -n ip route replace $cidr via $via"
      elif ssh_run "$target" "sudo -n ip route replace $cidr via $via" >/dev/null; then
        count=$((count + 1))
      else
        echo "ОШИБКА: cluster-$cluster/$node: не удалось добавить $cidr via $via" >&2
        ERRORS=$((ERRORS + 1))
      fi
    done
    if [ "$DRY_RUN" -eq 0 ]; then
      echo "  $node: применено $count из ${#routes_ref[@]}"
    fi
  done
}

apply_cluster 1 NODE_NAMES1 ROUTES1 NODE_IP1
apply_cluster 2 NODE_NAMES2 ROUTES2 NODE_IP2

if [ "$DRY_RUN" -eq 1 ]; then
  echo
  echo "Это --dry-run: на узлах ничего не изменено."
  echo "Для применения запустите скрипт без --dry-run."
  exit 0
fi

if [ "$ERRORS" -gt 0 ]; then
  echo
  echo "Готово с ошибками: $ERRORS. Не все маршруты применены — проверьте вывод." >&2
  exit 1
fi

echo
echo "Готово: маршруты между pod-сетями добавлены на узлах обоих кластеров."
echo "Проверьте productpage и повторите запросы из лабораторной 6.1."
echo "Маршруты не сохраняются после перезагрузки: закрепите их по setup-guide §8.2a."
