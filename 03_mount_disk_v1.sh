#!/usr/bin/env bash
# ============================================================================
# 03_mount_disk.sh — подключение диска или RAID-массива к серверу Immich.
#
# Поддерживается:
#   - Обычный HDD/SSD с файловой системой.
#   - Раздел обычного диска (например /dev/sdb1).
#   - Программный RAID mdadm (например /dev/md0).
#
# Для RAID:
#   /dev/sdb1 ──┐
#              ├── RAID 1 (/dev/md0) ── ext4 ── /mnt/immich
#   /dev/sdc1 ──┘
#
# Запуск:
#   sudo bash 03_mount_disk.sh
#   sudo bash 03_mount_disk.sh /dev/md0 /mnt/immich
#
# ВНИМАНИЕ:
#   Форматирование уничтожает данные на выбранном устройстве.
#   Для RAID форматируется только массив, а не его физические участники.
# ============================================================================

set -euo pipefail

# ---- проверка прав -----------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
    echo "ОШИБКА: запусти скрипт через sudo: sudo bash $0"
    exit 1
fi

echo "==================================================================="
echo " ШАГ 3 из 6. Подключение диска с фотографиями."
echo "==================================================================="
echo

# ---- аргументы ---------------------------------------------------------------

DEV="${1:-}"
MOUNT_POINT="${2:-/mnt/immich}"

# ---- проверка точки монтирования --------------------------------------------

if [[ "${MOUNT_POINT}" != /* || "${MOUNT_POINT}" == "/" ]]; then
    echo "ОШИБКА: некорректная точка монтирования: ${MOUNT_POINT}"
    exit 1
fi

if [[ "${MOUNT_POINT}" =~ [[:space:]] ]]; then
    echo "ОШИБКА: пробелы в точке монтирования не поддерживаются."
    exit 1
fi

# ---- список устройств --------------------------------------------------------

echo "Сейчас на сервере такие диски и разделы:"
echo
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS,MODEL
echo

# ---- выбор устройства --------------------------------------------------------

if [[ -z "${DEV}" ]]; then
    echo "Введи устройство, которое нужно подключить."
    echo "Для RAID 1 указывай /dev/md0, а не физические диски."
    read -rp "Устройство: " DEV_ANSWER
    DEV="/dev/${DEV_ANSWER#/dev/}"
fi

[[ -b "${DEV}" ]] || {
    echo "ОШИБКА: ${DEV} — такого блочного устройства нет."
    exit 1
}

DEV="$(readlink -f "${DEV}")"

# ---- определение типа устройства --------------------------------------------

DEV_TYPE="$(lsblk -dnro TYPE "${DEV}")"

IS_RAID=0

if [[ "${DEV}" == /dev/md* ]]; then
    IS_RAID=1

    if ! command -v mdadm >/dev/null 2>&1; then
        echo "ОШИБКА: mdadm не установлен."
        exit 1
    fi

    echo
    echo "Обнаружен программный RAID."
    echo

    mdadm --detail "${DEV}"

    RAID_STATE="$(mdadm --detail "${DEV}" | awk -F ': ' '/State :/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
    RAID_LEVEL="$(mdadm --detail "${DEV}" | awk -F ': ' '/Raid Level :/ {print $2; exit}')"
    RAID_ACTIVE="$(mdadm --detail "${DEV}" | awk -F ': ' '/Active Devices :/ {print $2; exit}')"
    RAID_TOTAL="$(mdadm --detail "${DEV}" | awk -F ': ' '/Raid Devices :/ {print $2; exit}')"
    RAID_FAILED="$(mdadm --detail "${DEV}" | awk -F ': ' '/Failed Devices :/ {print $2; exit}')"

    if [[ "${RAID_LEVEL}" != "raid1" ]]; then
        echo "ОШИБКА: ожидается RAID 1, обнаружен ${RAID_LEVEL}."
        exit 1
    fi

    if [[ "${RAID_STATE}" != "clean" ||
          "${RAID_ACTIVE}" != "${RAID_TOTAL}" ||
          "${RAID_FAILED}" != "0" ]]; then

        echo
        echo "СТОП! RAID-массив не находится в полностью исправном состоянии."
        echo "State: ${RAID_STATE}"
        echo "Active: ${RAID_ACTIVE}/${RAID_TOTAL}"
        echo "Failed: ${RAID_FAILED}"
        echo
        echo "Форматирование и подключение отменены."
        exit 1
    fi

    echo
    echo "RAID 1 исправен. Можно продолжать."
else
    if [[ "${DEV_TYPE}" != "disk" && "${DEV_TYPE}" != "part" ]]; then
        echo "ОШИБКА: неподдерживаемый тип устройства: ${DEV_TYPE}"
        exit 1
    fi
fi

# ---- защита системного диска -------------------------------------------------

ROOT_SRC="$(findmnt -n -o SOURCE / | sed 's/\[.*//')"
ROOT_DISK="$(lsblk -rsno NAME "${ROOT_SRC}" 2>/dev/null | tail -n1 || true)"
PICK_DISK="$(lsblk -rsno NAME "${DEV}" 2>/dev/null | tail -n1 || true)"

if [[ -n "${ROOT_DISK}" ]]; then
    if [[ "${PICK_DISK}" == "${ROOT_DISK}" ]]; then
        echo
        echo "СТОП! Выбранное устройство связано с системным диском."
        echo "Устройство: ${DEV}"
        echo "Системный диск: /dev/${ROOT_DISK}"
        exit 1
    fi
fi

# ---- проверка существующего монтирования -------------------------------------

EXISTING_SRC="$(findmnt -n -o SOURCE "${MOUNT_POINT}" 2>/dev/null || true)"

if [[ -n "${EXISTING_SRC}" ]]; then
    EXISTING_REAL="$(readlink -f "${EXISTING_SRC}" 2>/dev/null || true)"

    if [[ "${EXISTING_REAL}" == "${DEV}" ]]; then
        echo
        echo "Устройство уже подключено:"
        findmnt "${MOUNT_POINT}"
        exit 0
    fi

    echo
    echo "СТОП! Точка ${MOUNT_POINT} уже занята:"
    findmnt "${MOUNT_POINT}"
    exit 1
fi

# ---- проверка примонтированных устройств -------------------------------------

MOUNTED="$(lsblk -nr -o MOUNTPOINTS "${DEV}" | grep -v '^$' || true)"

if [[ -n "${MOUNTED}" ]]; then
    echo
    echo "СТОП! На устройстве ${DEV} есть точки монтирования:"
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS "${DEV}"
    exit 1
fi

# ---- проверка разделов -------------------------------------------------------

if [[ "${IS_RAID}" -eq 1 ]]; then
    echo
    echo "RAID-массив ${DEV} рассматривается как единое устройство."
    echo "Его участники не являются разделами для выбора."
else
    PARTS="$(lsblk -rn -o NAME "${DEV}" | tail -n +2 | tr '\n' ' ')"

    if [[ -n "${PARTS}" ]]; then
        echo
        echo "На ${DEV} обнаружены разделы: ${PARTS}"
        echo
        echo "Выбери конкретный раздел, например /dev/sdb1."
        echo "Если это RAID, выбирай само устройство /dev/md0."
        exit 1
    fi
fi

# ---- проверка файловой системы -----------------------------------------------

FSTYPE="$(blkid -s TYPE -o value "${DEV}" 2>/dev/null || true)"

if [[ -z "${FSTYPE}" ]]; then
    echo
    echo "На устройстве ${DEV} файловая система не обнаружена."
    echo
    echo "Будет создана файловая система ext4."
    echo
    echo "!!! ВНИМАНИЕ: ВСЕ ДАННЫЕ НА УСТРОЙСТВЕ БУДУТ УНИЧТОЖЕНЫ !!!"
    echo

    if [[ "${IS_RAID}" -eq 1 ]]; then
        echo "Будет отформатирован RAID-массив ${DEV}."
        echo "Физические диски ${DEV} отдельно форматироваться не будут."
    fi

    read -rp "Если уверен — напиши слово ДА: " CONFIRM

    if [[ "${CONFIRM}" != "ДА" ]]; then
        echo "Отменено. Ничего не изменено."
        exit 1
    fi

    echo
    echo ">>> Форматирую ${DEV} в ext4..."

    mkfs.ext4 -L IMMICH "${DEV}"

    FSTYPE="ext4"
else
    echo
    echo "На устройстве ${DEV} уже есть файловая система: ${FSTYPE}."
    echo "Данные сохранятся."
fi

# ---- проверка UUID -----------------------------------------------------------

UUID="$(blkid -s UUID -o value "${DEV}" || true)"

if [[ -z "${UUID}" ]]; then
    echo "ОШИБКА: не удалось определить UUID устройства."
    exit 1
fi

echo
echo "UUID: ${UUID}"
echo "Файловая система: ${FSTYPE}"

# ---- проверка fstab ----------------------------------------------------------

if grep -qE "^[[:space:]]*UUID=${UUID}[[:space:]]" /etc/fstab; then
    echo
    echo "В /etc/fstab уже существует запись для этого UUID."
    echo "Обновляю её."
    cp -a /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d_%H%M%S)"
    sed -i "\|UUID=${UUID}[[:space:]]|d" /etc/fstab
else
    cp -a /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d_%H%M%S)"
fi

# ---- создание точки монтирования --------------------------------------------

mkdir -p "${MOUNT_POINT}"

# ---- запись в fstab ----------------------------------------------------------

echo
echo ">>> Добавляю запись в /etc/fstab..."

echo "UUID=${UUID} ${MOUNT_POINT} ${FSTYPE} defaults,nofail 0 2" >> /etc/fstab

# ---- проверка fstab ----------------------------------------------------------

if ! findmnt --verify --verbose; then
    echo
    echo "ОШИБКА: обнаружена проблема в /etc/fstab."
    echo "Восстанавливаю резервную копию."
    cp -a "$(ls -t /etc/fstab.backup.* | head -n1)" /etc/fstab
    exit 1
fi

# ---- монтирование ------------------------------------------------------------

echo
echo ">>> Монтирую ${DEV} в ${MOUNT_POINT}..."

systemctl daemon-reload >/dev/null 2>&1 || true

mount "${MOUNT_POINT}"

# ---- проверка ----------------------------------------------------------------

echo
echo ">>> Проверяю результат..."

ACTUAL_SRC="$(findmnt -n -o SOURCE "${MOUNT_POINT}")"
ACTUAL_UUID="$(blkid -s UUID -o value "${ACTUAL_SRC}" 2>/dev/null || true)"

if [[ "${ACTUAL_UUID}" != "${UUID}" ]]; then
    echo "ОШИБКА: смонтировано не то устройство!"
    echo "Ожидался UUID: ${UUID}"
    echo "Получен UUID: ${ACTUAL_UUID}"
    exit 1
fi

findmnt "${MOUNT_POINT}"
echo
df -h "${MOUNT_POINT}" | tail -n1

echo
echo "==================================================================="
echo " ГОТОВО!"
echo
echo " Устройство: ${DEV}"
echo " Файловая система: ${FSTYPE}"
echo " UUID: ${UUID}"
echo " Точка монтирования: ${MOUNT_POINT}"
echo
echo " Диск будет подключаться автоматически после перезагрузки."
echo
echo " Следующий шаг: 04_install_immich.sh"
echo "==================================================================="
