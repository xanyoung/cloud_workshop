#!/usr/bin/env bash
# Использование: sudo ./mycontainer.sh [ОПЦИИ] -- <команда> [аргументы...]

# Опции:
#   -m <МБ>   Лимит памяти в мегабайтах (по умолчанию: 256)
#   -c <N>    CPU-квота: N % от одного ядра (1–100, по умолчанию: 50)
#   -n <имя>  Имя хоста (UTS) внутри контейнера (по умолчанию: mycontainer)
#   -h        Показать эту справку

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

log()   { echo -e "${CYAN}[container]${RESET} $*"; }
ok()    { echo -e "${GREEN}[container]${RESET} $*"; }
warn()  { echo -e "${YELLOW}[container]${RESET} $*" >&2; }
err()   { echo -e "${RED}[container]${RESET} $*" >&2; }
die()   { err "$*"; exit 1; }

MEM_LIMIT_MB=256          # Лимит памяти (МБ)
CPU_QUOTA_PCT=50          # CPU-квота (%)
CONTAINER_HOSTNAME="mycontainer" # Имя хоста внутри контейнера
CGROUP_ROOT="/sys/fs/cgroup" 
CGROUP_NAME=""            # Будет задано в setup_cgroup()
CGROUP_PATH=""

usage() {
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

parse_args() {
    while getopts ":m:c:n:h" opt; do
        case $opt in
            m) MEM_LIMIT_MB="$OPTARG"
               [[ "$MEM_LIMIT_MB" =~ ^[0-9]+$ ]] || die "-m: укажите целое число МБ"
               ;;
            c) CPU_QUOTA_PCT="$OPTARG"
               [[ "$CPU_QUOTA_PCT" =~ ^[0-9]+$ ]] && \
               (( CPU_QUOTA_PCT >= 1 && CPU_QUOTA_PCT <= 100 )) || \
                   die "-c: укажите целое число от 1 до 100"
               ;;
            n) CONTAINER_HOSTNAME="$OPTARG" ;;
            h) usage ;;
            :) die "Опция -$OPTARG требует аргумент" ;;
           \?) die "Неизвестная опция: -$OPTARG" ;;
        esac
    done
    shift $((OPTIND - 1))

    # Поддержка разделителя '--'
    [[ "${1:-}" == "--" ]] && shift

    (( $# >= 1 )) || die "Не указана команда. Используйте: $0 [опции] -- <команда>"
    CMD=("$@")
}

check_requirements() {
    (( EUID == 0 )) || die "Скрипт должен запускаться от root (sudo $0 ...)"

    command -v unshare &>/dev/null || die "'unshare' не найден. Установите util-linux."

    if [[ ! -f "$CGROUP_ROOT/cgroup.controllers" ]]; then
        if mountpoint -q /sys/fs/cgroup/unified 2>/dev/null; then
            CGROUP_ROOT="/sys/fs/cgroup/unified"
        else
            die "cgroups v2 (unified hierarchy) не обнаружена. Проверьте: ls /sys/fs/cgroup/cgroup.controllers"
        fi
    fi

    ok "Окружение проверено: cgroups v2 доступны по пути '$CGROUP_ROOT'"
}

setup_cgroup() {
    # имя группы = имя хоста + PID текущего процесса + timestamp
    CGROUP_NAME="mycontainer_$$_$(date +%s)"
    CGROUP_PATH="$CGROUP_ROOT/$CGROUP_NAME"

    log "Создание cgroup: $CGROUP_PATH"
    mkdir -p "$CGROUP_PATH" || die "Не удалось создать cgroup '$CGROUP_PATH'"

    local mem_bytes=$(( MEM_LIMIT_MB * 1024 * 1024 ))
    if [[ -f "$CGROUP_PATH/memory.max" ]]; then
        echo "$mem_bytes" > "$CGROUP_PATH/memory.max"
        [[ -f "$CGROUP_PATH/memory.swap.max" ]] && echo "0" > "$CGROUP_PATH/memory.swap.max"
        ok "Лимит памяти установлен: ${MEM_LIMIT_MB} МБ"
    else
        warn "memory.max не найден — лимит памяти не применён"
    fi

    if [[ -f "$CGROUP_PATH/cpu.max" ]]; then
        local period=100000
        local quota=$(( period * CPU_QUOTA_PCT / 100 ))
        echo "$quota $period" > "$CGROUP_PATH/cpu.max"
        ok "CPU-квота установлена: ${CPU_QUOTA_PCT}% (quota=${quota}мкс / period=${period}мкс)"
    else
        warn "cpu.max не найден — CPU-квота не применена"
    fi

    local parent_subtree="$CGROUP_ROOT/cgroup.subtree_control"
    if [[ -f "$parent_subtree" ]]; then
        local current
        current=$(cat "$parent_subtree")
        [[ "$current" != *memory* ]] && echo "+memory" >> "$parent_subtree" 2>/dev/null || true
        [[ "$current" != *cpu*    ]] && echo "+cpu"    >> "$parent_subtree" 2>/dev/null || true
    fi
}

cleanup() {
    local exit_code=${1:-$?}
    log "Запуск процедуры очистки (exit code=${exit_code})..."

    # Убиваем все процессы, оставшиеся в cgroup (на случай, если все зависнет)
    if [[ -n "$CGROUP_PATH" && -d "$CGROUP_PATH" ]]; then
        local procs
        procs=$(cat "$CGROUP_PATH/cgroup.procs" 2>/dev/null || true)
        if [[ -n "$procs" ]]; then
            warn "Завершение оставшихся процессов в cgroup: $procs"
            # Отправляем SIGTERM, затем SIGKILL
            echo "$procs" | xargs -r kill -TERM 2>/dev/null || true
            sleep 0.3
            echo "$procs" | xargs -r kill -KILL 2>/dev/null || true
        fi

        # Удаляем cgroup (ядро не позволит, пока есть процессы)
        local attempts=0
        while [[ -d "$CGROUP_PATH" ]] && (( attempts < 10 )); do
            rmdir "$CGROUP_PATH" 2>/dev/null && break
            sleep 0.2
            (( attempts++ ))
        done

        if [[ -d "$CGROUP_PATH" ]]; then
            err "Не удалось удалить cgroup '$CGROUP_PATH' — удалите вручную:"
            err "  sudo rmdir $CGROUP_PATH"
        else
            ok "cgroup '${CGROUP_NAME}' успешно удалена"
        fi
    fi

    ok "Контейнер завершён с кодом ${exit_code}"
    exit "$exit_code"
}

run_container() {
    log "────────────────────────────────────────────────────"
    log "  Запуск контейнера '${CONTAINER_HOSTNAME}'"
    log "  Команда : ${CMD[*]}"
    log "  Память  : ${MEM_LIMIT_MB} МБ"
    log "  CPU     : ${CPU_QUOTA_PCT}%"
    log "  cgroup  : ${CGROUP_NAME}"
    log "────────────────────────────────────────────────────"

    # Скрипт, который выполняется внутри новых namespaces:
    #   1. Записывает свой PID в cgroup
    #   2. Монтирует /proc для корректного отображения PID-пространства
    #   3. Устанавливает hostname
    #   4. Выполняет команду пользователя
    local inner_script
    inner_script=$(cat <<INNER_EOF
#!/usr/bin/env bash
set -euo pipefail

echo \$\$ > "${CGROUP_PATH}/cgroup.procs"

mount -t proc proc /proc 2>/dev/null || true

hostname "${CONTAINER_HOSTNAME}"

exec "\${@}"
INNER_EOF
    )

    # unshare флаги:
    #   --pid  --fork   → PID namespace (fork нужен, чтобы PID 1 был у дочернего)
    #   --uts           → UTS namespace (свой hostname)
    #   --net           → NET namespace (изолированная сеть)
    #   --mount         → MNT namespace (изолированная таблица монтирований)
    #   --mount-proc    → автоматически перемонтирует /proc

    # Примечание: --mount-proc монтирует /proc для нового PID namespace,
    # поэтому отдельный mount в inner_script добавил как резервный вариант.

    local container_exit=0
    unshare \
        --pid \
        --fork \
        --uts \
        --net \
        --mount \
        --mount-proc \
        bash -c "$inner_script" -- "${CMD[@]}" || container_exit=$?

    return $container_exit
}

main() {
    parse_args "$@"
    check_requirements

    # Устанавливаем trap ДО создания cgroup, чтобы гарантировать очистку
    # при любом сигнале или ошибке скрипта
    trap 'cleanup $?' EXIT
    trap 'warn "Получен INT — завершение...";  exit 130' INT
    trap 'warn "Получен TERM — завершение..."; exit 143' TERM

    setup_cgroup

    local exit_code=0
    run_container || exit_code=$?

    exit $exit_code
}

main "$@"