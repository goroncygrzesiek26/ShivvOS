#!/bin/bash

# ColorOS_port project

# For A-only and V/A-B (not tested) Devices

# Based on Android 14 

# Test Base ROM: OnePlus 8T (ColorOS_14.0.0.600)

# Test Port ROM: OnePlus 12 (ColorOS_14.0.0.810), OnePlus ACE3V(ColorOS_14.0.1.621) Realme GT Neo5 240W(RMX3708_14.0.0.800)

build_user="Bruce Teng"
build_host=$(hostname)

# Resolve every path relative to this checkout.  The original script used the
# caller's working directory, so invoking it from another directory silently
# selected the wrong tools/configuration and could clean unrelated files.
PORT_CALLER_CWD="$(pwd -P)"
PORT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
export PORT_PROJECT_ROOT="${PORT_ROOT}"

usage() {
    cat >&2 << 'EOF_USAGE'
Usage:
  ./port.sh [--clean] [--pack-only] [--system-only] <baserom> <portrom> [portrom2] [portparts]
  ./port.sh --repack [--copy-out] [--copy-out-dir <dir>] [partitions...|debloat]
  ./port.sh --flashable-zip --base-zip <zip> --out-zip <zip> [--imgs-dir <dir>] [--parts <p1,p2,...>] [--rom-title <text>] [--rom-build <text>]
  ./port.sh --update-zip <zip> [--imgs-dir <dir>] [--parts <p1,p2,...>] [partitions...]
EOF_USAGE
}

FORCE_CLEAN=0
ONLY_SYSTEM=0
PACK_ONLY=0
ACTION_MODE="port"
REPACK_COPY_OUT=""
FLASH_BASE_ZIP=""
FLASH_IMGS_DIR="build/portrom/images"
FLASH_OUT_ZIP=""
FLASH_PARTS=""
FLASH_ROM_TITLE=""
FLASH_ROM_BUILD=""
_port_args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --clean) FORCE_CLEAN=1 ;;
        --system-only) ONLY_SYSTEM=1 ;;
        --pack-only) PACK_ONLY=1 ;;
        --repack) ACTION_MODE="repack" ;;
        --copy-out) REPACK_COPY_OUT="AUTO" ;;
        --copy-out-dir)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            REPACK_COPY_OUT="$2"; shift ;;
        --flashable-zip) ACTION_MODE="flashable_zip" ;;
        --update-zip)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            ACTION_MODE="update_zip"; FLASH_OUT_ZIP="$2"; shift ;;
        --base-zip)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            FLASH_BASE_ZIP="$2"; shift ;;
        --imgs-dir)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            FLASH_IMGS_DIR="$2"; shift ;;
        --out-zip)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            FLASH_OUT_ZIP="$2"; shift ;;
        --parts)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            FLASH_PARTS="$2"; shift ;;
        --rom-title)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            FLASH_ROM_TITLE="$2"; shift ;;
        --rom-build)
            [[ $# -ge 2 ]] || { usage; exit 2; }
            FLASH_ROM_BUILD="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        --*) usage; printf 'Unknown option: %s\n' "$1" >&2; exit 2 ;;
        *) _port_args+=("$1") ;;
    esac
    shift
done
set -- "${_port_args[@]}"
if [[ "${ACTION_MODE}" == "port" ]]; then
    if [[ $# -lt 2 || $# -gt 4 ]]; then
        usage
        exit 2
    fi

    # Normalize local ROM paths before changing directory; URL arguments remain
    # untouched and are downloaded into the repository root below.
    _port_normalized=("$@")
    for _port_idx in 0 1 2; do
        [[ ${_port_idx} -lt ${#_port_normalized[@]} ]] || break
        _port_value="${_port_normalized[${_port_idx}]}"
        case "${_port_value}" in
            http://*|https://*|/*) ;;
            *) _port_normalized[${_port_idx}]="${PORT_CALLER_CWD}/${_port_value}" ;;
        esac
    done
    set -- "${_port_normalized[@]}"
fi

cd "${PORT_ROOT}" || exit 1
mkdir -p "${PORT_ROOT}/build"
work_dir="${PORT_ROOT}"
arch="$(uname -m)"
[[ "${arch}" == "arm64" ]] && arch="aarch64"
tools_dir="${PORT_ROOT}/bin/$(uname)/${arch}"
export PATH="${tools_dir}:${PORT_ROOT}/otatools/bin:${PATH}"

# Import functions from the remote repository's original root location.
# functions.sh now contains the optimized helpers while retaining the legacy
# names consumed by this monolithic script.
source "${PORT_ROOT}/functions.sh" || exit 1

PORT_LOG_FILE="${PORT_ROOT}/build/port.log"
banner
export PORT_LOG_FILE
PORT_LOCK_DIR="${PORT_ROOT}/build/.port.lock"
if [[ -d "${PORT_LOCK_DIR}" ]]; then
    old_pid=$(cat "${PORT_LOCK_DIR}/pid" 2>/dev/null || true)
    if [[ -n "${old_pid}" ]] && ! kill -0 "${old_pid}" 2>/dev/null; then
        rm -rf -- "${PORT_LOCK_DIR}"
    fi
fi
if ! mkdir "${PORT_LOCK_DIR}" 2>/dev/null; then
    error "another port task is already running"
    exit 1
fi
printf '%s\n' "$$" > "${PORT_LOCK_DIR}/pid"
_port_cleanup() {
    local rc=$?
    rm -rf -- "${PORT_LOCK_DIR}"
    exit "${rc}"
}
trap _port_cleanup EXIT
trap 'error "Script interrupted; stopping safely"; exit 130' INT TERM

check unzip aria2c 7z zip java python3 zstd bc xmlstarlet

# Parse only active key=value lines; do not source port_config as shell code.
port_config_get() {
    local key="$1"
    local default_value="${2:-}"
    local value
    value="$(awk -F= -v key="${key}" '
        /^[[:space:]]*#/ || index($0, "=") == 0 { next }
        {
            lhs=$1; sub(/^[[:space:]]+/, "", lhs); sub(/[[:space:]]+$/, "", lhs)
            if (lhs == key) { value=substr($0, index($0, "=")+1); sub(/^[[:space:]]+/, "", value); sub(/[[:space:]]+$/, "", value); print value; exit }
        }
    ' "${PORT_ROOT}/bin/port_config" 2>/dev/null)"
    [[ -n "${value}" ]] && printf '%s\n' "${value}" || printf '%s\n' "${default_value}"
}

# Values are intentionally explicit and safe by default.  In particular,
# KernelSU must never be enabled merely because a checked-in config line was
# copied from an older development tree.
port_partition="$(port_config_get partition_to_port 'system,system_ext,product,my_product,my_engineering,my_stock,my_heytap,my_carrier,my_region,my_bigball,my_manifest,my_company,my_preload')"
super_list="$(port_config_get possible_super_list 'system system_ext vendor product my_product odm my_engineering vendor_dlkm system_dlkm my_stock my_heytap my_carrier my_region my_bigball my_manifest my_company my_preload')"
repackext4="$(port_config_get repack_with_ext4 false)"
super_extended="$(port_config_get super_extended false)"
pack_with_dsu="$(port_config_get pack_with_dsu false)"
pack_method="$(port_config_get pack_method stock)"
ddr_type="$(port_config_get ddr_type '')"
reusabe_partition_list="$(port_config_get reusabe_partition_list '')"
remove_data_encryption="$(port_config_get remove_data_encryption false)"
enable_ksu="$(port_config_get enable_ksu false)"
ksu_repo_owner="$(port_config_get ksu_repo_owner tiann)"
ksu_repo_name="$(port_config_get ksu_repo_name KernelSU)"
if [[ "${repackext4}" == true ]]; then
    pack_type=EXT
elif [[ "${repackext4}" == false ]]; then
    pack_type=EROFS
else
    error "repack_with_ext4 must be true or false"
    exit 2
fi
if [[ "${enable_ksu}" != true && "${enable_ksu}" != false ]]; then
    error "enable_ksu must be true or false"
    exit 2
fi

_port_resolve_caller_path() {
    local val="$1"
    [[ -n "${val}" && "${val}" != /* ]] && printf '%s/%s\n' "${PORT_CALLER_CWD}" "${val}" || printf '%s\n' "${val}"
}

if [[ "${ACTION_MODE}" == "repack" ]]; then
    [[ -n "${REPACK_COPY_OUT}" && "${REPACK_COPY_OUT}" != "AUTO" ]] && REPACK_COPY_OUT="$(_port_resolve_caller_path "${REPACK_COPY_OUT}")"
    _port::run_repack_mode "${pack_type}" "${REPACK_COPY_OUT}" "$@"
    exit $?
elif [[ "${ACTION_MODE}" == "flashable_zip" ]]; then
    FLASH_BASE_ZIP="$(_port_resolve_caller_path "${FLASH_BASE_ZIP}")"
    FLASH_IMGS_DIR="$(_port_resolve_caller_path "${FLASH_IMGS_DIR}")"
    FLASH_OUT_ZIP="$(_port_resolve_caller_path "${FLASH_OUT_ZIP}")"
    _port::run_flashable_zip_mode "build" "${FLASH_BASE_ZIP}" "${FLASH_IMGS_DIR}" "${FLASH_OUT_ZIP}" "${FLASH_PARTS}" "${FLASH_ROM_TITLE}" "${FLASH_ROM_BUILD}"
    exit $?
elif [[ "${ACTION_MODE}" == "update_zip" ]]; then
    FLASH_IMGS_DIR="$(_port_resolve_caller_path "${FLASH_IMGS_DIR}")"
    FLASH_OUT_ZIP="$(_port_resolve_caller_path "${FLASH_OUT_ZIP}")"
    [[ -z "${FLASH_PARTS}" && $# -gt 0 ]] && FLASH_PARTS="$(IFS=','; echo "$*")"
    _port::run_flashable_zip_mode "update" "" "${FLASH_IMGS_DIR}" "${FLASH_OUT_ZIP}" "${FLASH_PARTS}" "" ""
    exit $?
fi

# Base ROM and port ROM passed as CLI arguments
baserom="${1:-}"
portrom="${2:-}"
portrom2="${3:-}"
portparts="${4:-}"

port_resolve_input() {
    local label="$1"
    local value="$2"
    local downloaded_name
    local downloaded_path
    if [[ "${value}" == http://* || "${value}" == https://* ]]; then
        blue "${label} URL detected, downloading"
        downloaded_name="$(basename "${value%%\?*}")"
        [[ -n "${downloaded_name}" && "${downloaded_name}" != "." && "${downloaded_name}" != "/" && "${downloaded_name}" != ".." ]] || {
            error "${label} URL has no valid file name"
            return 1
        }
        downloaded_path="${PORT_ROOT}/${downloaded_name}"
        if [[ ! -s "${downloaded_path}" ]]; then
            aria2c --max-download-limit=1024M --file-allocation=none -s10 -x10 -j10 \
                --dir="${PORT_ROOT}" --out="${downloaded_name}" "${value}" || {
                error "Download error"
                return 1
            }
        fi
        [[ -s "${downloaded_path}" ]] || {
            error "Download error"
            return 1
        }
        PORT_RESOLVED_INPUT="${downloaded_path}"
    elif [[ -f "${value}" ]]; then
        PORT_RESOLVED_INPUT="${value}"
    elif [[ -d "${value}" ]]; then
        PORT_RESOLVED_INPUT="$(cd "${value}" && pwd -P)"
    else
        error "${label}: Invalid parameter"
        return 1
    fi
    green "${label}: ${PORT_RESOLVED_INPUT}" "${label}: ${PORT_RESOLVED_INPUT}"
}

port_resolve_input "Base ROM" "${baserom}" || exit 1
baserom="${PORT_RESOLVED_INPUT}"
port_resolve_input "Port ROM" "${portrom}" || exit 1
portrom="${PORT_RESOLVED_INPUT}"
if [[ -n "${portrom2}" ]]; then
    port_resolve_input "Second Port ROM" "${portrom2}" || exit 1
    portrom2="${PORT_RESOLVED_INPUT}"
fi

# Fingerprints are used for safe extraction-cache reuse and are deliberately
# computed after any URL download has completed.
if [[ -d "${baserom}" ]]; then
    baserom_hash="$(ls -ln -- "${baserom}"/*.img 2>/dev/null | sha256sum | cut -d' ' -f1)"
else
    baserom_hash="$(port_rom_fingerprint "${baserom}")"
fi || {
    error "Unable to fingerprint BASEROM"
    exit 1
}
portrom_hash="$(port_rom_fingerprint "${portrom}")" || {
    error "Unable to fingerprint PORTROM"
    exit 1
}
portrom2_hash=""
if [[ -n "${portrom2}" ]]; then
    portrom2_hash="$(port_rom_fingerprint "${portrom2}")" || {
        error "Unable to fingerprint second PORTROM"
        exit 1
    }
fi

if [ "$(echo $baserom |grep ColorOS_)" != "" ];then
    device_code=$(basename $baserom |cut -d '_' -f 2)
else
    device_code="op8t"
fi

blue "Validating BASEROM.."

# Detect base ROM package type
if [[ -d "${baserom}" && -s "${baserom}/system.img" ]]; then
    baserom_type="img_dir"
elif unzip -l "${baserom}" | grep -q "payload.bin"; then
    baserom_type="payload"
    oplus_hex_nv_id=$(unzip -p "${baserom}" META-INF/com/android/metadata 2>/dev/null | grep "oplus_hex_nv_id=" | cut -d= -f2)
elif unzip -l "${baserom}" | grep -Eq "br$"; then
    baserom_type="br"
    oplus_hex_nv_id=$(unzip -p "${baserom}" META-INF/com/android/metadata 2>/dev/null | grep "oplus_hex_nv_id=" | cut -d= -f2)
elif unzip -l "${baserom}" | grep -Eq "\.img$"; then
    baserom_type="img"
else
    error "payload.bin / *.br / *.img not found, please use official OTA or fastboot package."
    exit 1
fi

green "Detected base package type: ${baserom_type}"


blue "Validating PORTROM.."

# Detect port ROM package type
if unzip -l "${portrom}" | grep -q "payload.bin"; then
    portrom_type="payload"
elif unzip -l "${portrom}" | grep -Eq "\.img$"; then
    portrom_type="img"
else
    error "payload.bin or *.img not found, please use an official ROM package containing system.img as PORTROM."
    exit 1
fi

sanitize_build_label() {
    local value="${1:-}"
    value="${value//[^A-Za-z0-9._-]/_}"
    value="${value:0:128}"
    case "${value}" in
        ""|"."|"..") value="rom" ;;
    esac
    printf '%s' "${value}"
}

# Extract build version info (if metadata is present)
if unzip -l "${portrom}" | grep -q "META-INF/com/android/metadata"; then
    version_name=$(unzip -p "${portrom}" META-INF/com/android/metadata 2>/dev/null | grep "version_name=" | cut -d= -f2)
    ota_version=$(unzip -p "${portrom}" META-INF/com/android/metadata 2>/dev/null | grep "ota_version=" | cut -d= -f2)
else
    version_name="$(basename "${portrom%.*}")"
    ota_version="V16.0.0"
fi
version_name="$(sanitize_build_label "${version_name}")"

green "ROM validation passed. Type: ${portrom_type}"
[[ -n "${version_name}" ]] && echo "Version: ${version_name}"


mix_port=false
if [[ -n "${portrom2}" ]]; then
    mix_port=true
fi

if [[ -n "${portparts}" ]]; then
    read -r -a mix_port_part <<< "${portparts}"
else
    mix_port_part=("my_stock" "my_region" "my_manifest" "my_product")
fi

if [[ $mix_port == true ]];then
    blue "Hybrid dual-port ROM mode enabled"
    blue "Validating PORTROM.."
    if unzip -l "${portrom2}" | grep -q "payload.bin"; then
        green "ROM validation passed."
        portrom2_type="payload"
        version_name2=$(unzip -p "${portrom2}" META-INF/com/android/metadata 2>/dev/null | grep "version_name=" | cut -d = -f2)
        [[ -n "${version_name2}" ]] || version_name2="$(basename "${portrom2%.*}")"
    elif unzip -l "${portrom2}" | grep -Eq "\.img$"; then
        portrom2_type="img"
        version_name2="$(basename "${portrom2%.*}")"
    else
        error "payload.bin or *.img not found, please use an official ROM package containing system.img as PORTROM."
        exit 1
    fi
    version_name2="$(sanitize_build_label "${version_name2}")"
fi
green "ROM validation passed."

blue "Cleaning up.."

if [[ "${FORCE_CLEAN}" -eq 1 ]]; then
    # --clean is deliberately scoped to the project cache; never broaden it
    # to the caller's working directory or to downloaded input archives.
    if [[ -d "${PORT_ROOT}/build/cache/roms" ]]; then
        find "${PORT_ROOT}/build/cache/roms" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    fi
fi
rm -rf app
rm -rf tmp
rm -rf config
rm -rf build/baserom/
rm -rf build/portrom/
find . -type d -name 'ColorOS_*' |xargs rm -rf

green "Files cleaned up."
mkdir -p build/baserom/images/

mkdir -p build/portrom/images/

mkdir tmp 
export TMPDIR=$work_dir/tmp/
# Content-addressed base-image cache.  BR packages also carry firmware and
# other non-image entries, so only payload/img inputs use the image-only cache;
# BR extraction keeps its complete legacy path below.
baserom_cache_path=""
baserom_cache_hit=false
if [[ "${baserom_type}" != "br" ]]; then
    baserom_cache_path="$(port_cache_dir baserom "${baserom_hash}")"
    if port_cache_has_images "${baserom_cache_path}" "system,product,system_ext,my_product,my_manifest"; then
        baserom_cache_hit=true
        mkdir -p build/baserom/images/
        cp -f -- "${baserom_cache_path}"/*.img build/baserom/images/ || exit 1
        green "BASEROM cache hit; skipping extraction"
    fi
fi
# ===== Extract Base ROM =====
if [[ "${baserom_cache_hit}" == true ]]; then
    :
elif [[ "${baserom_type}" == 'img_dir' ]]; then
    blue "Using local BASEROM image directory: ${baserom}"
    cp -f -- "${baserom}"/*.img build/baserom/images/ || exit 1
    baserom_cache_hit=true
    green "BASEROM images copied."
elif [[ ${baserom_type} == 'payload' ]]; then
    blue "Extracting files from BASEROM [payload.bin]"   
    payload-extract extract -o build/baserom/images/ -p vendor,my_product,system,odm,system_ext,product,my_manifest,my_stock "${baserom}" || {
        error "Failed to extract BASEROM payload"
        exit 1
    }
    green "[payload.bin] extracted."

elif [[ ${baserom_type} == 'br' ]]; then
    blue "Extracting files from BASEROM [*.new.dat.br]"
    unzip -qo "${baserom}" -d build/baserom || {
        error "Extracting [new.dat.br] error"
        exit 1
    }
    green "[new.dat.br] extracted."

    blue "Unpacking BASEROM [new.dat.br]"
    # Normalize numeric payload chunk filenames
    for file in build/baserom/*; do
        filename=$(basename -- "$file")
        extension="${filename##*.}"
        name="${filename%.*}"

        if [[ $name =~ [0-9] ]]; then
            new_name=$(echo "$name" | sed 's/[0-9]\+\(\.[^0-9]\+\)/\1/g' | sed 's/\.\./\./g')
            mv -fv "$file" "build/baserom/${new_name}.${extension}"
        fi
    done

    # Convert images to raw .img format
    for i in ${super_list}; do 
        if [[ -f build/baserom/${i}.new.dat.br ]]; then
            "${tools_dir}/brotli" -d "build/baserom/${i}.new.dat.br" >/dev/null 2>&1 || {
                error "Failed to decompress ${i}.new.dat.br"
                exit 1
            }
            python3 "${tools_dir}/sdat2img.py" \
                build/baserom/${i}.transfer.list \
                build/baserom/${i}.new.dat \
                build/baserom/images/${i}.img >/dev/null 2>&1 || {
                error "Failed to convert ${i} to an image"
                exit 1
            }
            rm -rf build/baserom/${i}.new.dat* build/baserom/${i}.transfer.list build/baserom/${i}.patch.*
        fi
    done
    green "[new.dat.br] unpack complete."

elif [[ ${baserom_type} == 'img' ]]; then
    blue "Extracting BASEROM containing .img files"
    mkdir -p build/baserom/images/
    unzip -qo "${baserom}" -d build/baserom/tmp/ || {
        error "Extracting BASEROM error"
        exit 1
    }
    # Move all extracted .img files
    find build/baserom/tmp/ -type f -name "*.img" -exec mv -fv {} build/baserom/images/ \;
    rm -rf build/baserom/tmp/
    green "[*.img] extracted."
else
    error "Unknown base package type: ${baserom_type}"
    exit 1
fi

if [[ "${baserom_cache_hit}" != true && "${baserom_type}" != "br" ]]; then
    port_cache_store_images "${baserom_cache_path}" "build/baserom/images" \
        "${baserom_hash}" baserom "${device_code}" || \
        yellow "Unable to write base cache; continuing"
fi


# ===== Extract Port ROM =====
# A cache entry is keyed by the archive digest and may be a full or partial
# hit.  Partial hits copy the known images first and extract only the missing
# partitions, which keeps large payload extraction resumable.
port_cache_path="$(port_cache_dir portrom "${portrom_hash}")"
portrom_cache_dir="${port_cache_path}/"
port_version_cache_valid=false
port_cache_hit=""
port_cache_source=""
if [[ -n "${version_name}" && -d "build/${version_name}" && \
      -f "build/${version_name}/.source.sha256" && \
      "$(< "build/${version_name}/.source.sha256")" == "${portrom_hash}" ]]; then
    if port_cache_has_images "build/${version_name}" "${port_partition}"; then
        port_version_cache_valid=true
        port_cache_hit=full
        port_cache_source="build/${version_name}"
    else
        yellow "Port cache is incomplete; extracting again"
        rm -rf -- "build/${version_name}"
    fi
elif [[ -n "${version_name}" && -d "build/${version_name}" ]]; then
    yellow "Port cache source digest changed; extracting again"
    rm -rf -- "build/${version_name}"
fi
if [[ "${port_version_cache_valid}" != true ]] && port_cache_has_images "${port_cache_path}" "${port_partition}"; then
    port_cache_hit=full
    port_cache_source="${port_cache_path}"
fi

if [[ "${port_cache_hit}" == full ]]; then
    blue "SHA-256 verified port cache hit; skipping extraction"
    mkdir -p "build/${version_name}" build/portrom/images/
    if [[ "${port_cache_source}" != "build/${version_name}" ]]; then
        cp -f -- "${port_cache_source}"/*.img "build/${version_name}/" 2>/dev/null || true
    fi
    cp -f -- "${port_cache_source}"/*.img build/portrom/images/
    printf '%s\n' "${portrom_hash}" > "build/${version_name}/.source.sha256"
else
    mkdir -p "build/${version_name}" build/portrom/images/
    extract_parts="${port_partition}"
    if [[ -d "${port_cache_path}" ]]; then
        IFS=',' read -r -a _requested_parts <<< "${port_partition}"
        extract_parts=""
        for _requested_part in "${_requested_parts[@]}"; do
            [[ -n "${_requested_part}" ]] || continue
            if [[ -s "${port_cache_path}/${_requested_part}.img" ]]; then
                cp -f -- "${port_cache_path}/${_requested_part}.img" "build/${version_name}/${_requested_part}.img" || exit 1
                cp -f -- "${port_cache_path}/${_requested_part}.img" build/portrom/images/ || exit 1
            else
                extract_parts+="${_requested_part},"
            fi
        done
        extract_parts="${extract_parts%,}"
        [[ -n "${extract_parts}" ]] && blue "PORTROM partial cache hit; extracting [${extract_parts}]"
    fi

    if [[ ${portrom_type} == 'payload' ]]; then
        if [[ -n "${extract_parts}" ]]; then
            # payload-extract rejects names that are not present.  Filter a
            # partial request against the payload manifest first so optional
            # empty partitions remain available to the later pack stage.
            _payload_available="$(payload-extract list "${portrom}" 2>/dev/null | tail -n +3 | awk '{print $1}')"
            _payload_extract_parts=""
            IFS=',' read -r -a _payload_requested <<< "${extract_parts}"
            for _payload_part in "${_payload_requested[@]}"; do
                printf '%s\n' "${_payload_available}" | grep -qx "${_payload_part}" && _payload_extract_parts+="${_payload_part},"
            done
            _payload_extract_parts="${_payload_extract_parts%,}"
            if [[ -n "${_payload_extract_parts}" ]]; then
                blue "Extracting PORTROM [payload.bin]"
                payload-extract extract -p "${_payload_extract_parts}" -o "build/${version_name}/" "${portrom}" || exit 1
                cp -f -- "build/${version_name}"/*.img build/portrom/images/ 2>/dev/null || true
            else
                blue "Missing partitions are not in payload; skipping extraction"
            fi
        fi
        green "[payload.bin] extracted."
    elif [[ ${portrom_type} == 'img' ]]; then
        if [[ -n "${extract_parts}" ]]; then
            blue "Extracting PORTROM containing .img files"
            IFS=',' read -r -a _requested_parts <<< "${extract_parts}"
            declare -a unzip_targets=()
            while IFS= read -r _zip_entry; do
                _zip_base="${_zip_entry##*/}"
                for _requested_part in "${_requested_parts[@]}"; do
                    [[ "${_zip_base}" == "${_requested_part}.img" ||
                       "${_zip_base}" == "${_requested_part}_a.img" ||
                       "${_zip_base}" == "${_requested_part}_b.img" ]] && unzip_targets+=("${_zip_entry}")
                done
            done < <(unzip -Z1 "${portrom}" 2>/dev/null)
            if [[ ${#unzip_targets[@]} -eq 0 ]]; then
                error "No requested partition images found in PORTROM"
                exit 1
            fi
            if ! unzip -qo "${portrom}" "${unzip_targets[@]}" -d "build/${version_name}/"; then
                error "Failed to extract selected images from PORTROM"
                exit 1
            fi
            find "build/${version_name}/" -type f -name "*.img" -exec cp -f -- {} build/portrom/images/ \;
            green "[*.img] extracted."
        fi
    else
        error "Unknown port package type: ${portrom_type}"
        exit 1
    fi
    printf '%s\n' "${portrom_hash}" > "build/${version_name}/.source.sha256"
    port_cache_store_images "${port_cache_path}" "build/${version_name}" "${portrom_hash}" portrom "${version_name}" || \
        yellow "Unable to write port cache; continuing with extracted files"
fi

port_version2_cache_valid=false
port_cache_path2=""
portrom2_cache_dir=""
if [[ -n "${version_name2}" ]]; then
    port_cache_path2="$(port_cache_dir portrom2 "${portrom2_hash}")"
    portrom2_cache_dir="${port_cache_path2}/"
    port_cache2_hit=""
    port_cache2_source=""
    if [[ -n "${version_name2}" && -d "build/${version_name2}" && \
          -f "build/${version_name2}/.source.sha256" && \
          "$(< "build/${version_name2}/.source.sha256")" == "${portrom2_hash}" ]] && \
       port_cache_has_images "build/${version_name2}" "$(IFS=','; echo "${mix_port_part[*]}")"; then
        port_cache2_hit=full
        port_cache2_source="build/${version_name2}"
    elif [[ -d "${port_cache_path2}" ]] && \
         port_cache_has_images "${port_cache_path2}" "$(IFS=','; echo "${mix_port_part[*]}")"; then
        port_cache2_hit=full
        port_cache2_source="${port_cache_path2}"
    fi

    if [[ "${port_cache2_hit}" == full ]]; then
        blue "SHA-256 verified second port cache hit"
        mkdir -p "build/${version_name2}" build/portrom/images/
        for _mix_part in "${mix_port_part[@]}"; do
            if [[ "${port_cache2_source}" != "build/${version_name2}" ]]; then
                cp -f -- "${port_cache2_source}/${_mix_part}.img" "build/${version_name2}/" || exit 1
            fi
            cp -f -- "${port_cache2_source}/${_mix_part}.img" build/portrom/images/ || exit 1
        done
        printf '%s\n' "${portrom2_hash}" > "build/${version_name2}/.source.sha256"
        port_version2_cache_valid=true
    else
        mkdir -p "build/${version_name2}" build/portrom/images/
        extract2_parts=""
        for _mix_part in "${mix_port_part[@]}"; do
            [[ -n "${_mix_part}" ]] || continue
            if [[ -s "${port_cache_path2}/${_mix_part}.img" ]]; then
                cp -f -- "${port_cache_path2}/${_mix_part}.img" "build/${version_name2}/${_mix_part}.img" || exit 1
                cp -f -- "${port_cache_path2}/${_mix_part}.img" build/portrom/images/ || exit 1
            else
                extract2_parts+="${_mix_part},"
            fi
        done
        extract2_parts="${extract2_parts%,}"
        if [[ ${portrom2_type} == 'payload' ]]; then
            if [[ -n "${extract2_parts}" ]]; then
                _payload2_available="$(payload-extract list "${portrom2}" 2>/dev/null | tail -n +3 | awk '{print $1}')"
                _payload2_extract_parts=""
                IFS=',' read -r -a _payload2_requested <<< "${extract2_parts}"
                for _payload2_part in "${_payload2_requested[@]}"; do
                    printf '%s\n' "${_payload2_available}" | grep -qx "${_payload2_part}" && _payload2_extract_parts+="${_payload2_part},"
                done
                _payload2_extract_parts="${_payload2_extract_parts%,}"
                if [[ -n "${_payload2_extract_parts}" ]]; then
                    payload-extract extract -p "${_payload2_extract_parts}" -o "build/${version_name2}/" "${portrom2}" || exit 1
                    for _mix_part in "${mix_port_part[@]}"; do
                        [[ -s "build/${version_name2}/${_mix_part}.img" ]] || continue
                        cp -f -- "build/${version_name2}/${_mix_part}.img" build/portrom/images/ || exit 1
                    done
                fi
            fi
        elif [[ ${portrom2_type} == 'img' && -n "${extract2_parts}" ]]; then
            IFS=',' read -r -a _mix_requested <<< "${extract2_parts}"
            declare -a unzip_targets2=()
            while IFS= read -r _zip_entry; do
                _zip_base="${_zip_entry##*/}"
                for _mix_part in "${_mix_requested[@]}"; do
                    [[ "${_zip_base}" == "${_mix_part}.img" ||
                       "${_zip_base}" == "${_mix_part}_a.img" ||
                       "${_zip_base}" == "${_mix_part}_b.img" ]] && unzip_targets2+=("${_zip_entry}")
                done
            done < <(unzip -Z1 "${portrom2}" 2>/dev/null)
            if [[ ${#unzip_targets2[@]} -gt 0 ]]; then
                unzip -qo "${portrom2}" "${unzip_targets2[@]}" -d "build/${version_name2}/" || exit 1
                find "build/${version_name2}/" -type f -name "*.img" -exec cp -f -- {} build/portrom/images/ \;
            fi
        fi
        printf '%s\n' "${portrom2_hash}" > "build/${version_name2}/.source.sha256"
        port_cache_store_images "${port_cache_path2}" "build/${version_name2}" "${portrom2_hash}" portrom2 "${version_name2}" || \
            yellow "Unable to write second port cache; continuing"
    fi
fi

if [[ -n ${version_name} ]] && [[ -n ${version_name2} ]];then
    app_patch_folder=${version_name2}
elif [[ -n ${version_name} ]];then
    app_patch_folder=${version_name}
fi

if [[ -n "${app_patch_folder:-}" ]]; then
    patch_stamp=$(cat port.sh functions.sh bin/*.py 2>/dev/null | sha256sum | cut -d' ' -f1)
    if [[ -d "build/${app_patch_folder}/patched" && "$(cat "build/${app_patch_folder}/patched/.port_stamp" 2>/dev/null)" != "${patch_stamp}" ]]; then
        yellow "Patch scripts changed since cache was built; discarding stale cached APKs"
        rm -rf "build/${app_patch_folder}/patched"
    fi
    mkdir -p "build/${app_patch_folder}/patched"
    printf '%s\n' "${patch_stamp}" > "build/${app_patch_folder}/patched/.port_stamp"
fi

for part in system product system_ext my_product my_manifest; do
    if [[ -d "build/baserom/images/${part}" ]]; then
        if [[ -f "build/baserom/images/${part}/.unpacked.done" ]]; then
            yellow "Skipping completed BASEROM partition [${part}]"
            continue
        fi
        yellow "Removing incomplete BASEROM partition [${part}]"
        rm -rf -- "build/baserom/images/${part}"
    fi
    if [[ ! -s "build/baserom/images/${part}.img" ]]; then
        error "BASEROM is missing required ${part}.img"
        exit 1
    fi
    extract_partition "build/baserom/images/${part}.img" build/baserom/images || exit 1
    if [[ -d "build/baserom/images/${part}" ]]; then
        : > "build/baserom/images/${part}/.unpacked.done"
    fi
done

# Move those to portrom folder. We need to pack those imgs into final port rom
for image in vendor odm my_company my_preload system_dlkm vendor_dlkm my_engineering; do
    if [[ -f "build/baserom/images/${image}.img" ]]; then
        mv -f "build/baserom/images/${image}.img" "build/portrom/images/${image}.img" || exit 1

        # Extracting vendor at first, we need to determine which super parts to pack from Baserom fstab. 
        if [[ -d "build/portrom/images/${image}" && -f "build/portrom/images/${image}/.unpacked.done" ]]; then
            yellow "Skipping completed BASEROM partition [${image}]"
        else
            [[ -d "build/portrom/images/${image}" ]] && rm -rf -- "build/portrom/images/${image}"
            extract_partition "build/portrom/images/${image}.img" build/portrom/images/ || exit 1
            if [[ -d "build/portrom/images/${image}" ]]; then
                : > "build/portrom/images/${image}/.unpacked.done"
            fi
        fi

    fi
done

if [ ! -d build/portrom/images/system_dlkm ];then
    if [[ -z "${super_list}" || "${super_list}" == *"vendor"* ]]; then
        super_list="system system_ext vendor product my_product odm my_engineering my_stock my_heytap my_carrier my_region my_bigball my_manifest my_company my_preload"
    fi
fi
# Extract the partitions list that need to pack into the super.img
#super_list=$(sed '/^#/d;/^\//d;/overlay/d;/^$/d;/\^loop/d' build/portrom/images/vendor/etc/fstab.qcom \
#                | awk '{ print $1}' | sort | uniq)

# Unpack partition images
green "Starting extract portrom partition from img"
_port_extract_failed=0
_port_extract_pids=()
for part in ${super_list}; do
    # Check if partition is in skip_list1 or skip_list2
#    if [[ " ${skip_list1[@]} " =~ " ${part} " ]] || [[ " ${skip_list2[@]} " =~ " ${part} " ]]; then
 #       yellow "Skip [${part}], already reused from patched image"
  #      continue
   # fi
    # Skip already extraced parts from BASEROM
    if [[ -d "build/portrom/images/${part}" && ! -f "build/portrom/images/${part}/.unpacked.done" ]]; then
        yellow "Removing incomplete partition directory [${part}]"
        rm -rf -- "build/portrom/images/${part}"
    fi
    if [[ ! -d "build/portrom/images/${part}" || ! -f "build/portrom/images/${part}/.unpacked.done" ]]; then
        if [[ ! -s "build/portrom/images/${part}.img" ]]; then
            if [[ "${part}" == my_preload || "${part}" == my_company ]]; then
                blue "Optional partition [${part}] absent; packing stage will handle it"
                continue
            fi
            error "PORTROM is missing required partition image [${part}.img]"
            _port_extract_failed=1
            continue
        fi
        blue "Extracting [${part}]"

        (
        extract_partition "${work_dir}/build/portrom/images/${part}.img" "${work_dir}/build/portrom/images/" && \
        : > "${work_dir}/build/portrom/images/${part}/.unpacked.done" && \
        rm -f -- "${work_dir}/build/baserom/images/${part}.img"
        ) &
        _port_extract_pids+=("$!")
    else
        yellow "Skip extracting [${part}] from PORTROM"
    fi
done
for _port_extract_pid in "${_port_extract_pids[@]}"; do
    wait "${_port_extract_pid}" || _port_extract_failed=1
done
if [[ "${_port_extract_failed}" -ne 0 ]]; then
    error "Partition extraction failed"
    exit 1
fi
rm -rf config

blue "Fetching ROM build prop."

# Detect tablet mode before changing the port properties.  A base/port
# mismatch is recorded for diagnostics so device-specific overlays can choose
# not to cross tablet and phone resource sets accidentally.
stock_build_characteristics=""
if [[ -f build/baserom/images/my_product/build.prop ]]; then
    stock_build_characteristics=$(grep -m1 '^ro\.build\.characteristics=' \
        build/baserom/images/my_product/build.prop | cut -d= -f2)
fi
if [[ -z "${stock_build_characteristics}" && -f build/baserom/images/product/build.prop ]]; then
    stock_build_characteristics=$(grep -m1 '^ro\.build\.characteristics=' \
        build/baserom/images/product/build.prop | cut -d= -f2)
fi
port_build_characteristics=""
if [[ -f build/portrom/images/my_product/build.prop ]]; then
    port_build_characteristics=$(grep -m1 '^ro\.build\.characteristics=' \
        build/portrom/images/my_product/build.prop | cut -d= -f2)
fi
if [[ -z "${port_build_characteristics}" && -f build/portrom/images/product/build.prop ]]; then
    port_build_characteristics=$(grep -m1 '^ro\.build\.characteristics=' \
        build/portrom/images/product/build.prop | cut -d= -f2)
fi
stock_is_tablet=false
port_is_tablet=false
[[ "${stock_build_characteristics}" == tablet ]] && stock_is_tablet=true
[[ "${port_build_characteristics}" == tablet ]] && port_is_tablet=true
tablet_mode_cross=false
[[ "${stock_is_tablet}" != "${port_is_tablet}" ]] && tablet_mode_cross=true
green "Tablet - Stock: [${stock_is_tablet}] Port: [${port_is_tablet}] Cross: [${tablet_mode_cross}]"

# Android version
base_android_version=$(< build/baserom/images/system/system/build.prop grep "ro.build.version.release" |awk 'NR==1' |cut -d '=' -f 2)
port_android_version=$(< build/portrom/images/system/system/build.prop grep "ro.build.version.release" |awk 'NR==1' |cut -d '=' -f 2)
green "Android Version: BASEROM:[Android ${base_android_version}], PORTROM [Android ${port_android_version}]"

# SDK level
base_android_sdk=$(< build/baserom/images/system/system/build.prop grep "ro.system.build.version.sdk" |awk 'NR==1' |cut -d '=' -f 2)
port_android_sdk=$(< build/portrom/images/system/system/build.prop grep "ro.system.build.version.sdk" |awk 'NR==1' |cut -d '=' -f 2)
green "SDK Verson: BASEROM: [SDK ${base_android_sdk}], PORTROM: [SDK ${port_android_sdk}]"

# ROM version
base_rom_version=$(<  build/baserom/images/my_manifest/build.prop grep "ro.build.display.ota" | awk 'NR==1' | cut -d '=' -f 2 | cut -d "_" -f 2-)
port_rom_version=$(<  build/portrom/images/my_manifest/build.prop grep "ro.build.display.ota" | awk 'NR==1' | cut -d '=' -f 2 | cut -d "_" -f 2-)
green "ROM Version: BASEROM: [${base_rom_version}], PORTROM: [${port_rom_version}] "

# Detect ColorOS version

base_device_code=$(< build/baserom/images/my_manifest/build.prop grep "ro.oplus.version.my_manifest" | awk 'NR==1' | cut -d '=' -f 2 | cut -d "_" -f 1)
port_device_code=$(< build/portrom/images/my_manifest/build.prop grep "ro.oplus.version.my_manifest" | awk 'NR==1' | cut -d '=' -f 2 | cut -d "_" -f 1)

green "Device Code: BASEROM: [${base_device_code}], PORTROM: [${port_device_code}]"
# Device codename
base_product_device=$(< build/baserom/images/my_manifest/build.prop grep "ro.product.device" |awk 'NR==1' |cut -d '=' -f 2)
port_product_device=$(< build/portrom/images/my_manifest/build.prop grep "ro.product.device" |awk 'NR==1' |cut -d '=' -f 2)
green "Product Device: BASEROM: [${base_product_device}], PORTROM: [${port_product_device}]"

base_product_name=$(< build/baserom/images/my_manifest/build.prop grep "ro.product.name" |awk 'NR==1' |cut -d '=' -f 2)
port_product_name=$(< build/portrom/images/my_manifest/build.prop grep "ro.product.name" |awk 'NR==1' |cut -d '=' -f 2)
green "Product Name: BASEROM: [${base_product_name}], PORTROM: [${port_product_name}]"

base_product_model=$(< build/baserom/images/my_manifest/build.prop grep "ro.product.model" |awk 'NR==1' |cut -d '=' -f 2)
port_product_model=$(< build/portrom/images/my_manifest/build.prop grep "ro.product.model" |awk 'NR==1' |cut -d '=' -f 2)
green "Product Model: BASEROM: [${base_product_model}], PORTROM: [${port_product_model}]"
if grep -q "ro.vendor.oplus.market.name" build/baserom/images/my_manifest/build.prop;then
    base_market_name=$(< build/baserom/images/my_manifest/build.prop grep "ro.vendor.oplus.market.name" |awk 'NR==1' |cut -d '=' -f 2)
else
    base_market_name=$(< build/portrom/images/odm/build.prop grep "ro.vendor.oplus.market.name" |awk 'NR==1' |cut -d '=' -f 2)
fi

if grep -q "ro.vendor.oplus.market.enname" build/baserom/images/my_manifest/build.prop;then
    base_market_enname=$(< build/baserom/images/my_manifest/build.prop grep "ro.vendor.oplus.market.enname" |awk 'NR==1' |cut -d '=' -f 2)
else
    base_market_enname=$(< build/portrom/images/odm/build.prop grep "ro.vendor.oplus.market.enname" |awk 'NR==1' |cut -d '=' -f 2)
fi

port_market_name=$(grep -r --include="*.prop"  --exclude-dir="odm" "ro.vendor.oplus.market.name" build/portrom/images/ | head -n 1 | awk "NR==1" | cut -d "=" -f2)

green "Market Name: BASEROM: [${base_market_name}], PORTROM: [${port_market_name}]"

base_my_product_type=$(< build/baserom/images/my_product/build.prop grep "ro.oplus.image.my_product.type" |awk 'NR==1' |cut -d '=' -f 2)
port_my_product_type=$(< build/portrom/images/my_product/build.prop grep "ro.oplus.image.my_product.type" |awk 'NR==1' |cut -d '=' -f 2)

green "My_Product Type: BASEROM: [${base_my_product_type}], PORTROM: [${port_my_product_type}]"

target_display_id=$(< build/portrom/images/my_manifest/build.prop grep "ro.build.display.id=" |awk 'NR==1' |cut -d '=' -f 2 | sed "s/$port_device_code/$base_device_code/g")

target_display_id_show=$(< build/portrom/images/my_manifest/build.prop grep "ro.build.display.id.show" |awk 'NR==1' |cut -d '=' -f 2 | sed "s/$port_device_code/$base_device_code/g") 

base_vendor_brand=$(< build/baserom/images/my_manifest/build.prop grep "ro.product.vendor.brand" |awk 'NR==1' |cut -d '=' -f 2)
port_vendor_brand=$(< build/portrom/images/my_manifest/build.prop grep "ro.product.vendor.brand" |awk 'NR==1' |cut -d '=' -f 2)

port_ssi_brand=$(< build/portrom/images/system_ext/etc/build.prop grep "ro.oplus.image.system_ext.brand" |awk 'NR==1' |cut -d '=' -f 2)

base_product_first_api_level=$(< build/baserom/images/my_manifest/build.prop grep "ro.product.first_api_level" |awk 'NR==1' |cut -d '=' -f 2)
port_product_first_api_level=$(< build/portrom/images/my_manifest/build.prop grep "ro.product.first_api_level" |awk 'NR==1' |cut -d '=' -f 2)

base_device_family=$(< build/baserom/images/my_product/build.prop grep "ro.build.device_family" |awk 'NR==1' |cut -d '=' -f 2)
target_device_family=$(< build/portrom/images/my_product/build.prop grep "ro.build.device_family" |awk 'NR==1' |cut -d '=' -f 2)

# Security Patch Date
portrom_version_security_patch=$(< build/portrom/images/my_manifest/build.prop grep "ro.build.version.security_patch" |awk 'NR==1' |cut -d '=' -f 2 )
port_oplusrom_version=$(< build/portrom/images/my_product/build.prop grep "ro.build.version.oplusrom.confidential" |awk 'NR==1' |cut -d '=' -f 2 )

port_release_or_codename=$(< build/portrom/images/my_manifest/build.prop grep "ro.build.version.release_or_codename" |awk 'NR==1' |cut -d '=' -f 2)
    
#regionmark=$(< build/portrom/images/my_bigball/etc/region/build.prop grep "ro.vendor.oplus.regionmark" |awk 'NR==1' |cut -d '=' -f 2)
regionmark=$(find build/portrom/images/ -name build.prop -exec grep -m1 "ro.vendor.oplus.regionmark=" {} \; -quit | cut -d '=' -f2)

base_regionmark=$(find build/baserom/images/ -name build.prop -exec grep -m1 "ro.vendor.oplus.regionmark=" {} \; -quit | cut -d '=' -f2)
if [ -z "$base_regionmark" ]; then
  base_regionmark=$(find build/baserom/images/ -name build.prop -exec grep -m1 "ro.oplus.image.my_region.type=" {} \; -quit | cut -d '=' -f2 | cut -d '_' -f1)
fi

base_ab_partitions=$(< build/baserom/images/my_manifest/build.prop grep "ro.product.ab_ota_partitions" |awk 'NR==1' |cut -d '=' -f 2)

vendor_cpu_abilist32=$(< build/portrom/images/vendor/build.prop grep "ro.vendor.product.cpu.abilist32" |awk 'NR==1' |cut -d '=' -f 2 )

base_area=$(grep -r --include="*.prop" --exclude-dir="odm" "ro.oplus.image.system_ext.area" build/baserom/images/ | head -n1 | cut -d "=" -f2 | tr -d '\r')
base_brand=$(grep -r --include="*.prop" --exclude-dir="odm" "ro.oplus.image.system_ext.brand" build/baserom/images/ | head -n1 | cut -d "=" -f2 | tr -d '\r')

baseIsColorOSCN=false
baseIsOOS=false
baseIsRealmeUI=false
if [[ "$base_area" == "domestic" && "$base_brand" != "realme" ]]; then
    baseIsColorOSCN=true
elif [[ "base_brand" == "realme" ]];then
    baseIsRealmeUI=true
elif [[ "$base_area" == "gdpr" && "$base_brand" == "oneplus" ]]; then
    baseIsOOS=true
fi

port_area=$(grep -r --include="*.prop" --exclude-dir="odm" "ro.oplus.image.system_ext.area" build/portrom/images/ | head -n1 | cut -d "=" -f2 | tr -d '\r')
port_brand=$(grep -r --include="*.prop" --exclude-dir="odm" "ro.oplus.image.system_ext.brand" build/portrom/images/ | head -n1 | cut -d "=" -f2 | tr -d '\r')

portIsColorOSGlobal=false
portIsOOS=false
portIsColorOS=false
portIsRealmeUI=false

port_oplusrom_version=$(get_oplusrom_version)

# ColorOS 16.0.7+ mediaserver expects liboplusbindermonitor.so.  Some older
# base/vendor images still carry the library while the newer port image does
# not, so copy every matching base path into the corresponding port path.
if ver_gte "${port_oplusrom_version}" "16.0.7"; then
    blue "Fixing mediaserver library dependency for ColorOS 16.0.6+"
    while IFS= read -r -d '' source_lib; do
        relative_path="${source_lib#build/baserom/images/}"
        target_lib="build/portrom/images/${relative_path}"
        mkdir -p "$(dirname "${target_lib}")" || exit 1
        cp -f -- "${source_lib}" "${target_lib}" || exit 1
        green "Copied liboplusbindermonitor.so: ${relative_path}"
    done < <(find build/baserom/images/ -type f -name "liboplusbindermonitor.so" -print0 2>/dev/null)
fi

if [[ "$port_brand" == "realme" ]];then
    portIsRealmeUI=true
fi

if [[ "$port_area" == "gdpr" && "$port_brand" != "oneplus" ]]; then
    portIsColorOSGlobal=true
elif [[ "$port_area" == "gdpr" && "$port_brand" == "oneplus" ]]; then
    portIsOOS=true
else
    portIsColorOS=true
fi


if grep -q "ro.build.ab_update=true" build/portrom/images/vendor/build.prop;  then
    is_ab_device=true
else
    is_ab_device=false

fi

if [[ ! -f build/portrom/images/system/system/bin/app_process32 ]]; then
    if [[ -n "$vendor_cpu_abilist32" ]]; then
    blue "64bit only protrom detected. convert vendor to 64bit-only  "
    sed -i "s/ro.vendor.product.cpu.abilist=.*/ro.vendor.product.cpu.abilist=arm64-v8a/g" build/portrom/images/vendor/build.prop
    sed -i "s/ro.vendor.product.cpu.abilist32=.*/ro.vendor.product.cpu.abilist32=/g" build/portrom/images/vendor/build.prop
    sed -i "s/ro.zygote=.*/ro.zygote=zygote64/g" build/portrom/images/vendor/default.prop
    fi

    # Supply the compatibility runtime without enabling a 32-bit app zygote.
    compat32_zip="${work_dir}/devices/common/32bit-compatibility.zip"
    if [[ -f "${compat32_zip}" ]]; then
        blue "Extracting 32-bit compatibility runtime..."
        unzip -tq "${compat32_zip}" >/dev/null || {
            error "32-bit compatibility ZIP validation failed"
            exit 1
        }
        rm -rf -- "${work_dir}/build/portrom/images/system/system/apex"
        unzip -qo "${compat32_zip}" -d "${work_dir}/build/portrom/images/" || exit 1

        # Some bundles store /apex symlinks as short text files. Only restore
        # single absolute /apex paths; do not interpret arbitrary file contents.
        for compat32_dir in system/system/bin system/system/lib; do
            compat32_dir="${work_dir}/build/portrom/images/${compat32_dir}"
            [[ -d "${compat32_dir}" ]] || continue
            while IFS= read -r -d '' compat32_file; do
                compat32_target=$(cat -- "${compat32_file}") || exit 1
                if [[ "${compat32_target}" =~ ^/apex/[a-zA-Z0-9_./+-]+$ ]]; then
                    ln -sf -- "${compat32_target}" "${compat32_file}" || exit 1
                fi
            done < <(find "${compat32_dir}" -maxdepth 1 -type f -size -100c -print0)
        done
        green "32-bit compatibility runtime and symlinks installed"
        # Ensure 32-bit bionic libraries in system/lib are real libraries, not dangling apex symlinks
        for bionic_lib in libc.so libm.so libdl.so libdl_android.so; do
            if [[ -f "${work_dir}/build/portrom/images/system/system/lib/bootstrap/${bionic_lib}" ]]; then
                rm -f "${work_dir}/build/portrom/images/system/system/lib/${bionic_lib}"
                cp -a "${work_dir}/build/portrom/images/system/system/lib/bootstrap/${bionic_lib}" "${work_dir}/build/portrom/images/system/system/lib/${bionic_lib}"
                chmod 644 "${work_dir}/build/portrom/images/system/system/lib/${bionic_lib}"
            fi
        done
        chmod 755 "${work_dir}/build/portrom/images/system/system/bin/init" 2>/dev/null || true
        chmod 755 "${work_dir}/build/portrom/images/system/system/bin/linker" 2>/dev/null || true
        if [[ -f "${work_dir}/build/portrom/images/system/system/bin/bootstrap/linker" ]]; then
            chmod 755 "${work_dir}/build/portrom/images/system/system/bin/bootstrap/linker" 2>/dev/null || true
        fi
        # Delete duplicate compressed extservices apex from donor (conflicts with 32-bit uncompressed version)
        for dup_apex in com.google.android.extservices_tplus_compressed.apex com.google.android.extservices_compressed.apex com.google.android.extservices.capex; do
            if [[ -f "${work_dir}/build/portrom/images/system/system/apex/${dup_apex}" ]]; then
                rm -f "${work_dir}/build/portrom/images/system/system/apex/${dup_apex}"
                blue "Removed conflicting duplicate APEX: ${dup_apex}"
            fi
        done

        # Remove conflicting 32-bit framework boot image (Android 17 pure zygote64)
        if [[ -d "${work_dir}/build/portrom/images/system/system/framework/arm" ]]; then
            rm -rf "${work_dir}/build/portrom/images/system/system/framework/arm"
            blue "Removed conflicting 32-bit framework: arm"
        fi

        pin_system_32bit_contexts

    elif [[ -d "${work_dir}/devices/32-libs" ]]; then
        cp -a "${work_dir}/devices/32-libs/." "${work_dir}/build/portrom/images/" || exit 1
    else
        yellow "32-bit compatibility assets missing; skipping runtime injection"
    fi
fi

# Verify every classesN.dex in a jar has a header size ART accepts
# (dex 035-040 -> 0x70, dex 041+ -> 0x78). A mismatch makes zygote abort -> bootloop.
port_check_jar_dex() {
python3 - "$1" <<'EOF_DEXCHK'
import sys, zipfile, struct
bad = 0
with zipfile.ZipFile(sys.argv[1]) as z:
    for n in z.namelist():
        if n.startswith("classes") and n.endswith(".dex"):
            d = z.read(n)[:0x28]
            v = int(d[4:7]); hs = struct.unpack("<I", d[0x24:0x28])[0]
            ok = (v >= 41 and hs == 0x78) or (v <= 40 and hs == 0x70)
            print(f"{sys.argv[1].split('/')[-1]}!{n}: dex {v:03d} header {hs:#x} {'OK' if ok else 'BROKEN'}")
            bad |= (not ok)
sys.exit(bad)
EOF_DEXCHK
}

# Automated framework patches & DEX validation (PMS bypass, GraphicsEnvironment ANGLE, DC backlight, DEX header validator & zipalign)
auto_fix_framework_and_dex() {
    blue "Running automated framework patches and DEX header validator..."
    python3 -u - "${work_dir}" << 'EOF_AUTOFIX'
import os, sys, shutil, subprocess, zipfile, struct, re

work_dir = sys.argv[1] if len(sys.argv) > 1 else "."
images_dir = os.path.join(work_dir, "build", "portrom", "images")
if not os.path.isdir(images_dir):
    sys.exit(0)

tools_dir = os.path.join(work_dir, "bin", "apktool")
baksmali = os.path.join(tools_dir, "baksmali-3.0.5.jar")
if not os.path.isfile(baksmali):
    baksmali = os.path.join(tools_dir, "baksmali.jar")
smali = os.path.join(tools_dir, "smali-3.0.5.jar")
if not os.path.isfile(smali):
    smali = os.path.join(tools_dir, "smali.jar")

zipalign = os.path.join(work_dir, "otatools", "bin", "zipalign")
if not os.path.isfile(zipalign):
    zipalign = "zipalign"

def run_cmd(cmd, check=True):
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if check and res.returncode != 0:
        print(f"[!] Command failed: {' '.join(cmd)}\n{res.stderr}")
        raise RuntimeError(res.stderr)
    return res

def zipalign_jar(jar_path):
    tmp = jar_path + ".aligned"
    try:
        run_cmd([zipalign, "-p", "-f", "4", jar_path, tmp], check=True)
        shutil.move(tmp, jar_path)
    except Exception as e:
        if os.path.isfile(tmp): os.remove(tmp)

def fix_dex_headers_in_jar(jar_path):
    fixed = 0
    tmp_jar = jar_path + ".headdir.tmp"
    with zipfile.ZipFile(jar_path, "r") as zin:
        items = zin.infolist()
        dex_fixes = {}
        for item in items:
            if item.filename.startswith("classes") and item.filename.endswith(".dex"):
                data = zin.read(item.filename)
                if len(data) >= 0x28:
                    v_str = data[4:7].decode("ascii", errors="ignore")
                    v = int(v_str) if v_str.isdigit() else -1
                    hs = struct.unpack("<I", data[0x24:0x28])[0]
                    if (v >= 40 and hs == 0x70) or (v >= 41):
                        b_data = bytearray(data)
                        b_data[4:8] = b"039\x00"
                        dex_fixes[item.filename] = bytes(b_data)
                        fixed += 1
                        print(f"[+] Fixed broken DEX header in {os.path.basename(jar_path)}!{item.filename}: dex {v} -> 039")
        if dex_fixes:
            with zipfile.ZipFile(tmp_jar, "w") as zout:
                for item in items:
                    if item.filename in dex_fixes:
                        zout.writestr(item.filename, dex_fixes[item.filename], compress_type=zipfile.ZIP_STORED)
                    else:
                        c_type = zipfile.ZIP_STORED if item.filename.endswith(".dex") else item.compress_type
                        zout.writestr(item.filename, zin.read(item.filename), compress_type=c_type)
            shutil.move(tmp_jar, jar_path)
    return fixed

# 1. Patch services.jar (PMS bypass)
services_jar = os.path.join(images_dir, "system", "system", "framework", "services.jar")
if os.path.isfile(services_jar):
    target_dex = None
    with zipfile.ZipFile(services_jar, "r") as zf:
        for f in zf.namelist():
            if f.startswith("classes") and f.endswith(".dex"):
                if b"ReconcilePackageUtils" in zf.read(f):
                    target_dex = f
                    break
    if target_dex:
        tmp_dir = "/tmp/services_patch_work"
        if os.path.exists(tmp_dir): shutil.rmtree(tmp_dir)
        os.makedirs(tmp_dir)
        with zipfile.ZipFile(services_jar, "r") as zf:
            zf.extract(target_dex, tmp_dir)
        dex_file = os.path.join(tmp_dir, target_dex)
        smali_out = os.path.join(tmp_dir, "smali")
        run_cmd(["java", "-jar", baksmali, "dis", "--di", "false", dex_file, "-o", smali_out])
        
        pm_utils = os.path.join(smali_out, "com", "android", "server", "pm", "PackageManagerServiceUtils.smali")
        if os.path.isfile(pm_utils):
            with open(pm_utils, "r", encoding="utf-8") as f: code = f.read()
            sig = ".method public static canJoinSharedUserId(Ljava/lang/String;Landroid/content/pm/SigningDetails;Lcom/android/server/pm/SharedUserSetting;I)Z"
            idx = code.find(sig)
            if idx != -1 and "# BYPASS_CAN_JOIN" not in code:
                end_idx = code.find(".end method", idx) + len(".end method")
                patched = f"{sig}\n    # BYPASS_CAN_JOIN\n    .registers 5\n\n    const/4 v0, 0x1\n\n    return v0\n.end method"
                code = code[:idx] + patched + code[end_idx:]
                with open(pm_utils, "w", encoding="utf-8") as f: f.write(code)
                print("[+] canJoinSharedUserId patched to return true!")

        rec_utils = os.path.join(smali_out, "com", "android", "server", "pm", "ReconcilePackageUtils.smali")
        if os.path.isfile(rec_utils):
            with open(rec_utils, "r", encoding="utf-8") as f: code = f.read()
            m = re.search(r"(invoke-static\s*\{[^}]*\}, Lcom/android/server/pm/PackageManagerServiceUtils;->canJoinSharedUserId[^;]*;Z\s*move-result v\d+\s*)if-nez (v\d+),\s*(:cond_\w+)", code)
            if m:
                code = code[:m.start()] + m.group(1) + f"goto {m.group(3)}" + code[m.end():]
                print(f"[+] ReconcilePackageUtils canJoinSharedUserId branch bypassed to {m.group(3)}")
                if ":goto_3cf" in code:
                    code = re.sub(r"(:cond_\w+\s+move-object/[^\n]+\s+)new-instance v\d+, Lcom/android/server/pm/ReconcileFailure;\s+invoke-direct \{[^\}]*\}, Lcom/android/server/pm/ReconcileFailure;-><init>\(Lcom/android/server/pm/PackageManagerException;\)V\s+throw v\d+",
                                  r"\1goto :goto_3cf", code)
                with open(rec_utils, "w", encoding="utf-8") as f: f.write(code)

        new_dex = os.path.join(tmp_dir, "patched_" + target_dex)
        res = run_cmd(["java", "-jar", smali, "a", "-a", "35", smali_out, "-o", new_dex])
        if not os.path.isfile(new_dex):
            print(f"[!] smali did not produce {new_dex}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            raise RuntimeError(f"smali failed to assemble {new_dex}")
        tmp_jar = os.path.join(tmp_dir, "repacked.jar")
        with zipfile.ZipFile(services_jar, "r") as zin, zipfile.ZipFile(tmp_jar, "w") as zout:
            for item in zin.infolist():
                if item.filename == target_dex:
                    with open(new_dex, "rb") as df: zout.writestr(item.filename, df.read(), compress_type=zipfile.ZIP_STORED)
                else:
                    c_type = zipfile.ZIP_STORED if item.filename.endswith(".dex") else item.compress_type
                    zout.writestr(item.filename, zin.read(item.filename), compress_type=c_type)
        shutil.move(tmp_jar, services_jar)
        fix_dex_headers_in_jar(services_jar)
        zipalign_jar(services_jar)
        shutil.rmtree(tmp_dir, ignore_errors=True)
        print("[+] services.jar PMS patch complete!")

# (GraphicsEnvironment ANGLE patch reverted; GPU drivers/vulkanLayer handled in my_product like BrinaOS)

def patch_dex_container(target_path, marker_bytes, skip_marker_bytes, tmp_dir, patch_fn, sign_apk=False):
    if not os.path.isfile(target_path):
        return False
    target_dex = None
    with zipfile.ZipFile(target_path, "r") as zf:
        for fname in zf.namelist():
            if fname.startswith("classes") and fname.endswith(".dex"):
                raw = zf.read(fname)
                if skip_marker_bytes and skip_marker_bytes in raw:
                    return False
                if marker_bytes in raw:
                    target_dex = fname
                    break
    if not target_dex:
        return False
    if os.path.exists(tmp_dir):
        shutil.rmtree(tmp_dir)
    os.makedirs(tmp_dir)
    try:
        with zipfile.ZipFile(target_path, "r") as zf:
            zf.extract(target_dex, tmp_dir)
        dex_file = os.path.join(tmp_dir, target_dex)
        smali_out = os.path.join(tmp_dir, "smali")
        run_cmd(["java", "-jar", baksmali, "dis", "--di", "false", dex_file, "-o", smali_out])
        if not patch_fn(smali_out):
            return False
        new_dex = os.path.join(tmp_dir, "patched_" + target_dex)
        res = run_cmd(["java", "-jar", smali, "a", "-a", "35", smali_out, "-o", new_dex])
        if not os.path.isfile(new_dex):
            print(f"[!] smali did not produce {new_dex}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            raise RuntimeError(f"smali failed to assemble {new_dex}")
        tmp_zip = os.path.join(tmp_dir, "repacked.zip")
        with zipfile.ZipFile(target_path, "r") as zin, zipfile.ZipFile(tmp_zip, "w") as zout:
            for item in zin.infolist():
                if sign_apk and item.filename.startswith("META-INF/") and (
                    item.filename.endswith((".SF", ".RSA", ".DSA", ".EC")) or item.filename == "META-INF/MANIFEST.MF"
                ):
                    continue
                if item.filename == target_dex:
                    with open(new_dex, "rb") as df:
                        zout.writestr(item.filename, df.read(), compress_type=zipfile.ZIP_STORED)
                else:
                    c_type = zipfile.ZIP_STORED if item.filename.endswith(".dex") else item.compress_type
                    zout.writestr(item.filename, zin.read(item.filename), compress_type=c_type)
        shutil.move(tmp_zip, target_path)
        fix_dex_headers_in_jar(target_path)
        zipalign_jar(target_path)
        if sign_apk:
            apksigner_jar = os.path.join(work_dir, "otatools", "framework", "apksigner.jar")
            pk8 = os.path.join(work_dir, "otatools", "key", "testkey.pk8")
            pem = os.path.join(work_dir, "otatools", "key", "testkey.x509.pem")
            if all(os.path.isfile(p) for p in (apksigner_jar, pk8, pem)):
                signed_zip = target_path + ".signed"
                run_cmd(["java", "-jar", apksigner_jar, "sign", "--key", pk8, "--cert", pem, "--out", signed_zip, target_path])
                shutil.move(signed_zip, target_path)
        return True
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)

# 3a. Patch oplus-services.jar: map UI brightness (Col 0: 0..20479) -> hardware DBV (Col 1: 0..4095)
def _patch_oplus_services_brightness(smali_out):
    m_path = os.path.join(smali_out, "com", "android", "server", "display", "model", "OplusDisplayBrightnessModel.smali")
    if not os.path.isfile(m_path):
        return False
    with open(m_path, "r", encoding="utf-8") as f:
        m = f.read()
    if "_SHIVV_DBV_PATCHED" in m:
        return False
    fld_target = ".field public mPanelBacklightsPWM:[F"
    arr_target = "    new-array v0, v0, [F\n\n    iput-object v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBrightness:[F"
    trav_target = "    iget-object v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBrightness:[F\n\n    const/4 v1, 0x0\n\n    invoke-virtual {p1, v0, v1}, Lcom/android/server/display/config/device/CurveConfig;->traversalPanelMaps([FI)V"
    lim_target = "    iget-object v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBrightness:[F\n\n    iget-object v1, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBrightness:[F\n\n    array-length v1, v1\n\n    add-int/lit8 v1, v1, -0x1\n\n    aget v0, v0, v1\n\n    iput v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mMaxPanelBrightness:F"
    if not all(t in m for t in (fld_target, arr_target, trav_target, lim_target)):
        print("[!] oplus-services brightness pattern mismatch, skipping")
        return False
    m = m.replace(fld_target, ".field private static final _SHIVV_DBV_PATCHED:Z = true\n\n.field public mPanelBacklights:[F\n\n" + fld_target, 1)
    m = m.replace(arr_target, arr_target + "\n\n    invoke-virtual {p1}, Lcom/android/server/display/config/device/CurveConfig;->getDisplayPanelBrightnessTable()Ljava/util/HashMap;\n\n    move-result-object v0\n\n    invoke-virtual {v0}, Ljava/util/HashMap;->size()I\n\n    move-result v0\n\n    new-array v0, v0, [F\n\n    iput-object v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBacklights:[F", 1)
    m = m.replace(trav_target, trav_target + "\n\n    iget-object v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBacklights:[F\n\n    const/4 v2, 0x1\n\n    invoke-virtual {p1, v0, v2}, Lcom/android/server/display/config/device/CurveConfig;->traversalPanelMaps([FI)V", 1)
    lim_repl = "    iget-object v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBacklights:[F\n\n    array-length v1, v0\n\n    add-int/lit8 v1, v1, -0x1\n\n    aget v0, v0, v1\n\n    const/4 v1, 0x0\n\n    cmpl-float v1, v0, v1\n\n    if-gtz v1, :cond_bl_ok\n\n    iget-object v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mPanelBrightness:[F\n\n    array-length v1, v0\n\n    add-int/lit8 v1, v1, -0x1\n\n    aget v0, v0, v1\n\n    :cond_bl_ok\n    iput v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessModel;->mMaxPanelBrightness:F"
    m = m.replace(lim_target, lim_repl, 1)
    with open(m_path, "w", encoding="utf-8") as f:
        f.write(m)
    for cls_name in ("OplusDisplayBrightnessExponentModel", "OplusDisplayBrightnessSecondModel"):
        c_path = os.path.join(smali_out, "com", "android", "server", "display", "model", f"{cls_name}.smali")
        if os.path.isfile(c_path):
            with open(c_path, "r", encoding="utf-8") as f:
                c = f.read()
            c_new, n = re.subn(
                r"(iget-object v\d+, p0, Lcom/android/server/display/model/" + cls_name + r";->)mPanelBrightness:\[F(\s+float-to-int v\d+, p1\s+aget )",
                r"\1mPanelBacklights:[F\2",
                c,
                count=1,
            )
            if n == 1:
                with open(c_path, "w", encoding="utf-8") as f:
                    f.write(c_new)
    lin_path = os.path.join(smali_out, "com", "android", "server", "display", "model", "OplusDisplayBrightnessLinearModel.smali")
    if os.path.isfile(lin_path):
        with open(lin_path, "r", encoding="utf-8") as f:
            l = f.read()
        l_old = "iget v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessLinearModel;->mMaxPanelBrightness:F"
        l_new = "iget v0, p0, Lcom/android/server/display/model/OplusDisplayBrightnessLinearModel;->mTotalBrightness:F"
        if l_old in l:
            with open(lin_path, "w", encoding="utf-8") as f:
                f.write(l.replace(l_old, l_new, 1))
    print("[+] oplus-services.jar Column-1 hardware DBV brightness mapping patched!")
    return True

for os_rel in [
    os.path.join("system_ext", "framework", "oplus-services.jar"),
    os.path.join("system", "system", "framework", "oplus-services.jar"),
]:
    os_jar = os.path.join(images_dir, os_rel)
    if os.path.isfile(os_jar):
        patch_dex_container(os_jar, b"OplusDisplayBrightnessModel", b"_SHIVV_DBV_PATCHED", "/tmp/os_dbv_patch_work", _patch_oplus_services_brightness, sign_apk=False)

# 3b. Patch AudioEffectCenter.apk: map Dolby category -> DAP profile & prevent disable on empty HAL pid
def _patch_aec_dolby(smali_out):
    ds_path = os.path.join(smali_out, "com", "oplus", "audio", "effectcenter", "service", "DolbyService.smali")
    bs1_path = os.path.join(smali_out, "com", "oplus", "audio", "effectcenter", "service", "BaseService$1.smali")
    cf_path = os.path.join(smali_out, "c", "f.smali")
    if not all(os.path.isfile(p) for p in (ds_path, bs1_path, cf_path)):
        return False
    with open(ds_path, "r", encoding="utf-8") as f:
        ds = f.read()
    if "_SHIVV_DOLBY_PATCHED" in ds:
        return False
    t_old = '''.method public final t(I)V
    .registers 5

    sget-object v0, Lcom/oplus/audio/effectcenter/service/BaseService;->Q:Ljava/lang/String;

    new-instance v1, Ljava/lang/StringBuilder;

    invoke-direct {v1}, Ljava/lang/StringBuilder;-><init>()V

    const-string v2, "setEffectCategoryImpl category: "

    invoke-virtual {v1, v2}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;

    invoke-virtual {v1, p1}, Ljava/lang/StringBuilder;->append(I)Ljava/lang/StringBuilder;

    invoke-virtual {v1}, Ljava/lang/StringBuilder;->toString()Ljava/lang/String;

    move-result-object v1

    invoke-static {v0, v1}, Lcom/oplus/audio/effectcenter/utils/LogUtil;->d(Ljava/lang/String;Ljava/lang/String;)V

    const/4 v0, 0x1

    if-ne p1, v0, :cond_1e

    const/4 p1, 0x2

    invoke-virtual {p0, p1}, Lcom/oplus/audio/effectcenter/service/DolbyService;->w(I)Z

    goto :goto_29

    :cond_1e
    iget-object p1, p0, Lcom/oplus/audio/effectcenter/service/BaseService;->z:Ld/b;

    if-eqz p1, :cond_29

    iget v0, p0, Lcom/oplus/audio/effectcenter/service/BaseService;->l:I

    iget p0, p0, Lcom/oplus/audio/effectcenter/service/BaseService;->m:I

    invoke-interface {p1, v0, p0}, Ld/b;->l(II)V

    :cond_29
    :goto_29
    return-void
.end method'''
    t_new = '''.field private static final _SHIVV_DOLBY_PATCHED:Z = true

.method public final t(I)V
    .registers 5

    sget-object v0, Lcom/oplus/audio/effectcenter/service/BaseService;->Q:Ljava/lang/String;

    new-instance v1, Ljava/lang/StringBuilder;

    invoke-direct {v1}, Ljava/lang/StringBuilder;-><init>()V

    const-string v2, "setEffectCategoryImpl category: "

    invoke-virtual {v1, v2}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;

    invoke-virtual {v1, p1}, Ljava/lang/StringBuilder;->append(I)Ljava/lang/StringBuilder;

    invoke-virtual {v1}, Ljava/lang/StringBuilder;->toString()Ljava/lang/String;

    move-result-object v1

    invoke-static {v0, v1}, Lcom/oplus/audio/effectcenter/utils/LogUtil;->d(Ljava/lang/String;Ljava/lang/String;)V

    const/4 v0, 0x1

    const/4 v1, 0x0

    if-nez p1, :cond_cat_nz

    goto :goto_apply_prof

    :cond_cat_nz
    const/4 v2, 0x2

    if-ne p1, v0, :cond_cat_movie

    move v1, v2

    goto :goto_apply_prof

    :cond_cat_movie
    if-ne p1, v2, :cond_cat_game

    move v1, v0

    goto :goto_apply_prof

    :cond_cat_game
    const/4 v2, 0x3

    if-ne p1, v2, :cond_cat_fallback

    move v1, v2

    :goto_apply_prof
    invoke-virtual {p0, v0, v1}, Lcom/oplus/audio/effectcenter/service/BaseService;->u(ZI)V

    return-void

    :cond_cat_fallback
    iget-object p1, p0, Lcom/oplus/audio/effectcenter/service/BaseService;->z:Ld/b;

    if-eqz p1, :cond_done

    iget v0, p0, Lcom/oplus/audio/effectcenter/service/BaseService;->l:I

    iget p0, p0, Lcom/oplus/audio/effectcenter/service/BaseService;->m:I

    invoke-interface {p1, v0, p0}, Ld/b;->l(II)V

    :cond_done
    return-void
.end method'''
    if t_old not in ds:
        print("[!] DolbyService.t pattern mismatch, skipping")
        return False
    ds = ds.replace(t_old, t_new, 1)

    with open(bs1_path, "r", encoding="utf-8") as f:
        bs1 = f.read()
    b1_old = "    :goto_29\n    if-eqz p1, :cond_2c\n\n    move v2, v1\n\n    :cond_2c"
    if b1_old not in bs1:
        print("[!] BaseService$1.onDetectSceneFinished pattern mismatch, skipping")
        return False
    bs1 = bs1.replace(b1_old, "    :goto_29\n    :cond_2c", 1)

    with open(cf_path, "r", encoding="utf-8") as f:
        cf = f.read()
    cf_old = '''    :cond_10c
    :goto_10c
    const-string v2, "f"

    const-string v3, "detectScene ---- No active music stream"

    invoke-static {v2, v3}, Lcom/oplus/audio/effectcenter/utils/LogUtil;->d(Ljava/lang/String;Ljava/lang/String;)V

    iput-boolean v0, p0, Lc/f;->g:Z

    invoke-static {}, Le/b;->e()Z

    move-result v2

    if-nez v2, :cond_122

    iget-object v2, p0, Lc/f;->e:Ld/a;

    if-eqz v2, :cond_122

    invoke-interface {v2, v4, p2}, Ld/a;->onDetectSceneFinished(ZI)V'''
    cf_new = '''    :cond_10c
    :goto_10c
    const-string v2, "f"

    const-string v3, "detectScene ---- No active music stream"

    invoke-static {v2, v3}, Lcom/oplus/audio/effectcenter/utils/LogUtil;->d(Ljava/lang/String;Ljava/lang/String;)V

    iput-boolean v0, p0, Lc/f;->g:Z

    invoke-static {}, Le/b;->e()Z

    move-result v2

    if-nez v2, :cond_122

    iget-object v2, p0, Lc/f;->e:Ld/a;

    if-eqz v2, :cond_122

    if-nez p1, :cond_map_1

    move p2, v0

    goto :goto_map_done

    :cond_map_1
    const/4 v3, 0x1

    if-ne p1, v3, :cond_map_2

    const/4 p2, 0x2

    goto :goto_map_done

    :cond_map_2
    const/4 v3, 0x2

    if-ne p1, v3, :cond_map_3

    const/4 p2, 0x1

    goto :goto_map_done

    :cond_map_3
    const/4 v3, 0x3

    if-ne p1, v3, :cond_map_done

    move p2, v3

    :cond_map_done
    :goto_map_done
    invoke-interface {v2, v0, p2}, Ld/a;->onDetectSceneFinished(ZI)V'''
    if cf_old not in cf:
        print("[!] SceneManager c/f.l pattern mismatch, skipping")
        return False
    cf = cf.replace(cf_old, cf_new, 1)

    with open(ds_path, "w", encoding="utf-8") as f:
        f.write(ds)
    with open(bs1_path, "w", encoding="utf-8") as f:
        f.write(bs1)
    with open(cf_path, "w", encoding="utf-8") as f:
        f.write(cf)
    print("[+] AudioEffectCenter.apk Dolby category/profile & idle-enable patched!")
    return True

for aec_rel in [
    os.path.join("my_product", "app", "AudioEffectCenter", "AudioEffectCenter.apk"),
    os.path.join("product", "app", "AudioEffectCenter", "AudioEffectCenter.apk"),
]:
    aec_apk = os.path.join(images_dir, aec_rel)
    if os.path.isfile(aec_apk):
        if patch_dex_container(aec_apk, b"DolbyService", b"_SHIVV_DOLBY_PATCHED", "/tmp/aec_patch_work", _patch_aec_dolby, sign_apk=True):
            oat_dir = os.path.join(os.path.dirname(aec_apk), "oat")
            if os.path.isdir(oat_dir):
                shutil.rmtree(oat_dir, ignore_errors=True)

# 4. Scan all JARs across all partitions for broken DEX headers
for root, dirs, files in os.walk(images_dir):
    for f in files:
        if f.endswith(".jar"):
            p = os.path.join(root, f)
            if fix_dex_headers_in_jar(p) > 0:
                zipalign_jar(p)

# 5. Fix mediaserver64 prop and symlink for audio
sys_prop = os.path.join(images_dir, "system", "system", "build.prop")
if os.path.isfile(sys_prop):
    with open(sys_prop, "r", encoding="utf-8") as f:
        p_data = f.read()
    if "ro.mediaserver.64b.enable" not in p_data:
        with open(sys_prop, "a", encoding="utf-8") as f:
            f.write("\nro.mediaserver.64b.enable=true\n")
        print("[+] Added ro.mediaserver.64b.enable=true to system build.prop!")

ms64 = os.path.join(images_dir, "system", "system", "bin", "mediaserver64")
ms = os.path.join(images_dir, "system", "system", "bin", "mediaserver")
if os.path.isfile(ms64) and not os.path.exists(ms):
    try:
        os.symlink("mediaserver64", ms)
        print("[+] Created symlink: /system/bin/mediaserver -> mediaserver64")
    except Exception as e:
        print(f"[!] Symlink creation note: {e}")

print("[✓] All framework fixes and DEX header validations completed successfully!")
EOF_AUTOFIX
}

auto_fix_framework_and_dex || exit 1


# Remove broken/crashing packages that trigger endless crash loops on Android 17
for bad_app in "system/system/app/SecureElement" "system/app/SecureElement"; do
    if [[ -d "${work_dir}/build/portrom/images/${bad_app}" ]]; then
        rm -rf "${work_dir}/build/portrom/images/${bad_app}"
        blue "Removed crash-loop package: ${bad_app}"
    fi
done

# Automated debloat list for portrom (46 apps removed from my_stock and system_ext)
debloat_list=(
    "my_stock/app/AIMemory"
    "my_stock/app/BaseOcrScanner"
    "my_stock/app/BeaconLink"
    "my_stock/app/CardService"
    "my_stock/app/ChildrenSpace"
    "my_stock/app/CloudService"
    "my_stock/app/ColorAccessibilityAssistant"
    "my_stock/app/KeKePay"
    "my_stock/app/MCS"
    "my_stock/app/OplusOperationManual"
    "my_stock/app/Pictorial"
    "my_stock/app/SecurePay"
    "my_stock/app/SmartSideBar"
    "my_stock/app/SoftsimRedteaRoaming"
    "my_stock/del-app/BackupAndRestore"
    "my_stock/del-app/FinShellPay"
    "my_stock/del-app/Gamecenter"
    "my_stock/del-app/IDOppoStore"
    "my_stock/del-app/INOppoStore"
    "my_stock/del-app/KeKeUserCenterMember"
    "my_stock/del-app/OcrScanner"
    "my_stock/del-app/OneKeyLockScreen"
    "my_stock/del-app/OppoNote2"
    "my_stock/del-app/OppoTranslation"
    "my_stock/del-app/RiderMode"
    "my_stock/del-app/Tips"
    "my_stock/priv-app/AISeal"
    "my_stock/priv-app/AccessCard"
    "my_stock/priv-app/Calendar"
    "my_stock/priv-app/DRS"
    "my_stock/priv-app/GlobalSearch"
    "my_stock/priv-app/KeKeMarket"
    "my_stock/priv-app/KeKeThemeSpace"
    "my_stock/priv-app/KeKeUserCenter"
    "my_stock/priv-app/Metis"
    "my_stock/priv-app/SecurityGuard"
    "my_stock/priv-app/Shelper"
    "my_stock/priv-app/StdSP"
    "my_stock/priv-app/aiassistant"
    "my_stock/priv-app/dmp"
    "system_ext/app/LFEHer"
    "system_ext/app/NfcEngineerTest"
    "system_ext/app/OTrace"
    "system_ext/app/SAUHelper"
    "system_ext/priv-app/KaoriosToolbox"
    "system_ext/priv-app/com.qualcomm.location"
    # my_product del-app folders
    "my_product/del-app"
    "my_product/del-app-pre"
    # Additional user debloat
    "my_stock/del-app/INOnePlusStore"
    "my_stock/del-app/OPForum"
    "my_stock/del-app/OPBreathMode"
    "my_stock/del-app/Pictorial"
    "my_stock/app/Browser"
    "my_product/app/Facebook-appmanager"
    "my_product/priv-app/Facebook-installer"
    "my_product/priv-app/Facebook-services"
    "my_product/app/YouTube"
    "my_product/app/Meet"
    "my_product/app/Maps"
    "my_product/app/Gmail2"
    "my_product/app/Photos"
    "my_product/app/GPay3"
    "my_product/app/GoogleWallet"
    "my_product/app/GoogleGemini"
    "my_product/priv-app/GoogleFiles"
    "my_product/app/GoogleContacts"
    "my_product/app/GoogleLens"
    "my_product/priv-app/FamilyLinkParentalControls"
    "my_product/priv-app/GoogleDialer"
    "my_product/app/Chrome64"
    "my_stock/del-app/OPWidget"
    "my_stock/app/OplusSecurityKeyboard"
    "my_stock/priv-app/BlackListApp"
    "my_stock/priv-app/SceneService"
    "my_stock/app/SceneMode"
    "my_stock/app/Music"
    "my_stock/app/GLPictorial"
    "my_stock/app/TBPictorial"
    "my_product/app/CalendarGoogle"
    "my_product/priv-app/Wellbeing"
    "my_product/priv-app/GoogleOdad"
    "my_product/priv-app/PersonalSafety"
    "my_product/priv-app/PlayAutoInstallConfig_OnePlus"
    "system_ext/app/Olc"
    "system_ext/priv-app/BeidouMsgService"
    # Subsys Plugins & Interface
    "system_ext/priv-app/SubsysInterfacePlugin"
    "system_ext/app/SubsysPlugins_plugin_AppSense"
    "system_ext/app/SubsysPlugins_plugin_BorderPreSearch"
    "system_ext/app/SubsysPlugins_plugin_CellMap"
    "system_ext/app/SubsysPlugins_plugin_CellularQoe"
    "system_ext/app/SubsysPlugins_plugin_MotionSense"
    "system_ext/app/SubsysPlugins_plugin_WifiQoe"
    # Satellite Stubs
    "system_ext/app/NtnSatApp"
    "system_ext/app/RsmcSatelliteAuth"
    "system_ext/app/TTSatelliteAuth"
    # XR / VR Stubs
    "system_ext/priv-app/xrcbservice"
    "system_ext/priv-app/xrvdservice"
    # Virtual Comm
    "system_ext/priv-app/VirtualCommService"
    "system_ext/priv-app/OplusVirtualComm"
    # Engineering / Testing Tools
    "system_ext/app/BTtestmode"
    "system_ext/app/OplusCommercialEngineerCamera"
    "system_ext/app/OplusCommercialEngineerMode"
    "system_ext/app/OplusEngineerNetwork"
    "system_ext/app/workloadclassifier"
    # Analytics / Telemetry / Crash Reporters
    "my_stock/priv-app/DCS"
    "my_stock/priv-app/Matrix"
    "system_ext/priv-app/UpgradeGuide"
    # Telemetry Daemons & init configs
    "system_ext/bin/midasd"
    "system_ext/bin/ostatsd"
    "system_ext/bin/ostats_pullerd"
    "system_ext/bin/ostats_tpd"
    "system_ext/etc/init/midasd.rc"
    "system_ext/etc/init/ostatsd.rc"
    "system_ext/etc/init/ostats_pullerd.rc"
    "system_ext/etc/init/ostats_tpd.rc"
)

blue "Debloating selected apps from portrom..."
for debloat_target in "${debloat_list[@]}"; do
    target_path="${work_dir}/build/portrom/images/${debloat_target}"
    if [[ -e "${target_path}" ]]; then
        rm -rf "${target_path}"
        blue "Debloated: ${debloat_target}"
    fi
done

# Mark deleted packages disabled in app_v2.xml to prevent binder logcat spam
for app_v2_file in "${work_dir}/build/portrom/images/my_stock/etc/config/app_v2.xml" "${work_dir}/build/portrom/images/my_product/etc/config/app_v2.xml"; do
    if [[ -f "${app_v2_file}" ]]; then
        for dis_pkg in \
            com.oplus.subsys.interface.plugin \
            com.oplus.subsys.plugins.appsense \
            com.oplus.subsys.plugins.borderpresearch \
            com.oplus.subsys.plugins.cellmap \
            com.oplus.subsys.plugins.cellularqoe \
            com.oplus.subsys.plugins.motionsense \
            com.oplus.subsys.plugins.wifiqoe \
            com.oplus.ntnsatapp \
            com.oplus.rsmcsatelliteauth \
            com.oplus.ttsatelliteauth \
            com.oplus.xrcbservice \
            com.oplus.xrvdservice \
            com.oplus.virtualcomm \
            com.oplus.virtualcommservice \
            com.oplus.bttestmode \
            com.oplus.commercialengineercamera \
            com.oplus.commercialengineermode \
            com.oplus.engineer.network \
            com.oplus.workloadclassifier \
            com.oplus.upgradeguide \
            com.nearme.statistics.rom \
            com.oplus.matrix \
            com.oplus.midas; do
            if ! grep -q "<disable pkg=\"${dis_pkg}\"" "${app_v2_file}"; then
                sed -i "/<\/app>/i\    <disable pkg=\"${dis_pkg}\" priority=\"10\"/>" "${app_v2_file}"
            fi
        done
    fi
done

if [[ -f devices/${base_product_device}/config ]];then
   source devices/${base_product_device}/config
fi
#rm -rf build/portrom/images/my_manifest
#cp -rf build/baserom/images/my_manifest build/portrom/images/
#cp -rf build/baserom/images/config/my_manifest_* build/portrom/images/config/
sed -i "s/ro.build.display.id=.*/ro.build.display.id=${target_display_id}/g" build/portrom/images/my_manifest/build.prop
sed -i "s/ro.product.first_api_level=.*/ro.product.first_api_level=${base_product_first_api_level}/g" build/portrom/images/my_manifest/build.prop


if  ! grep -q  "ro.build.display.id.show" build/portrom/images/my_manifest/build.prop ;then
    echo "ro.build.display.id.show=$target_display_id_show" >> build/portrom/images/my_manifest/build.prop
else
    sed -i "s/ro.build.display.id.show=.*/ro.build.display.id.show=${target_display_id_show}/g" build/portrom/images/my_manifest/build.prop
fi
sed -i '/ro.build.version.release=/d' build/portrom/images/my_manifest/build.prop
sed -i "s/ro.vendor.oplus.market.name=.*/ro.vendor.oplus.market.name=${base_market_name}/g" build/portrom/images/my_manifest/build.prop
sed -i "s/ro.vendor.oplus.market.enname=.*/ro.vendor.oplus.market.enname=${base_market_enname}/g" build/portrom/images/my_manifest/build.prop

sed -i "s/ro.product.ab_ota_partitions=.*/ro.product.ab_ota_partitions=${base_ab_partitions}/g" build/portrom/images/my_manifest/build.prop
    

sed -i '/ro.oplus.watermark.betaversiononly.enable=/d' build/portrom/images/my_manifest/build.prop

if [[ $base_android_version -le 14 ]];then
    BASE_PROP="build/baserom/images/my_manifest/build.prop"
    PORT_PROP="build/portrom/images/my_manifest/build.prop"

    KEYS="\.name= \.model= \.manufacturer= \.device= \.brand= \.my_product.type="

    for k in $KEYS; do
        grep "$k" "$BASE_PROP" | while IFS='=' read -r key value; do
            if [[ "$key" == "ro.product.vendor.brand" ]]; then
                # Fallback to OPPO manufacturer when brand is Realme
                sed -i "s|^$key=.*|$key=OPPO|" "$PORT_PROP" 
            elif grep -q "^$key=" "$PORT_PROP"; then
                sed -i "s|^$key=.*|$key=$value|" "$PORT_PROP"
            fi
        done
    done
fi
# OOS 16 mixed port
if [[ -n $vendor_cpu_abilist32 ]] ;then
    sed -i "/ro.zygote=zygote64/d" build/portrom/images/my_manifest/build.prop
fi
# Other devices may omit default.prop
for prop_file in $(find build/portrom/images/vendor/ -name "*.prop"); do
    vndk_version=$(< "$prop_file" grep "ro.vndk.version" | awk "NR==1" | cut -d '=' -f 2)
    if [ -n "$vndk_version" ]; then
        yellow "ro.vndk.version found in $prop_file: $vndk_version"
        break  
    fi
done
base_vndk=$(find build/baserom/images/system_ext/apex -type f -name "com.android.vndk.v${vndk_version}.apex")
port_vndk=$(find build/portrom/images/system_ext/apex -type f -name "com.android.vndk.v${vndk_version}.apex")

if [ ! -f "${port_vndk}" ]; then
    yellow "target apex is missing, copying from baserom"
    cp -rf "${base_vndk}" "build/portrom/images/system_ext/apex/"
fi
for prop in $(find build/portrom/images -name "build.prop");do 
    sed -i "s/ro.build.version.security_patch=.*/ro.build.version.security_patch=${portrom_version_security_patch}/g" $prop
done


# Optional identity/PIF assets are installed before framework/APK surgery so
# their init contract, property policy, and shared-library placement are part
# of the extracted tree that later gets repacked. Missing release assets are a
# supported no-op; proprietary payloads are never copied into this checkout.
install_oplus_identity_pif_assets || exit 1
install_property_compat_policy || exit 1
ensure_android_ext_shared_library || exit 1

old_face_unlock_app=$(find build/baserom/images/my_product -type f -name "OPFaceUnlock.apk" -print -quit)
if [[ -f build/${app_patch_folder}/patched/services.jar ]] && ! port_check_jar_dex build/${app_patch_folder}/patched/services.jar; then
    yellow "Cached services.jar has a broken dex header, removing and rebuilding"
    rm -f build/${app_patch_folder}/patched/services.jar
fi

if [[ -f build/${app_patch_folder}/patched/services.jar ]];then
    blue "Copying pre-patched services.jar"
    cp -rfv build/${app_patch_folder}/patched/services.jar build/portrom/images/system/system/framework/services.jar
elif [[ -f build/portrom/images/system/system/framework/services.jar ]];then 
    if [[ ! -d tmp ]];then
        mkdir -p tmp/
    fi

    mkdir -p tmp/services/
    cp -rf build/portrom/images/system/system/framework/services.jar tmp/services.jar
    framework_res=$(find build/portrom/images/ -type f -name "framework-res.apk")
    extra_args=""

    if [[ -f $framework_res ]];then
        extra_args="-framework $framework_res"
    fi

    apk_decode tmp/services.jar tmp/services --backend apktool --artifact services.jar || exit 1


    smalis=("ScanPackageUtils")
    methods=("--assertMinSignatureSchemeIsValid")

    for (( i=0; i<${#smalis[@]}; i++ )); do
        smali="${smalis[i]}"
        method="${methods[i]}"
        
        target_file=$(find tmp/services -type f -name "${smali}.smali")
        echo "smali is $smali"
        echo "target_file is $target_file"
        
        if [[ -f $target_file ]]; then
            for single_method in $method; do
                python3 bin/patchmethod.py $target_file $single_method && echo "${target_file} patched successfully"
            done
        fi
    done

    target_method='getMinimumSignatureSchemeVersionForTargetSdk' 
    old_smali_dir=""
    declare -a smali_dirs

    while read -r smali_file; do
        smali_dir=$(echo "$smali_file" | cut -d "/" -f 3)

        if [[ $smali_dir != $old_smali_dir ]]; then
            smali_dirs+=("$smali_dir")
        fi

        method_line=$(grep -n "$target_method" "$smali_file" | cut -d ':' -f 1)
        register_number=$(tail -n +"$method_line" "$smali_file" | grep -m 1 "move-result" | tr -dc '0-9')
        move_result_end_line=$(awk -v ML=$method_line 'NR>=ML && /move-result /{print NR; exit}' "$smali_file")
        orginal_line_number=$method_line
        replace_with_command="const/4 v${register_number}, 0x0"
        { sed -i "${orginal_line_number},${move_result_end_line}d" "$smali_file" && sed -i "${orginal_line_number}i\\${replace_with_command}" "$smali_file"; } && blue "${smali_file} patched"
        old_smali_dir=$smali_dir
    done < <(find tmp/services/smali/*/com/android/server/pm/ tmp/services/smali/*/com/android/server/pm/pkg/parsing/ -maxdepth 1 -type f -name "*.smali" -exec grep -H "$target_method" {} \; | cut -d ':' -f 1)

    ALLOW_NON_PRELOADS_SYSTEM_SHAREDUIDS='ALLOW_NON_PRELOADS_SYSTEM_SHAREDUIDS' 

    find tmp/services/ -type f -name "ReconcilePackageUtils.smali" | while read smali_file; do
        match_line=$(grep -n "sput-boolean .*${ALLOW_NON_PRELOADS_SYSTEM_SHAREDUIDS}" "$smali_file" | head -n 1)

        if [[ -n "$match_line" ]]; then
            line_number=$(echo "$match_line" | cut -d ':' -f 1)
            reg=$(echo "$match_line" | sed -n 's/.*sput-boolean \([^,]*\),.*/\1/p')

            echo "Found in $smali_file at line $line_number using register $reg"

            # Insert const/4 vX, 0x1 before matched return
            sed -i "${line_number}i\    const/4 $reg, 0x1" "$smali_file"
            echo "→ Patched successfully in $smali_file"
        else
            echo "× Not found in $smali_file"
        fi
    done

    # [PMS fix] Ensure canJoinSharedUserId returns true to avoid signature mismatch loops on Android 15/17
    find tmp/services/ -type f -name "PackageManagerServiceUtils.smali" | while read -r pms_file; do
        python3 - "$pms_file" << 'EOF_PM'
import sys
p = sys.argv[1]
with open(p, "r", encoding="utf-8") as f: code = f.read()
sig = ".method public static canJoinSharedUserId(Ljava/lang/String;Landroid/content/pm/SigningDetails;Lcom/android/server/pm/SharedUserSetting;I)Z"
idx = code.find(sig)
if idx != -1 and "# BYPASS_CAN_JOIN" not in code:
    end_idx = code.find(".end method", idx) + len(".end method")
    patched = f"{sig}\n    # BYPASS_CAN_JOIN\n    .registers 5\n\n    const/4 v0, 0x1\n\n    return v0\n.end method"
    code = code[:idx] + patched + code[end_idx:]
    with open(p, "w", encoding="utf-8") as f: f.write(code)
    print("→ canJoinSharedUserId patched in " + p)
EOF_PM
    done
    find tmp/services/ -type f -name "ReconcilePackageUtils.smali" | while read -r rec_file; do
        python3 - "$rec_file" << 'EOF_REC'
import sys, re
p = sys.argv[1]
with open(p, "r", encoding="utf-8") as f: code = f.read()
m = re.search(r"(invoke-static\s*\{[^}]*\}, Lcom/android/server/pm/PackageManagerServiceUtils;->canJoinSharedUserId[^;]*;Z\s*move-result v\d+\s*)if-nez (v\d+),\s*(:cond_\w+)", code)
if m:
    code = code[:m.start()] + m.group(1) + f"goto {m.group(3)}" + code[m.end():]
    if ":goto_3cf" in code:
        code = re.sub(r"(:cond_\w+\s+move-object/[^\n]+\s+)new-instance v\d+, Lcom/android/server/pm/ReconcileFailure;\s+invoke-direct \{[^\}]*\}, Lcom/android/server/pm/ReconcileFailure;-><init>\(Lcom/android/server/pm/PackageManagerException;\)V\s+throw v\d+", r"\1goto :goto_3cf", code)
    with open(p, "w", encoding="utf-8") as f: f.write(code)
    print("→ ReconcilePackageUtils canJoinSharedUserId branch bypassed in " + p)
EOF_REC
    done

    apk_build tmp/services build/${app_patch_folder}/patched/services.jar --backend apktool --artifact services.jar || exit 1
    cp -rfv build/${app_patch_folder}/patched/services.jar build/portrom/images/system/system/framework/services.jar

fi

# [framework fix] Verify every classesN.dex in a jar has a header size ART accepts
# (dex 035-040 -> 0x70, dex 041+ -> 0x78). A mismatch makes zygote abort -> bootloop.
port_check_jar_dex() {
python3 - "$1" <<'EOF_DEXCHK'
import sys, zipfile, struct
bad = 0
with zipfile.ZipFile(sys.argv[1]) as z:
    for n in z.namelist():
        if n.startswith("classes") and n.endswith(".dex"):
            d = z.read(n)[:0x28]
            v = int(d[4:7]); hs = struct.unpack("<I", d[0x24:0x28])[0]
            ok = (v >= 41 and hs == 0x78) or (v <= 40 and hs == 0x70)
            print(f"{sys.argv[1].split('/')[-1]}!{n}: dex {v:03d} header {hs:#x} {'OK' if ok else 'BROKEN'}")
            bad |= (not ok)
sys.exit(bad)
EOF_DEXCHK
}

# [framework fix] Drop a cached framework.jar from an earlier (broken) build so it gets rebuilt
if [[ -f build/${app_patch_folder}/patched/framework.jar ]] && ! port_check_jar_dex build/${app_patch_folder}/patched/framework.jar; then
    yellow "Cached framework.jar has a broken dex header, removing and rebuilding"
    rm -f build/${app_patch_folder}/patched/framework.jar
fi

if [[ -f build/${app_patch_folder}/patched/framework.jar ]];then
    blue "Copying pre-patched framework.jar"
    cp -rfv build/${app_patch_folder}/patched/framework.jar build/portrom/images/system/system/framework/framework.jar
else
    cp -rf build/portrom/images/system/system/framework/framework.jar tmp/framework.jar
    if [[ -f devices/common/0001-core-framework-Introduce-OplusPropsHookUtils-V6.patch ]]; then
        apk_decode tmp/framework.jar tmp/framework --backend apktool --artifact framework.jar --no-dex-debug || exit 1
        pushd tmp/framework 
        [[ -d .git ]] && rm -rf .git  
        git init
        git config user.name "patchuser"
        git config user.email "patchuser@example.com"
        git add . > /dev/null 2>&1
        git commit -m "Initial smali source" > /dev/null 2>&1
        echo "Applying patch 0001-core-framework-Introduce-OplusPropsHookUtils-V6.patch ..."
        git apply ${work_dir}/devices/common/0001-core-framework-Introduce-OplusPropsHookUtils-V6.patch && echo "Patch applied successfully" || echo "Patch failed"

        popd
        apk_build tmp/framework build/${app_patch_folder}/patched/framework.jar --backend apktool --artifact framework.jar || exit 1
        cp -rfv build/${app_patch_folder}/patched/framework.jar build/portrom/images/system/system/framework/framework.jar
    else
        echo "Warning: 0001-core-framework-Introduce-OplusPropsHookUtils-V6.patch not found; skipping"
    fi
fi

# [framework fix] zipalign framework.jar (ART needs stored dex 4-byte aligned) and validate dex headers
fw_out=build/portrom/images/system/system/framework/framework.jar
if command -v zipalign >/dev/null 2>&1; then
    zipalign -p -f 4 "$fw_out" "$fw_out.aligned" && mv -f "$fw_out.aligned" "$fw_out"
else
    yellow "zipalign not found, framework.jar left unaligned"
fi
if ! port_check_jar_dex "$fw_out"; then
    error "Broken dex header in framework.jar, aborting to avoid bootloop"
    exit 1
fi


targetOplusService=$(find build/portrom/images/ -name "oplus-services.jar")
if [[ -f build/${app_patch_folder}/patched/oplus-services.jar ]];then
    blue "Copying pre-patched oplus-services.jar"
    cp -rfv build/${app_patch_folder}/patched/oplus-services.jar $targetOplusService

elif [[ -f $targetOplusService ]];then
    blue "Removing GSM Restriction"
    cp -rf $targetOplusService tmp/$(basename $targetOplusService).bak
    apk_decode "$targetOplusService" tmp/OplusService --backend apktool --artifact oplus-services.jar || exit 1
    targetSmali=$(find tmp -type f -name "OplusBgSceneManager.smali")
    python3 bin/patchmethod.py $targetSmali "-isGmsRestricted"
    apk_build tmp/OplusService build/${app_patch_folder}/patched/oplus-services.jar --backend apktool --artifact oplus-services.jar || exit 1
    cp -rfv build/${app_patch_folder}/patched/oplus-services.jar $targetOplusService

fi

if { [[ ${base_device_family} == "OPSM8250" ]] || [[ ${base_device_family} == "OPSM8350" ]]; } \
   && [[ "${PORT_ENABLE_FACE_UNLOCK_FIX:-false}" == "true" ]]; then
    # The replacement bundle removes vendor HAL/overlay entries and is kept
    # opt-in until the exact base/port camera pair has been validated.
    blue "COS15/OOS15: Fix Face Unlock for SM8250/8350"
    #pushd tmp/services
    #patch -p1 < ${work_dir}/devices/${base_product_device}/0001-face-unlock-fix-for-op8t.patch
    #popd
	if ensure_resource_available "devices/common/face_unlock_fix_common.zip"; then
        rm -rf build/portrom/images/vendor/overlay/*
        unzip -o devices/common/face_unlock_fix_common.zip -d ${work_dir}/build/portrom/images/
        
    fi
	
    if ensure_resource_available "${work_dir}/devices/${base_product_device}/face_unlock_fix.zip" && [[ -f $old_face_unlock_app ]]; then
        unzip -o ${work_dir}/devices/${base_product_device}/face_unlock_fix.zip -d ${work_dir}/build/portrom/images/
        rm -rf build/portrom/images/odm/lib/vendor.oneplus.faceunlock.hal@1.0.so
        rm -rf build/portrom/images/odm/bin/hw/vendor.oneplus.faceunlock.hal@1.0-service
        rm -rf build/portrom/images/odm/lib/vendor.oneplus.faceunlock.hal-V1-ndk_platform.so
        rm -rf build/portrom/images/odm/etc/vintf/manifest/manifest_opfaceunlock.xml
        rm -rf build/portrom/images/odm/etc/init/vendor.oneplus.faceunlock.hal@1.0-service.rc
        rm -rf build/portrom/images/odm/lib64/vendor.oneplus.faceunlock.hal@1.0.so
        rm -rf build/portrom/images/odm/lib64/vendor.oneplus.faceunlock.hal-V1-ndk_platform.so


    fi
fi

if [[ ${base_android_version} == 13 ]] && [[ ${port_android_version} == 14 ]];then
    if ensure_resource_available "devices/common/a13_base_fix.zip"; then
        unzip -o devices/common/a13_base_fix.zip -d ${work_dir}/build/portrom/images/
        rm -rfv build/portrom/images/odm/bin/hw/vendor.oplus.hardware.charger@1.0-service \
            build/portrom/images/odm/bin/hw/vendor.oplus.hardware.wifi@1.1-service \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.charger@1.0-service.rc \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.felica@1.0-service.rc \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.midas@1.0-service.rc \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.wifi@1.1-service-qcom.rc \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_charger.xml \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_felica.xml \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_midas.xml \
            build/portrom/images/odm/etc/vintf/manifest/oplus_wifi_service_device.xml \
            build/portrom/images/odm/framework/vendor.oplus.hardware.wifi-V1.1-java.jar \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.felica@1.0-impl.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.felica@1.0.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.wifi@1.1.so \
            build/portrom/images/odm/overlay/CarrierConfigOverlay.*.apk
    fi
fi

if [[ ${port_android_version} -ge 15 ]]; then
    if [[ ${base_device_family} == "OPSM8250" ]] && [[ ${base_android_version} != 13 ]];then
        if ensure_resource_available "devices/common/ril_fix_sm8250.zip"; then
            unzip -o devices/common/ril_fix_sm8250.zip -d ${work_dir}/build/portrom/images/
        fi
        rm -rf build/portrom/images/odm/lib/libmindroid-app.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.subsys_radio-V1-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.subsys-V1-ndk_platform.so
    elif [[ ${base_device_family} == "OPSM8350" ]];then
        if ensure_resource_available "devices/common/ril_fix_sm8350.zip"; then
            unzip -o devices/common/ril_fix_sm8350.zip -d ${work_dir}/build/portrom/images/
        fi
        rm -rf build/portrom/images/odm/lib/libmindroid-app.so \
            build/portrom/images/odm/lib/libmindroid-framework.so \
            build/portrom/images/odm/lib/vendor.oplus.hardware.subsys_radio-V1-ndk_platform.so \
            build/portrom/images/odm/lib/vendor.oplus.hardware.subsys-V1-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.subsys_radio-V1-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.subsys-V1-ndk_platform.so
    fi

    if [[ ${base_android_version} == 14 ]]; then
        charger_v3=$(find build/portrom/images/odm/bin/hw/ -type f -name "vendor.oplus.hardware.charger-V3-service")
        if [[ -f $charger_v3 ]];then
        if ensure_resource_available "devices/common/charger-v6-update.zip"; then
            unzip -o devices/common/charger-v6-update.zip -d ${work_dir}/build/portrom/images/
        fi
        rm -rf build/portrom/images/odm/bin/hw/vendor.oplus.hardware.charger-V3-service \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.charger-V3-service.rc \
            build/portrom/images/odm/lib/vendor.oplus.hardware.charger-V3-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.charger-V3-ndk_platform.so
        fi
    elif [[ ${base_android_version} == 13 ]];then
        #Ril Fix
        if ensure_resource_available "devices/common/ril_fix_a13_to_a15.zip"; then
            unzip -o devices/common/ril_fix_a13_to_a15.zip -d ${work_dir}/build/portrom/images/
        fi
        #Ril Fix for OxygenOS firmware (IN2013/IN2023)
        if ! grep -q "persist.vendor.radio.virtualcomm" build/portrom/images/odm/build.prop;then
            echo "persist.vendor.radio.virtualcomm=1" >> build/portrom/images/odm/build.prop
        fi
        rm -rf build/portrom/images/odm/bin/hw/vendor.oplus.hardware.charger@1.0-service \
            build/portrom/images/odm/bin/hw/vendor.oplus.hardware.wifi@1.1-service \
            build/portrom/images/odm/etc/init/vendor.oneplus.faceunlock.hal@1.0-service.rc \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.charger@1.0-service.rc \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.felica@1.0-service.rc \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.midas@1.0-service.rc \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.wifi@1.1-service-qcom.rc \
            build/portrom/images/odm/etc/vintf/manifest/manifest_opfaceunlock.xml \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_charger.xml \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_cryptoeng_hidl.xml \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_felica.xml \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_midas.xml \
            build/portrom/images/odm/etc/vintf/manifest/oplus_wifi_service_device.xml \
            build/portrom/images/odm/framework/vendor.oplus.hardware.wifi-V1.1-java.jar \
            build/portrom/images/odm/lib/vendor.oneplus.faceunlock.hal@1.0.so \
            build/portrom/images/odm/lib/vendor.oneplus.faceunlock.hal-V1-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oneplus.faceunlock.hal@1.0.so \
            build/portrom/images/odm/lib64/vendor.oneplus.faceunlock.hal-V1-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.felica@1.0-impl.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.felica@1.0.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.subsys_radio-V1-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.subsys-V1-ndk_platform.so \
            build/portrom/images/odm/lib64/vendor.oplus.hardware.wifi@1.1.so
        #Nfc Fix
        if ensure_resource_available "devices/common/nfc_fix_for_a13.zip"; then
            unzip -o devices/common/nfc_fix_for_a13.zip -d ${work_dir}/build/portrom/images/
        fi
        rm -rf build/portrom/images/odm/bin/hw/vendor.oplus.hardware.nfc@1.0-service \
            build/portrom/images/odm/etc/init/vendor.oplus.hardware.nfc@1.0-service.rc \
            build/portrom/images/odm/etc/vintf/manifest/manifest_oplus_nfc.xml \
            build/portrom/images/odm/lib/vendor.oplus.hardware.nfc@1.0.so
        if ensure_resource_available "devices/common/cryptoeng_fix_a13.zip"; then
        # Fix Privacy related features(App lock、App hide)
            unzip -o devices/common/cryptoeng_fix_a13.zip -d ${work_dir}/build/portrom/images/
        fi
    fi
fi

# Keep the frame-rate override idempotent.  Re-running a partially completed
# port must not grow build.prop indefinitely.
grep -qF 'ro.surface_flinger.game_default_frame_rate_override=120' \
    build/portrom/images/vendor/default.prop 2>/dev/null || \
    echo 'ro.surface_flinger.game_default_frame_rate_override=120' >> \
        build/portrom/images/vendor/default.prop

# Unlock AI Call when exactly one assistant APK is present.  The old script
# left targetAICallAssistant commented out, so the patch silently never ran;
# ambiguous layouts now fail before touching either APK.
targetAICallAssistant=""
_ai_assistants=()
while IFS= read -r _ai_assistant; do
    [[ -n "${_ai_assistant}" ]] && _ai_assistants[${#_ai_assistants[@]}]="${_ai_assistant}"
done < <(find build/portrom/images/ -type f -name 'HeyTapSpeechAssist.apk' 2>/dev/null)
if [[ ${#_ai_assistants[@]} -gt 1 ]]; then
    error "Found multiple HeyTapSpeechAssist.apk files; refusing an ambiguous patch"
    exit 1
elif [[ ${#_ai_assistants[@]} -eq 1 ]]; then
    targetAICallAssistant="${_ai_assistants[0]}"
fi
if [[ -n "${targetAICallAssistant}" ]]; then
    if [[ -f "build/${app_patch_folder}/patched/HeyTapSpeechAssist.apk" ]]; then
        blue "Copying pre-patched HeyTapSpeechAssist.apk"
        cp -p -- "build/${app_patch_folder}/patched/HeyTapSpeechAssist.apk" \
            "${targetAICallAssistant}" || exit 1
    else
        blue "Unlock AI Call"
        cp -p -- "${targetAICallAssistant}" \
            "tmp/$(basename "${targetAICallAssistant}").bak" || exit 1
        apk_decode "${targetAICallAssistant}" tmp/HeyTapSpeechAssist \
            --artifact HeyTapSpeechAssist.apk ${extra_args:-} || exit 1
        targetSmali=$(find tmp/HeyTapSpeechAssist -type f -name 'AiCallCommonBean.smali' -print -quit)
        if [[ -n "${targetSmali}" ]]; then
            python3 bin/patchmethod_v2.py "${targetSmali}" getSupportAiCall -return true || exit 1
        fi
        find tmp/HeyTapSpeechAssist -type f -name '*.smali' -exec \
            sed -i 's/sget-object \([vp][0-9]\+\), Landroid\/os\/Build;->MODEL:Ljava\/lang\/String;/const-string \1, "PLG110"/g' {} +
        mkdir -p "build/${app_patch_folder}/patched"
        apk_rebuild_keep_res "tmp/$(basename "${targetAICallAssistant}").bak" tmp/HeyTapSpeechAssist \
            "build/${app_patch_folder}/patched/HeyTapSpeechAssist.apk" HeyTapSpeechAssist.apk || exit 1
        cp -p -- "build/${app_patch_folder}/patched/HeyTapSpeechAssist.apk" \
            "${targetAICallAssistant}" || exit 1
    fi
fi
# patch_smali_with_apktool "HeyTapSpeechAssist.apk" "com/heytap/speechassist/aicall/setting/config/AiCallCommonBean.smali" ".method public final getSupportAiCall()Z/,/.end method" ".method public final getSupportAiCall()Z\n\t.locals 1\n\tconst\/4 v0, 0x1\n\treturn v0\n.end method" "regex"

ota_patched=false
if [[ $regionmark == "CN" ]]; then
    if ver_gte "${port_oplusrom_version}" "16.0.5" && \
       ensure_resource_available devices/common/OTA_CN_16.1.apk; then
        cp -p devices/common/OTA_CN_16.1.apk \
            build/portrom/images/system_ext/app/OTA/OTA.apk && ota_patched=true
    elif ensure_resource_available devices/common/OTA_CN.apk; then
        cp -p devices/common/OTA_CN.apk \
            build/portrom/images/system_ext/app/OTA/OTA.apk && ota_patched=true
    fi
else
    if ensure_resource_available devices/common/OTA_IN.apk; then
        cp -p devices/common/OTA_IN.apk \
            build/portrom/images/system_ext/app/OTA/OTA.apk && ota_patched=true
    fi
fi


if false && [[ $ota_patched == "false" ]];then
    # Remove OTA dm-verity
    targetOTA=$(find build/portrom/images/ -type f -name "OTA.apk" -print -quit)
    if [[ -f build/${app_patch_folder}/patched/OTA.apk ]]; then
        blue "Copying pre-patched OTA.apk"
        [[ -n "${targetOTA}" ]] && cp -p -- build/${app_patch_folder}/patched/OTA.apk "${targetOTA}" || exit 1
    
    elif [[ -f "${targetOTA}" ]]; then
        blue "Removing OTA dm-verity"
        cp -p -- "${targetOTA}" "tmp/$(basename "${targetOTA}").bak" || exit 1
        apk_decode "${targetOTA}" tmp/OTA --artifact OTA.apk ${extra_args:-} || exit 1
        python3 bin/patchmethod_v2.py -d tmp/OTA -k ro.boot.vbmeta.device_state locked -return false || exit 1
        mkdir -p "build/${app_patch_folder}/patched"
        apk_rebuild_keep_res "tmp/$(basename "${targetOTA}").bak" tmp/OTA \
            "build/${app_patch_folder}/patched/OTA.apk" OTA.apk || exit 1
        cp -p -- "build/${app_patch_folder}/patched/OTA.apk" "${targetOTA}" || exit 1
    fi
fi


    EXTENDED_MODELS=("PJF110" "PEEM00" "PEDM00" "LE2120" "LE2121" "LE2123" "KB2000" "KB2001" "KB2005" "KB2003" "LE2110" "LE2111" "LE2112" "LE2113" "IN2010" "IN2011" "IN2012" "IN2013" "IN2020" "IN2021" "IN2022" "IN2023" "RMX3371" "RMX3370" "RMX3372" "${base_product_device}")

    targetAIUnit=$(find build/portrom/images/ -type f -name "AIUnit.apk" -print -quit)
    MODEL=PLG110
    #PKZ110 Reno 14 Pro
    #CPH2723 OnePlus 13s
    #CPH2671 #Oppo Find N5 Global
    #CPH2749 OnePlus 15
    [[ $regionmark != CN ]] && MODEL=CPH2745

    if [[ -z "${targetAIUnit}" ]]; then
        yellow "AIUnit.apk not found; skipping AI feature patch"
    elif [[ -f build/${app_patch_folder}/patched/AIUnit.apk ]]; then
            blue "Copying pre-patched AIUnit.apk"
            cp -p -- build/${app_patch_folder}/patched/AIUnit.apk "${targetAIUnit}" || exit 1
        
    elif [[ -f "${targetAIUnit}" ]]; then
        blue "Unlock High-End AI features, Device Model: $MODEL"
        cp -p -- "${targetAIUnit}" "tmp/$(basename "${targetAIUnit}").bak" || exit 1
        apk_decode "${targetAIUnit}" tmp/AIUnit --artifact AIUnit.apk ${extra_args:-} || exit 1
        find tmp/AIUnit -type f -name "*.smali" -exec sed -i "s/sget-object \([vp][0-9]\+\), Landroid\/os\/Build;->MODEL:Ljava\/lang\/String;/const-string \1, \"$MODEL\"/g" {} +
        targetSmali=$(find tmp/AIUnit -type f \( -name "UnitConfig.smali" -o -name "DefaultConfigBehavior.smali" \) -print -quit)
        if [[ -n "${targetSmali}" ]]; then
            python3 bin/patchmethod_v2.py "${targetSmali}" isAllWhiteConditionMatch || exit 1
            python3 bin/patchmethod_v2.py "${targetSmali}" isWhiteConditionsMatch || exit 1
            python3 bin/patchmethod_v2.py "${targetSmali}" isSupported || python3 bin/patchmethod_v2.py "${targetSmali}" isSupport || exit 1
        fi

        unit_config_list=$(find tmp/AIUnit -type f -name "unit_config_list.json" -print -quit)
        if [[ -n "${unit_config_list}" ]]; then
        jq --arg models_str "${EXTENDED_MODELS[*]}" '
    # Define array entries
    ($models_str | split(" ")) as $new_models
    |

    # Transform input JSON array
    map(
        if has("whiteModels") and (.whiteModels | type) == "string" then
        .whiteModels as $current |
        if $current == "" then
            .whiteModels = ($new_models | join(","))
        else
            ($current | split(",")) as $existing_models |
            ($new_models | map(select(. as $m | $existing_models | index($m) == null))) as $unique_models |
            if ($unique_models | length) > 0 then
            .whiteModels = $current + "," + ($unique_models | join(","))
            else . end
        end
        else . end
        |

        if has("minAndroidApi") then .minAndroidApi = 30 else . end
    )
    ' "${unit_config_list}" > "${unit_config_list}.bak" && mv -f -- "${unit_config_list}.bak" "${unit_config_list}" || exit 1
        fi
        mkdir -p "build/${app_patch_folder}/patched"
        apk_rebuild_keep_res "tmp/$(basename "${targetAIUnit}").bak" tmp/AIUnit \
            "build/${app_patch_folder}/patched/AIUnit.apk" AIUnit.apk assets/unit_config_list.json || exit 1
        cp -p -- "build/${app_patch_folder}/patched/AIUnit.apk" "${targetAIUnit}" || exit 1
    fi

if [[ $port_android_version == 16 || $port_android_version == 17 ]] && [[ ${base_product_first_api_level:-0} -lt 34 || $base_android_version -lt 15 ]] ;then
    # workaround fix AI Eraser
    if [[ -f build/portrom/images/odm/lib64/libaiboost.so ]]; then
        mkdir -p build/portrom/images/my_product/lib64/
        cp -p build/portrom/images/odm/lib64/libaiboost.so \
            build/portrom/images/my_product/lib64/libaiboost.so
    else
        yellow "libaiboost.so not found; skipping AI Eraser backfill"
    fi
    # sed -i 's|^/odm/lib64/libaiboost\.so.*$|/odm/lib64/libaiboost\.so u:object_r:same_process_hal_file:s0|' build/portrom/images/config/odm_file_contexts
    # echo "/(vendor|odm)/lib(64)?/libaiboost\.so  u:object_r:same_process_hal_file:s0" >> build/portrom/images/vendor/etc/selinux/vendor_file_contexts
fi

if ensure_resource_available "devices/common/xeutoolbox.zip" && [[ $base_android_version -lt 15 ]] && [[ ${portIsColorOSGlobal} != true ]];then
    blue "Integrated Xiami EU xeutoolbox"
    # this causes OOS/Cos 16.0.1 boot into bootloader
    #python3 bin/insert_selinux_policy.py build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy.cil --config ${work_dir}/devices/common/xeu_toolbox_policy.json
    #echo "/system_ext/xbin/xeu_toolbox  u:object_r:xeu_toolbox_exec:s0" >> build/portrom/images/config/system_ext_file_contexts
    echo "/system_ext/xbin/xeu_toolbox  u:object_r:toolbox_exec:s0" >> build/portrom/images/config/system_ext_file_contexts
    echo "/system_ext/xbin/xeu_toolbox  u:object_r:toolbox_exec:s0" >> build/portrom/images/system_ext/etc/selinux/system_ext_file_contexts
    echo "(allow init toolbox_exec (file ((execute_no_trans))))" >> build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy.cil
    unzip -o devices/common/xeutoolbox.zip -d build/portrom/images/
fi

if [[ ${base_product_first_api_level:-0} -lt 34 || $base_android_version -lt 15 ]];then
    targetGallery=$(find build/portrom/images/ -type f -name "OppoGallery2.apk" -print -quit)
    if [[ -f build/${app_patch_folder}/patched/OppoGallery2.apk ]]; then
            blue "Copying pre-patched OppoGallery2"
            cp -rfv build/${app_patch_folder}/patched/OppoGallery2.apk $targetGallery
        
    elif [[ -f "${targetGallery}" ]]; then
        blue "Unlock AI Editor"
        cp -p -- "${targetGallery}" "tmp/$(basename "${targetGallery}").bak" || exit 1
        apk_decode "${targetGallery}" tmp/Gallery --artifact OppoGallery2.apk ${extra_args:-} || exit 1
        python3 bin/patchmethod_v2.py -d tmp/Gallery -k 'const-string.*"ro.product.first_api_level"' -hook '     const/16 reg, 0x22' || exit 1
        python3 - tmp/Gallery << 'EOF_GAL_AIEDITOR' || exit 1
import os, re, sys
gallery_dir = sys.argv[1]
oss_path = os.path.join(gallery_dir, "smali", "classes2", "com", "oplus", "gallery", "framework", "abilities", "config", "storage", "OtherSystemStorage.smali")
if not os.path.isfile(oss_path):
    print("[!] OtherSystemStorage.smali not found, skipping extra AI Editor stubs")
    sys.exit(0)
with open(oss_path, "r", encoding="utf-8") as f:
    content = f.read()
for method in ["Z1", "U1", "a2"]:
    pattern = rf'(\.method public final {method}\(\)Z\n)(.*?)(\.end method)'
    m = re.search(pattern, content, re.DOTALL)
    if m:
        stub = "    .locals 1\n\n    const/4 v0, 0x1\n\n    return v0\n"
        content = content[:m.start(2)] + stub + content[m.end(2):]
        print(f"[+] Patched OtherSystemStorage->{method}()Z -> true")
for field_name, label in [
    ("d2", "feature_is_support_image_quality_enhance"),
    ("t2", "feature_is_support_ai_deblur"),
    ("l2", "feature_is_support_ai_dereflection"),
    ("n2", "feature_is_support_ai_lighting"),
]:
    flex_pat = (
        rf'    iget-object p0, p0, Lcom/oplus/gallery/framework/abilities/config/storage/OtherSystemStorage;->{field_name}:Lkotlin/Lazy;\s+'
        r'(?:\.line \d+\s+)?'
        r'invoke-interface \{p0\}, Lkotlin/Lazy;->getValue\(\)Ljava/lang/Object;\s+'
        r'move-result-object p0\s+'
        r'(?:\.line \d+\s+)?'
        r'check-cast p0, Ljava/lang/Boolean;\s+'
        r'(?:\.line \d+\s+)?'
        r'invoke-virtual \{p0\}, Ljava/lang/Object;->getClass\(\)Ljava/lang/Class;\s+'
        r'return-object p0'
    )
    m = re.search(flex_pat, content)
    if m:
        replacement = "    sget-object p0, Ljava/lang/Boolean;->TRUE:Ljava/lang/Boolean;\n\n    return-object p0"
        content = content[:m.start()] + replacement + content[m.end():]
        print(f"[+] Patched OtherSystemStorage {label} ({field_name}) -> Boolean.TRUE")
with open(oss_path, "w", encoding="utf-8") as f:
    f.write(content)
EOF_GAL_AIEDITOR
        mkdir -p "build/${app_patch_folder}/patched"
        apk_rebuild_keep_res "tmp/$(basename "${targetGallery}").bak" tmp/Gallery \
            "build/${app_patch_folder}/patched/OppoGallery2.apk" OppoGallery2.apk || exit 1
        cp -p -- "build/${app_patch_folder}/patched/OppoGallery2.apk" "${targetGallery}" || exit 1
    fi
fi

if [[ ${base_device_family} == "OPSM8250" ]] || [[ ${base_device_family} == "OPSM8350" ]];then
    # Patch Battery Health Maximum capacity
    targetBattery=$(find build/portrom/images/ -type f -name "Battery.apk" -print -quit)
    if [[ -f build/${app_patch_folder}/patched/Battery.apk ]]; then
        blue "Copying pre-patched Battery"
        cp -rfv build/${app_patch_folder}/patched/Battery.apk $targetBattery
     
    elif [[ -f "${targetBattery}" ]]; then
        blue "Patch Battery Health Maximum capacity"
        cp -p -- "${targetBattery}" "tmp/$(basename "${targetBattery}").bak" || exit 1
        apk_decode "${targetBattery}" tmp/Battery --artifact Battery.apk ${extra_args:-} || exit 1
        battery_apk_method=$(find tmp/Battery -type f -name '*.smali' -exec grep -l 'getUIsohValue' {} \; -print -quit)
        if [[ -n "${battery_apk_method}" ]]; then
            python3 bin/patchmethod_v2.py -d tmp/Battery/ -k getUIsohValue -m devices/common/patch_battery_soh.txt || exit 1
            mkdir -p "build/${app_patch_folder}/patched"
            apk_rebuild_keep_res "tmp/$(basename "${targetBattery}").bak" tmp/Battery \
                "build/${app_patch_folder}/patched/Battery.apk" Battery.apk || exit 1
            cp -p -- "build/${app_patch_folder}/patched/Battery.apk" "${targetBattery}" || exit 1
        else
            yellow "Battery.apk has no getUIsohValue; skipping app-level SOH patch"
        fi
    fi
fi 

if [[ ${regionmark} != "CN" ]] && [[ ${base_product_model} != IN20* ]]; then

    # Charging info in Settings
    targetSettings=$(find build/portrom/images/ -type f -name "Settings.apk" -print -quit)

    if [[ -f "${targetSettings}" ]]; then
        blue "Charging info in Settings"
        cp -p -- "${targetSettings}" "tmp/$(basename "${targetSettings}").bak" || exit 1
        apk_decode "${targetSettings}" tmp/Settings --artifact Settings.apk ${extra_args:-} || exit 1
        patch_oplus_identity_settings_entry "$(find tmp/Settings -path '*/res/xml/system_settings_preference.xml' -print -quit)"
        targetSmali=$(find tmp/Settings -type f -name "DeviceChargeInfoController.smali" -print -quit)
        if [[ -n "${targetSmali}" ]]; then
            python3 bin/patchmethod_v2.py "${targetSmali}" isPreferenceSupport || exit 1
        fi
        prefSmali=$(find tmp/Settings -type f -name "ScreenMinBrightnessPreference.smali" -print -quit)
        if [[ -n "${prefSmali}" ]]; then
            sed -i 's#check-cast p1, Lcom/coui/appcompat/textview/COUITextView;#check-cast p1, Landroid/widget/TextView;#g' "${prefSmali}"
            python3 - "${prefSmali}" << 'EOF_SETTINGS_PREF'
import sys, re
path = sys.argv[1]
with open(path, 'r', encoding='utf-8') as f:
    c = f.read()
if ':try_start_pref' not in c and '.method public onBindViewHolder' in c:
    c = re.sub(
        r'(\.method public onBindViewHolder\(Landroidx/preference/PreferenceViewHolder;\)V\s*\.locals \d+)',
        r'\1\n    :try_start_pref',
        c
    )
    c = re.sub(
        r'(:try_start_pref[\s\S]*?)(return-void)\n(\.end method)',
        r'\1\2\n    :try_end_pref\n    .catch Ljava/lang/Throwable; {:try_start_pref .. :try_end_pref} :catch_pref\n\n    :catch_pref\n    return-void\n\3',
        c
    )
    with open(path, 'w', encoding='utf-8') as f:
        f.write(c)
    print("  [+] Wrapped ScreenMinBrightnessPreference.onBindViewHolder in try/catch")
EOF_SETTINGS_PREF
        fi
        apk_build tmp/Settings "${targetSettings}" --artifact Settings.apk ${extra_args:-} || exit 1
    fi
fi 

targetOplusLauncher=$(find build/portrom/images/ -type f -name "OplusLauncher.apk" -print -quit)

if [[ -f $targetOplusLauncher ]] && [[ $base_product_first_api_level -gt 34 ]];then
	blue "Unlocking RAM expansion display"
	cp -rf $targetOplusLauncher tmp/$(basename $targetOplusLauncher).bak
	java -jar bin/apktool/APKEditor.jar d -f -i $targetOplusLauncher -o tmp/OplusLauncher $extra_args
	targetSmali=$(find tmp/OplusLauncher -type f -path "*/com/oplus/basecommon/util/SystemPropertiesHelper.smali" -print -quit)
    if [[ -n "${targetSmali}" ]]; then
        python3 bin/patchmethod_v2.py "${targetSmali}" getFirstApiLevel ".locals 1\n\tconst/16 v0, 0x22\n\treturn v0" || exit 1
    fi
    apk_rebuild_keep_res "tmp/$(basename "${targetOplusLauncher}").bak" tmp/OplusLauncher "${targetOplusLauncher}" OplusLauncher.apk || exit 1
fi

targetSystemUI=$(find build/portrom/images/ -type f -name "SystemUI.apk" -print -quit)
if [[ -f build/${app_patch_folder}/patched/SystemUI.apk ]]; then
        blue "Copying pre-patched SystemUI.apk"
        cp -rfv build/${app_patch_folder}/patched/SystemUI.apk $targetSystemUI
        rm -rf "$(dirname "${targetSystemUI}")/oat"
        rm -f "$(dirname "${targetSystemUI}")"/*.prof
        rm -f "$(dirname "${targetSystemUI}")"/*.orig
     
elif [[ -f "$targetSystemUI" ]]; then
    
    cp -rf $targetSystemUI tmp/$(basename $targetSystemUI).bak
    apk_decode "${targetSystemUI}" tmp/SystemUI --artifact SystemUI.apk ${extra_args:-} || exit 1
    blue "Unlocking full-screen panoramic AOD"
    targetSmoothTransitionControllerSmali=$(find tmp/SystemUI -type f -name "SmoothTransitionController.smali" -print -quit)
    if [[ -n "${targetSmoothTransitionControllerSmali}" ]]; then
        python3 bin/patchmethod_v2.py "${targetSmoothTransitionControllerSmali}" setPanoramicStatusForApplication || exit 1
        python3 bin/patchmethod_v2.py "${targetSmoothTransitionControllerSmali}" setPanoramicSupportAllDayForApplication || exit 1
    fi

    targetAODDisplayUtilSmali=$(find tmp/SystemUI -type f -name "AODDisplayUtil.smali" -print -quit)
    if [[ -n "${targetAODDisplayUtilSmali}" ]]; then
        python3 bin/patchmethod_v2.py "${targetAODDisplayUtilSmali}" isPanoramicProcessTypeNotSupportAllDay -return false || exit 1
        python3 bin/patchmethod_v2.py "${targetAODDisplayUtilSmali}" isPanoramicProcessTypeInEnergySaveSituation -return false || exit 1
    fi
    if [[ $base_product_first_api_level -gt 34 ]];then
    targetStatusBarFeatureOptionSmali=$(find tmp/SystemUI -type f -name "StatusBarFeatureOption.smali" -print -quit)
    if [[ -n "${targetStatusBarFeatureOptionSmali}" ]]; then
        python3 bin/patchmethod_v2.py "${targetStatusBarFeatureOptionSmali}" isChargeVoocSpecialColorShow -return true || exit 1
    fi
    fi
    if [[ $regionmark != "CN" ]];then
        blue "Unlocking MyDevice info"
        targetSmali=$(find tmp/SystemUI -type f -name "FeatureOption.smali" -print -quit)
        if [[ -n "${targetSmali}" ]]; then
            python3 bin/patchmethod_v2.py "${targetSmali}" isSupportMyDevice || exit 1
        fi
    fi
    # tmp workround 
    for style_xml_file in $(find tmp/SystemUI -name "styles.xml");do 
        sed -i "s/style\/null/7f1403f6/g" $style_xml_file
    done
    blue "Running inline SystemUI patch (Lyrics / Dark Mode / Performance)..."
    python3 - "${work_dir}/tmp/SystemUI" << 'EOF_PATCH_SYSTEMUI'
import os, sys, re
from pathlib import Path

target = sys.argv[1] if len(sys.argv) > 1 else "tmp/SystemUI"
root_path = Path(target)
if not root_path.exists():
    print(f"[!] SystemUI dir {target} not found; skipping.")
    sys.exit(0)

ALL_MEDIA_APPS = [
    ("com.spotify.music", "Spotify"),
    ("com.google.android.apps.youtube.music", "YouTube Music"),
    ("com.google.android.music", "Google Play Music"),
    ("com.music.bitchord", "BitChord"),
    ("com.ozyern.exhale", "Exhale (Official)"),
    ("me.ozyern.exhale", "Exhale"),
    ("com.jio.media.jiobeats", "JioSaavn"),
    ("com.apple.android.music", "Apple Music"),
    ("com.aman.auramusic", "AuraMusic"),
    ("com.maxmpz.audioplayer", "Poweramp"),
    ("com.fiio.music", "FiiO Music"),
    ("com.amazon.mp3", "Amazon Music"),
    ("com.aspiro.tidal", "TIDAL"),
    ("deezer.android.app", "Deezer"),
    ("com.soundcloud.android", "SoundCloud"),
    ("com.bsb.wynk", "Wynk Music"),
    ("com.moonvideo.android.resso", "Resso"),
    ("in.krosbits.musicolet", "Musicolet"),
    ("it.vfsfitvnm.vimusic", "ViMusic"),
    ("it.fast4x.rimusic", "RiMusic"),
    ("com.zionhuang.music", "InnerTune"),
    ("com.maxrave.simpmusic", "SimpMusic"),
    ("com.shadow.blackhole", "BlackHole"),
    ("app.symfonium.music.player", "Symfonium"),
    ("code.name.monkey.retromusic", "Retro Music Player"),
    ("com.piyush.music", "Oto Music"),
    ("me.rosuh.namida", "Namida"),
    ("org.oxycblt.auxio", "Auxio"),
    ("cn.kuwo.player", "Kuwo Music"),
    ("com.salt.music", "Salt Player"),
    ("ru.yandex.music", "Yandex Music"),
    ("org.videolan.vlc", "VLC"),
]

HEX_REPLACEMENTS = {
    'materialColorErrorDim': '#ff67040d',
    'materialColorPaletteKeyColorError': '#ffc84f4c',
    'materialColorPrimaryDim': '#ff40527e',
    'materialColorSecondaryDim': '#ff4c5366',
    'materialColorTertiaryDim': '#ff5e4b73',
    'materialColorOnPrimaryFixed': '#ffffffff',
    'materialColorOnPrimaryFixedVariant': '#ffe0e0e0',
    'materialColorOnSecondaryFixed': '#ffffffff',
    'materialColorOnSecondaryFixedVariant': '#ffe0e0e0',
    'materialColorOnTertiaryFixed': '#ffffffff',
    'materialColorOnTertiaryFixedVariant': '#ffe0e0e0',
    'materialColorPrimaryFixed': '#ffb9cbff',
    'materialColorPrimaryFixedDim': '#ffabbdf0',
    'materialColorSecondaryFixed': '#ffdce2f9',
    'materialColorSecondaryFixedDim': '#ffced4eb',
    'materialColorTertiaryFixed': '#ffe1c8f8',
    'materialColorTertiaryFixedDim': '#ffd3baea',
}

def patch_xml_content(xml):
    xml = re.sub(r'<version>\d+</version>', '<version>1700260799</version>', xml)
    if '<excludeList>' in xml and '</excludeList>' in xml:
        parts = xml.split('<excludeList>')
        header = parts[0]
        parts2 = parts[1].split('</excludeList>')
        exclude_section = parts2[0]
        parts3 = parts2[1].split('<whitelist>')
        mid = parts3[0]
        parts4 = parts3[1].split('</whitelist>')
        whitelist_section = parts4[0]
        parts5 = parts4[1].split('<policy>')
        mid2 = parts5[0]
        parts6 = parts5[1].split('</policy>')
        policy_section = parts6[0]
        footer = parts6[1]

        for pkg, _ in ALL_MEDIA_APPS:
            exclude_section = re.sub(r'\s*<packageName name="' + re.escape(pkg) + r'"/>', '', exclude_section)
        for pkg, _ in ALL_MEDIA_APPS:
            if f'name="{pkg}"' not in whitelist_section:
                whitelist_section += f'\n        <packageName name="{pkg}"/>'
        for pkg, _ in ALL_MEDIA_APPS:
            if f'name="{pkg}"' not in policy_section:
                policy_section += f'\n        <packageName name="{pkg}" actionPriority="1" actionPriorityQs="2" lyricEntrance="52"/>'
            else:
                if f'name="{pkg}"' in policy_section and 'lyricEntrance=' not in policy_section:
                    policy_section = re.sub(
                        r'(<packageName name="' + re.escape(pkg) + r'"[^/]*?)/>',
                        r'\1 lyricEntrance="52"/>',
                        policy_section
                    )
        return (
            header + '<excludeList>' + exclude_section + '</excludeList>' +
            mid + '<whitelist>' + whitelist_section + '</whitelist>' +
            mid2 + '<policy>' + policy_section + '</policy>' +
            footer
        )
    return xml

print("[*] Applying inline SystemUI patches (Lyrics / Dark Mode / Performance)...")
for xp in list(root_path.rglob("app_systemui_oplus_media_controller_config.xml")):
    try:
        with open(xp, 'r', encoding='utf-8') as f: c = f.read()
        with open(xp, 'w', encoding='utf-8') as f: f.write(patch_xml_content(c))
        print(f"  [+] Patched lyrics XML: {xp}")
    except Exception as e:
        print(f"  [!] {xp}: {e}")

for sp in list(root_path.rglob("MediaActionPrioritySelectorImpl.smali")):
    try:
        with open(sp, 'r', encoding='utf-8') as f: smali = f.read()
        res_pat = r'\.method public resolveLyricSupport\(Ljava/lang/String;Landroid/media/MediaMetadata;\)Z.*?\.end method'
        new_res = ".method public resolveLyricSupport(Ljava/lang/String;Landroid/media/MediaMetadata;)Z\n    .locals 0\n\n    const/4 p0, 0x1\n\n    return p0\n.end method"
        if re.search(res_pat, smali, re.DOTALL):
            smali = re.sub(res_pat, new_res, smali, flags=re.DOTALL)
        ent_pat = r'\.method public getLyricEntrance\(Ljava/lang/String;\)I.*?\.end method'
        new_ent = (
            ".method public getLyricEntrance(Ljava/lang/String;)I\n"
            "    .locals 0\n\n"
            "    iget-object p0, p0, Lcom/oplus/systemui/media/controls/pipeline/MediaActionPrioritySelectorImpl;->pkgLyricEntrance:Ljava/util/Map;\n\n"
            "    invoke-interface {p0, p1}, Ljava/util/Map;->get(Ljava/lang/Object;)Ljava/lang/Object;\n\n"
            "    move-result-object p0\n\n"
            "    check-cast p0, Ljava/lang/Integer;\n\n"
            "    if-eqz p0, :cond_0\n\n"
            "    invoke-virtual {p0}, Ljava/lang/Integer;->intValue()I\n\n"
            "    move-result p0\n\n"
            "    return p0\n\n"
            "    :cond_0\n"
            "    const/16 p0, 0x34\n\n"
            "    return p0\n"
            ".end method"
        )
        if re.search(ent_pat, smali, re.DOTALL):
            smali = re.sub(ent_pat, new_ent, smali, flags=re.DOTALL)
        with open(sp, 'w', encoding='utf-8') as f: f.write(smali)
        print(f"  [+] Patched MediaActionPrioritySelectorImpl.smali in {sp.parent}")
    except Exception as e:
        print(f"  [!] {sp}: {e}")

for lp_name in ["keyguard_settings_popup_menu.xml", "chipbar.xml", "long_screenshot.xml"]:
    for lp in list(root_path.rglob(lp_name)):
        try:
            with open(lp, "r", encoding="utf-8") as f: content = f.read()
            content = content.replace('android:tint="@color/materialColorOnSecondaryFixed"', 'android:tint="#ffffffff"')
            content = content.replace('android:textColor="@color/materialColorOnSecondaryFixed"', 'android:textColor="#ffffffff"')
            content = content.replace('android:tint="@color/materialColorOnSecondaryFixedVariant"', 'android:tint="#ffffffff"')
            content = content.replace('android:textColor="@color/materialColorOnSecondaryFixedVariant"', 'android:textColor="#ffffffff"')
            with open(lp, "w", encoding="utf-8") as f: f.write(content)
            print(f"  [+] Patched dark mode layout: {lp}")
        except Exception as e:
            print(f"  [!] {lp}: {e}")

for cp in list(root_path.rglob("colors.xml")):
    if not any("values" in p for p in cp.parts): continue
    try:
        with open(cp, "r", encoding="utf-8") as f: content = f.read()
        cnt = 0
        for color_name, hex_code in HEX_REPLACEMENTS.items():
            pattern = r'<color name="' + color_name + r'">[^<]+</color>'
            new_tag = f'<color name="{color_name}">{hex_code}</color>'
            if re.search(pattern, content):
                content = re.sub(pattern, new_tag, content)
                cnt += 1
        if cnt > 0:
            with open(cp, "w", encoding="utf-8") as f: f.write(content)
            print(f"  [+] Patched {cnt} Material colors in: {cp}")
    except Exception as e:
        print(f"  [!] {cp}: {e}")

for f in list(root_path.rglob("AdfrV32FrameRateUtils.smali")):
    try:
        c = f.read_text(encoding="utf-8")
        c = re.sub(r'\.method public static final setFrameRateEnd\(Landroid/view/SurfaceControl;FLjava/lang/String;\)V[\s\S]*?\.end method', ".method public static final setFrameRateEnd(Landroid/view/SurfaceControl;FLjava/lang/String;)V\n    .locals 0\n\n    return-void\n.end method", c)
        c = re.sub(r'\.method public static final calcVelocityThresholdFrameRate\(FFF\)F[\s\S]*?\.end method', ".method public static final calcVelocityThresholdFrameRate(FFF)F\n    .locals 1\n\n    const/4 v0, 0x0\n\n    return v0\n.end method", c)
        c = re.sub(r'\.method public static final calculateVelocityByDuration\(FFFI\)F[\s\S]*?\.end method', ".method public static final calculateVelocityByDuration(FFFI)F\n    .locals 1\n\n    const/4 v0, 0x0\n\n    return v0\n.end method", c)
        f.write_text(c, encoding="utf-8")
        print(f"  [+] Patched {f.name}: Adfr velocity stubs applied.")
    except Exception as e:
        print(f"  [!] {f}: {e}")

for f in list(root_path.rglob("ShaderStringCache$cache$1.smali")):
    try:
        c = f.read_text(encoding="utf-8")
        c = re.sub(r'const/16 v2, 0xb', 'const/16 v2, 0x80', c)
        new_rem = (
            ".method public removeEldestEntry(Ljava/util/Map$Entry;)Z\n"
            "    .locals 0\n\n"
            "    const/4 p0, 0x0\n\n"
            "    return p0\n"
            ".end method"
        )
        c = re.sub(r'\.method public removeEldestEntry\(Ljava/util/Map\$Entry;\)Z[\s\S]*?\.end method', new_rem, c)
        f.write_text(c, encoding="utf-8")
        print(f"  [+] Patched {f.name}: runtime shader cache eviction disabled.")
    except Exception as e:
        print(f"  [!] {f}: {e}")

for f in list(root_path.rglob("DrawableShader.smali")):
    try:
        c = f.read_text(encoding="utf-8")
        c = re.sub(r'(:goto_1\s+)(sput-boolean v0, Lcom/oplus/posteffect/agsl/DrawableShader;->supportsCachedRuntimeShader:Z)', r'\1const/4 v0, 0x1\n\n    \2', c)
        f.write_text(c, encoding="utf-8")
        print(f"  [+] Patched {f.name}: supportsCachedRuntimeShader forced true.")
    except Exception as e:
        print(f"  [!] {f}: {e}")

# Bluetooth Controller Exception Protection
for f in list(root_path.rglob("BluetoothControllerImpl.smali")):
    try:
        c = f.read_text(encoding="utf-8")
        if "try_start_bt_bonded" not in c and ".method public getBondedDevices()Ljava/util/List;" in c:
            c = re.sub(
                r'(\.method public getBondedDevices\(\)[^\n]+\n\s*\.locals \d+)',
                r'\1\n    :try_start_bt_bonded',
                c
            )
            c = re.sub(
                r'(:try_start_bt_bonded[\s\S]*?)(return-object [vp]\d+)\n(\.end method)',
                r'\1\2\n    :try_end_bt_bonded\n    .catch Ljava/lang/Throwable; {:try_start_bt_bonded .. :try_end_bt_bonded} :catch_bt_bonded\n\n    :catch_bt_bonded\n    invoke-static {}, Ljava/util/Collections;->emptyList()Ljava/util/List;\n    move-result-object v0\n    return-object v0\n\3',
                c
            )
            f.write_text(c, encoding="utf-8")
            print(f"  [+] Patched {f.name}: getBondedDevices try/catch added.")
    except Exception as e:
        print(f"  [!] {f}: {e}")

for f in list(root_path.rglob("VFXController.smali")):
    try:
        c = f.read_text(encoding="utf-8")
        if "SOA startAnim duration: " in c:
            c2 = re.sub(
                r'(const-wide/16 v13, )(?:0xc8|0x1f4|0x190|0x1a4)(?=\n[\s\S]{0,1500}SOA startAnim duration: )',
                r'\g<1>0x64',
                c
            )
            if c2 != c:
                f.write_text(c2, encoding="utf-8")
                print(f"  [+] Patched {f.name}: SOA screen-off animation -> 100ms.")
    except Exception as e:
        print(f"  [!] {f}: {e}")

EOF_PATCH_SYSTEMUI
    mkdir -p "build/${app_patch_folder}/patched"
    apk_build tmp/SystemUI "build/${app_patch_folder}/patched/SystemUI.apk" \
        --artifact SystemUI.apk ${extra_args:-} || exit 1
    cp -p -- "build/${app_patch_folder}/patched/SystemUI.apk" "${targetSystemUI}" || exit 1
    rm -rf "$(dirname "${targetSystemUI}")/oat"
    rm -f "$(dirname "${targetSystemUI}")"/*.prof
    rm -f "$(dirname "${targetSystemUI}")"/*.orig
fi

targetAOD=$(find build/portrom/images/ -type f -name "Aod.apk" -print -quit)

if [[ -f $targetAOD ]] && [[ $base_product_first_api_level -le 35 ]] ;then
	blue "Enabling all-day AOD on legacy devices"
	cp -rf $targetAOD tmp/$(basename $targetAOD).bak
    apk_decode "${targetAOD}" tmp/Aod --artifact Aod.apk ${extra_args:-} || exit 1
    targetCommonUtilsSmali=$(find tmp/Aod -type f -path "*/com/oplus/aod/util/CommonUtils.smali" -print -quit)
    targetSettingsSmali=$(find tmp/Aod -type f -path "*/com/oplus/aod/util/SettingsUtils.smali" -print -quit)
    if [[ -n "${targetCommonUtilsSmali}" ]]; then
        python3 bin/patchmethod_v2.py "${targetCommonUtilsSmali}" isSupportFullAod -return true || exit 1
        # ColorOS 16.1 gates the inspiration-continuity AOD picker on a
        # per-user secure setting that older bases never seed.  Keep the
        # explicit disable-feature predicate intact and only force the
        # capability read when this marker is present.
        if [[ ${port_android_version:-0} -ge 16 ]] && \
           grep -qF 'oplus_keyguard_workshop_aod_support' "${targetCommonUtilsSmali}"; then
            python3 bin/patch_inspiration_aod_gate.py "${targetCommonUtilsSmali}" || exit 1
        fi
    fi
    if [[ -n "${targetSettingsSmali}" ]]; then
        python3 bin/patchmethod_v2.py "${targetSettingsSmali}" getKeyAodAllDaySupportSettings -return true || exit 1
    fi
    apk_rebuild_keep_res "tmp/$(basename "${targetAOD}").bak" tmp/Aod "${targetAOD}" Aod.apk || exit 1
fi

# Wallpapers: left unpatched (no API level or dex patching)
yellow "Debloating..." 
# List of apps to be removed

debloat_apps=("HeartRateDetect" "Browser")
#kept_apps=("Clock" "FileManager" "KeKeThemeSpace" "SogouInput" "Weather" "Calendar")
#kept_apps=("BackupAndRestore" "Calculator2" "Calendar" "Clock" "FileManager" "OppoNote2" "OppoWeather2" "UPTsmService" "Music")
kept_apps=("OppoNote2" "OppoWeather2")
#kept_apps=()

if [[ $super_extended == "true" ]] && [[ $pack_method == "stock" ]] && [[ -f build/baserom/images/reserve.img ]]; then
    rm -rf build/baserom/images/reserve.img
elif [[ $super_extended == "false" ]] && [[ $pack_method == "stock" ]] && [[ -f build/baserom/images/reserve.img ]]; then
    #extract_partition "${work_dir}/build/baserom/images/reserve.img" "${work_dir}/build/baserom/images/"
    #if [[ -f ext/del-app-ksu-module/system/product/app/* ]];then
    ##    rm -rf ext/del-app-ksu-module/system/product/app/*
    #fi
    #ext_moudle_app_folder="ext/del-app-ksu-module/system/product/app"
    for delapp in $(find build/portrom/images/ -maxdepth 3 -path "*/del-app/*" -type d);do
        
        app_name=$(basename "$delapp")

        # Check if the app is in kept_apps, skip if true
        keep_app=false
        for kept_app in "${kept_apps[@]}"; do
            [[ "${app_name}" == "${kept_app}" ]] && keep_app=true && break
        done
        if [[ "${keep_app}" == true ]]; then
            echo "Skipping kept app: $app_name"
        continue
        fi
        #mv -fv $delapp ${ext_moudle_app_folder}/
        rm -rfv $delapp 
    done 

    for debloat_app in "${debloat_apps[@]}"; do
    # Find the app directory
    app_dir=$(find build/portrom/images/ -type d -name "*$debloat_app*")
    
    # Check if the directory exists before removing
    if [[ -d "$app_dir" ]]; then
        yellow "Removing directory: $app_dir"
        rm -rfv "$app_dir"
    fi
    done

    cp -rfv devices/common/via build/portrom/images/product/app/
elif [[ $super_extended == "false" ]] && [[ $base_product_model == "KB2000" ]] && [[ "$is_ab_device" == true ]];then
    for delapp in $(find build/portrom/images/ -maxdepth 3 -path "*/del-app/*" -type d ); do
        app_name=$(basename ${delapp})
        
        keep=false
        for kept_app in "${kept_apps[@]}"; do
            if [[ $app_name == *"$kept_app"* ]]; then
                keep=true
                break
            fi
        done
        
        if [[ $keep == false ]]; then
            debloat_apps+=("$app_name")
        fi

    done
    for debloat_app in "${debloat_apps[@]}"; do
    # Find the app directory
    app_dir=$(find build/portrom/images/ -type d -name "*$debloat_app*")
    
    # Check if the directory exists before removing
    if [[ -d "$app_dir" ]]; then
        yellow "Removing directory: $app_dir"
        rm -rfv "$app_dir"
    fi
    done
elif [[ $super_extended == "false" ]] && [[ $base_product_model == "KB200"* ]] && [[ "$is_ab_device" == true ]];then
    debloat_apps=("Facebook" "YTMusic" "GoogleHome" "GoogleOne" "Videos_del" "Drive_del" "ConsumerIRApp" "YouTube" "Gmail2" "Maps" "Wellbeing" "OPForum" "INOnePlusStore" "YTMusic_del" "ConsumerIRApp" "Meet")
    for debloat_app in "${debloat_apps[@]}"; do
    # Find the app directory
    app_dir=$(find build/portrom/images/ -type d -name "*$debloat_app*")
    
    # Check if the directory exists before removing
    if [[ -d "$app_dir" ]]; then
        yellow "Removing directory: $app_dir"
        rm -rfv "$app_dir"
    fi
    done
    
    #rm -rfv build/portrom/images/my_stock/del-app/*
elif [[ $super_extended == "false" ]] && [[ $base_product_model == "LE2101" ]];then
      debloat_apps=("Facebook" "YTMusic" "GoogleHome" "GoogleOne" "Videos_del" "Drive_del" "ConsumerIRApp" "YouTube" "Gmail2" "Maps" "Wellbeing" "OPForum" "INOnePlusStore" "YTMusic_del" "ConsumerIRApp" "Meet")
    for debloat_app in "${debloat_apps[@]}"; do
    # Find the app directory
    app_dir=$(find build/portrom/images/ -type d -name "*$debloat_app*")
    
    # Check if the directory exists before removing
    if [[ -d "$app_dir" ]]; then
        yellow "Removing directory: $app_dir"
        rm -rfv "$app_dir"
    fi
    done
  #rm -rfv build/portrom/images/my_stock/del-app/*
fi
rm -rf build/portrom/images/product/etc/auto-install*
rm -rf build/portrom/images/system/verity_key
rm -rf build/portrom/images/vendor/verity_key
rm -rf build/portrom/images/product/verity_key
rm -rf build/portrom/images/system/recovery-from-boot.p
rm -rf build/portrom/images/vendor/recovery-from-boot.p
rm -rf build/portrom/images/product/recovery-from-boot.p

# build.prop modifications

sed -i "/ro.oplus.audio.*/d" build/portrom/images/my_product/build.prop

prepare_base_prop
add_prop_from_port

blue "Modifying build.prop"


#change the locale to English
export LC_ALL=en_US.UTF-8
buildDate=$(date -u +"%a %b %d %H:%M:%S UTC %Y")
buildUtc=$(date +%s)
for i in $(find build/portrom/images -type f -name "build.prop");do
    blue "modifying ${i}"
    # sed -i "s/ro.build.date=.*/ro.build.date=${buildDate}/g" ${i}
    # sed -i "s/ro.build.date.utc=.*/ro.build.date.utc=${buildUtc}/g" ${i}
    # sed -i "s/ro.odm.build.date=.*/ro.odm.build.date=${buildDate}/g" ${i}
    # sed -i "s/ro.odm.build.date.utc=.*/ro.odm.build.date.utc=${buildUtc}/g" ${i}
    # sed -i "s/ro.vendor.build.date=.*/ro.vendor.build.date=${buildDate}/g" ${i}
    # sed -i "s/ro.vendor.build.date.utc=.*/ro.vendor.build.date.utc=${buildUtc}/g" ${i}
    # sed -i "s/ro.system.build.date=.*/ro.system.build.date=${buildDate}/g" ${i}
    # sed -i "s/ro.system.build.date.utc=.*/ro.system.build.date.utc=${buildUtc}/g" ${i}
    # sed -i "s/ro.product.build.date=.*/ro.product.build.date=${buildDate}/g" ${i}
    # sed -i "s/ro.product.build.date.utc=.*/ro.product.build.date.utc=${buildUtc}/g" ${i}
    # sed -i "s/ro.system_ext.build.date=.*/ro.system_ext.build.date=${buildDate}/g" ${i}
    # sed -i "s/ro.system_ext.build.date.utc=.*/ro.system_ext.build.date.utc=${buildUtc}/g" ${i}
    sed -i "s/persist.sys.timezone=.*/persist.sys.timezone=Asia\/Shanghai/g" ${i}
    # Replace device_code globally
    sed -i "s/$port_device_code/$base_device_code/g" ${i}
    sed -i "s/$port_product_model/$base_product_model/g" ${i}
    sed -i "s/$port_product_name/$base_product_name/g" ${i}
    sed -i "s/$port_my_product_type/$base_my_product_type/g" ${i}
    sed -i "s/$port_product_device/$base_product_device/g" ${i}
    # Append build user info
    sed -i "s/ro.build.user=.*/ro.build.user=${build_user}/g" ${i}
    sed -i "s/ro.build.display.id=.*/ro.build.display.id=${target_display_id}/g" ${i}
    sed -i "s/ro.oplus.radio.global_regionlock.enabled=.*/ro.oplus.radio.global_regionlock.enabled=false/g" ${i}
    sed -i "s/persist.sys.radio.global_regionlock.allcheck=.*/persist.sys.radio.global_regionlock.allcheck=false/g" ${i}
    sed -i "s/ro.oplus.radio.checkservice=.*/ro.oplus.radio.checkservice=false/g" ${i}
    if [[ $portIsColorOSGlobal == true ]];then
        sed -i 's/=OnePlus[[:space:]]*$/=OPPO/' ${i}
    fi

done

sed -i "s/ro.vendor.oplus.market.name=.*/ro.vendor.oplus.market.name=${base_market_name}/g" build/portrom/images/my_product/etc/bruce/build.prop
sed -i "s/ro.vendor.oplus.market.enname=.*/ro.vendor.oplus.market.enname=${base_market_enname}/g" build/portrom/images/my_product/etc/bruce/build.prop

remove_prop_v2 "persist.oplus.software.audio.right_volume_key"
remove_prop_v2 "persist.oplus.software.alertslider.location"


sed -i -e '$a\'$'\n''persist.adb.notify=0' build/portrom/images/system/system/build.prop
sed -i -e '$a\'$'\n''persist.sys.usb.config=mtp,adb' build/portrom/images/system/system/build.prop
sed -i -e '$a\'$'\n''persist.sys.disable_rescue=true' build/portrom/images/system/system/build.prop
sed -i "s/persist.sys.force_sw_gles=1/persist.sys.force_sw_gles=0/g" build/portrom/images/system/system/build.prop
sed -i -e '$a\'$'\n''persist.sys.force_sw_gles=0' build/portrom/images/system/system/build.prop

base_rom_density=$(grep "ro.sf.lcd_density" --include="*.prop" -r build/baserom/images/my_product | head -n 1 | cut -d "=" -f2)
[ -z ${base_rom_density} ] && base_rom_density=480

# if grep -q "ro.sf.lcd_density" build/portrom/images/my_product/build.prop ;then
#         sed -i "s/ro.sf.lcd_density=.*/ro.sf.lcd_density=${base_rom_density}/g" build/portrom/images/my_product/build.prop
# else
#         echo "ro.sf.lcd_density=${base_rom_density}" >> build/portrom/images/my_product/build.prop
# fi

# brand require lowercase
base_vendor_brand_lower="$(_port::lower "${base_vendor_brand}")"
port_vendor_brand_lower="$(_port::lower "${port_vendor_brand}")"
if [[ ${base_vendor_brand_lower} != ${port_vendor_brand_lower} ]] && [[ $portIsColorOSGlobal == false ]] && [[ $port_android_version -lt 16 ]];then
    # Global ColorOS needs to be Oppo brand or stuck on 
    sed -i "s/ro.oplus.image.system_ext.brand=.*/ro.oplus.image.system_ext.brand=${base_vendor_brand_lower}/g" build/portrom/images/system_ext/etc/build.prop
fi

# fix bootloop
if [[ -f build/baserom/images/my_product/etc/extension/sys_game_manager_config.json ]];then
    cp -rf build/baserom/images/my_product/etc/extension/sys_game_manager_config.json build/portrom/images/my_product/etc/extension/
else
    rm -rf build/portrom/images/my_product/etc/extension/sys_game_manager_config.json
fi

if [[ ! -f build/baserom/images/my_product/etc/extension/sys_graphic_enhancement_config.json ]];then
    rm -rf build/portrom/images/my_product/etc/extension/sys_graphic_enhancement_config.json
else
    cp -rf build/baserom/images/my_product/etc/extension/sys_graphic_enhancement_config.json build/portrom/images/my_product/etc/extension/
fi

# Clean up donor-only game/GPU/VIP configs that crash SM8250 / GT Neo 3T
rm -rf build/portrom/images/my_product/etc/extension/sys_graphics_game_gpu_control_panel.json
rm -rf build/portrom/images/my_product/etc/extension/sys_gamespace_function.json
rm -rf build/portrom/images/my_product/etc/extension/sys_custom_osense_scene_event_config.xml
rm -rf build/portrom/images/my_product/etc/extension/sys_bench_control_list.xml
sed -i '/oplus.software.audio.super_volume_4x/d' build/portrom/images/my_product/etc/extension/com.oplus.oplus-feature-ext-bruce.xml 2>/dev/null
sed -i '/oplus.software.systemui.pin_task/d' build/portrom/images/my_product/etc/extension/com.oplus.oplus-feature-ext-bruce.xml 2>/dev/null

# Disable aggressive boot_monitor_service and phoenix rescue party that trigger automatic reboot/recovery
rm -rf build/portrom/images/system_ext/etc/init/init.boot_monitor_service.rc
rm -rf build/portrom/images/system_ext/bin/boot_monitor_service
sed -i 's|service rbr_rescue_party|# service rbr_rescue_party|g' build/portrom/images/system_ext/etc/init/init.oplus.rootdir.rc 2>/dev/null
sed -i 's|/system_ext/bin/phoenix_log_native_helper.sh|/system/bin/true|g' build/portrom/images/system_ext/etc/init/*.rc 2>/dev/null

# Neutralize crashing subsys_daemon (proprietary donor SIM-lock daemon that crash-loops every 2s on Realme)
cat << 'EOF_DISABLE_SUBSYS' > build/portrom/images/system_ext/etc/init/init.disable_subsys_daemon.rc
service qti-modem-daemon-0 /system/bin/true
    override
    class hal
    user root
    group system
    disabled

service qti-modem-daemon-1 /system/bin/true
    override
    class hal
    user root
    group system
    disabled
EOF_DISABLE_SUBSYS

# Directly stub the subsys_daemon binary in odm
cat << 'EOF_STUB_SUBSYS' > build/portrom/images/odm/bin/hw/subsys_daemon
#!/vendor/bin/sh
exit 0
EOF_STUB_SUBSYS
chmod 755 build/portrom/images/odm/bin/hw/subsys_daemon
sed -i 's/start qti-modem-daemon-0/# start qti-modem-daemon-0/g' build/portrom/images/odm/etc/init/subsys_daemon.rc 2>/dev/null
sed -i 's/start qti-modem-daemon-1/# start qti-modem-daemon-1/g' build/portrom/images/odm/etc/init/subsys_daemon.rc 2>/dev/null

# Prevent 1s blocking loop in subsystem-framework.jar when ISubsysRadio is disabled
if [[ -f build/portrom/images/system/system/framework/subsystem-framework.jar ]]; then
python3 - << 'EOF_SUBSYS_JAR'
import os, subprocess, zipfile, shutil, struct
jar_path = "build/portrom/images/system/system/framework/subsystem-framework.jar"
tmp_dir = "tmp/subsys_fw_patch"
shutil.rmtree(tmp_dir, ignore_errors=True)
os.makedirs(tmp_dir, exist_ok=True)
with zipfile.ZipFile(jar_path, "r") as zin:
    manifest_bytes = zin.read("META-INF/MANIFEST.MF")
    orig_dex = os.path.join(tmp_dir, "classes.dex")
    with open(orig_dex, "wb") as fd:
        fd.write(zin.read("classes.dex"))
smali_dir = os.path.join(tmp_dir, "smali")
subprocess.run(["java", "-jar", "bin/apktool/baksmali-3.0.5.jar", "d", "--di", "false", "-a", "33", orig_dex, "-o", smali_dir], check=True)
cmh = os.path.join(smali_dir, "com/oplus/internal/ClientMessengerHelper$1.smali")
if os.path.isfile(cmh):
    s = open(cmh, "r").read()
    old = "    iget-object v0, p0, Lcom/oplus/internal/ClientMessengerHelper$1;->val$serviceName:Ljava/lang/String;\n\n    invoke-static {v0}, Landroid/os/ServiceManager;->waitForService(Ljava/lang/String;)Landroid/os/IBinder;"
    new = "    iget-object v0, p0, Lcom/oplus/internal/ClientMessengerHelper$1;->val$serviceName:Ljava/lang/String;\n\n    invoke-static {v0}, Landroid/os/ServiceManager;->getService(Ljava/lang/String;)Landroid/os/IBinder;\n\n    move-result-object v0\n\n    if-nez v0, :cond_subsys_up\n\n    return-void\n\n    :cond_subsys_up"
    if old in s:
        open(cmh, "w").write(s.replace(old, new, 1))
        new_dex = os.path.join(tmp_dir, "classes_new.dex")
        subprocess.run(["java", "-jar", "bin/apktool/smali-3.0.5.jar", "a", "-a", "33", smali_dir, "-o", new_dex], check=True)
        dex_bytes = open(new_dex, "rb").read()
        tmp_jar = os.path.join(tmp_dir, "out.jar")
        with zipfile.ZipFile(tmp_jar, "w", compression=zipfile.ZIP_STORED) as zout:
            zout.writestr(zipfile.ZipInfo("META-INF/MANIFEST.MF", date_time=(2009, 1, 1, 0, 0, 0)), manifest_bytes)
            zout.writestr(zipfile.ZipInfo("classes.dex", date_time=(2009, 1, 1, 0, 0, 0)), dex_bytes)
        with zipfile.ZipFile(tmp_jar, "r") as zchk:
            info = zchk.getinfo("classes.dex")
            off = info.header_offset + 30 + len(info.filename.encode()) + len(info.extra)
            pad = (4 - (off % 4)) % 4
        if pad > 0:
            with zipfile.ZipFile(tmp_jar, "w", compression=zipfile.ZIP_STORED) as zout:
                zout.writestr(zipfile.ZipInfo("META-INF/MANIFEST.MF", date_time=(2009, 1, 1, 0, 0, 0)), manifest_bytes)
                zi = zipfile.ZipInfo("classes.dex", date_time=(2009, 1, 1, 0, 0, 0))
                zi.extra = b"\x00" * pad
                zout.writestr(zi, dex_bytes)
        shutil.copy2(tmp_jar, jar_path)
        print("[+] Patched subsystem-framework.jar (ISubsysRadio getService non-blocking)")
shutil.rmtree(tmp_dir, ignore_errors=True)
EOF_SUBSYS_JAR
fi

# Silence Debug/Verbose log spam and crash logs
for p in product/etc/build.prop system_ext/etc/build.prop my_product/build.prop; do
    if [[ -f "build/portrom/images/$p" ]] && ! grep -q "persist.log.tag" "build/portrom/images/$p"; then
        echo "persist.log.tag=I" >> "build/portrom/images/$p"
    fi
done

# Patch libgui.so Surface::disconnect: keep Surface::mGenerationNumber in sync with BQP so ACodec OMX setOutputSurface/attachBuffer works (Telegram/ExoPlayer video playback)
if [[ -f build/portrom/images/system/system/lib64/libgui.so ]]; then
python3 - << 'EOF_LIBGUI_GEN'
import struct
p = "build/portrom/images/system/system/lib64/libgui.so"
d = bytearray(open(p, "rb").read())
sig = struct.pack("<III", 0x3914627f, 0xb903fa7f, 0x390ff268)
rep = struct.pack("<III", 0x3914627f, 0xd503201f, 0x390ff268)
cnt = d.count(sig)
if cnt == 1:
    idx = d.index(sig)
    d[idx:idx+12] = rep
    open(p, "wb").write(d)
    print(f"[+] Patched libgui.so @ 0x{idx+4:x}: keep Surface::mGenerationNumber across disconnect")
elif d.count(rep) == 1:
    print("[*] libgui.so already patched")
else:
    print(f"[!] libgui.so signature count={cnt}, skipping")
EOF_LIBGUI_GEN
fi

# Prevent 1s infinite waitForService ctl.interface_start loop for missing AIDL QSPM HAL on SM8250 (use HIDL fallback)
sed -i 's/^ro.vendor.qspm.enable=true/ro.vendor.qspm.enable=false/' build/portrom/images/vendor/build.prop 2>/dev/null || true
if [[ -f build/portrom/images/vendor/etc/init/vendor.qti.qspmhal@1.0-service.rc ]] && ! grep -q "disabled" build/portrom/images/vendor/etc/init/vendor.qti.qspmhal@1.0-service.rc; then
    sed -i '/group system/a \    disabled' build/portrom/images/vendor/etc/init/vendor.qti.qspmhal@1.0-service.rc
fi
python3 - << 'EOF_QSPM_PATCH'
import os, struct
patches = [
    ("build/portrom/images/system_ext/lib64/libtrigger-handler.so", [
        (0x488c, 0xd503233f, 0x2a1f03e0),
        (0x4890, 0xd10243ff, 0xd65f03c0),
        (0x4b0c, 0x94000a2b, 0xaa1f03e0),
        (0x4fc8, 0x940008fc, 0xaa1f03e0),
    ]),
    ("build/portrom/images/system_ext/lib64/libupdateprof.qti.so", [
        (0x48f0, 0x94000f16, 0xaa1f03e0),
        (0x4f90, 0x94000d6e, 0xaa1f03e0),
    ]),
]
for path, edits in patches:
    if not os.path.isfile(path): continue
    buf = bytearray(open(path, "rb").read())
    changed = False
    for off, exp, repl in edits:
        if off + 4 <= len(buf) and struct.unpack("<I", buf[off:off+4])[0] == exp:
            struct.pack_into("<I", buf, off, repl)
            changed = True
    if changed:
        open(path, "wb").write(buf)
        print(f"[+] Patched QSPM waitForService in {os.path.basename(path)}")
EOF_QSPM_PATCH

# SELinux AVC Denial Fixes
sc_file="build/portrom/images/system_ext/etc/selinux/system_ext_service_contexts"
if [[ -f "$sc_file" ]]; then
    grep -q "vendor.qti.qspmhal.IQspmhal/default" "$sc_file" || echo "vendor.qti.qspmhal.IQspmhal/default                                   u:object_r:vendor_qspmsvc_service:s0" >> "$sc_file"
    grep -q "vendor.oplus.hardware.displaypanelfeature.IDisplayPanelFeature/default" "$sc_file" || echo "vendor.oplus.hardware.displaypanelfeature.IDisplayPanelFeature/default u:object_r:oplus_hal_displaypanel_aidl_service:s0" >> "$sc_file"
    grep -q "vendor.qti.hardware.perf2.IPerf/default" "$sc_file" || echo "vendor.qti.hardware.perf2.IPerf/default                                       u:object_r:vendor_hal_perf2_aidl_service:s0" >> "$sc_file"
    grep -q "vendor.qti.hardware.display.config.IDisplayConfig/default" "$sc_file" || echo "vendor.qti.hardware.display.config.IDisplayConfig/default                      u:object_r:vendor_hal_display_config_aidl_service:s0" >> "$sc_file"
fi
for cil_file in build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy.cil build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy_debug.cil build/portrom/images/vendor/etc/selinux/vendor_sepolicy.cil; do
    if [[ -f "$cil_file" ]] && ! grep -q "hal_urcc_default" "$cil_file"; then
        cat << 'EOF_SELINUX_RULES' >> "$cil_file"
(allow vendor_hal_perf_default system_server (dir (search)))
(allow hal_urcc_default hal_urcc_default (capability (sys_ptrace)))
(allow platform_app vendor_display_prop (file (read getattr map open)))
(allow mediaserver vendor_display_prop (file (read getattr map open)))
(allow mediaserver vendor_default_prop (file (read getattr map open)))
(allow system_suspend sysfs (file (read getattr open)))
(allow oplus_wifi_aidl_service oplus_rf_proc (file (read getattr open)))
EOF_SELINUX_RULES
    fi
done
for cil_file in build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy.cil build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy_debug.cil; do
    if [[ -f "$cil_file" ]] && ! grep -q "oplus_hal_displaypanel_aidl_service" "$cil_file"; then
        cat << 'EOF_SELINUX_EXTRA' >> "$cil_file"
(type oplus_hal_displaypanel_aidl_service)
(roletype object_r oplus_hal_displaypanel_aidl_service)
(typeattributeset service_manager_type (oplus_hal_displaypanel_aidl_service))
(allow system_server oplus_hal_displaypanel_aidl_service (service_manager (find)))
(allow platform_app oplus_hal_displaypanel_aidl_service (service_manager (find)))
(allow surfaceflinger oplus_scheduler_sched_assist_proc (file (ioctl read write getattr lock append map open watch watch_reads)))
(allow surfaceflinger oplus_hal_displaypanel_aidl_service (service_manager (find)))
(allow appdomain oplus_scheduler_sched_assist_proc (dir (search getattr open read)))
(allow appdomain oplus_scheduler_sched_assist_proc (file (ioctl read write getattr lock append map open watch watch_reads)))
(allow appdomain proc_frame_boost_sys_ctrl (file (read write getattr open)))
(allow appdomain oplus_binder_proc (dir (search getattr open read)))
(allow appdomain vendor_system_prop (file (read getattr map open)))
(allow system_server vendor_default_prop (file (read getattr map open)))
(allow appdomain oplus_binder_proc (file (ioctl read write getattr lock append map open watch watch_reads)))
(allow appdomain oplus_imflag_app_proc (file (ioctl read write getattr lock append map open watch watch_reads)))
(allow audioserver mediaserver (file (read getattr open)))
(allow vendor_hal_perf_default system_server (file (read getattr open)))
(allow untrusted_app_all vendor_display_prop (file (read getattr map open)))
(allow priv_app vendor_display_prop (file (read getattr map open)))
(allow priv_app_36 vendor_display_prop (file (read getattr map open)))
(type vendor_hal_perf2_aidl_service)
(roletype object_r vendor_hal_perf2_aidl_service)
(typeattributeset service_manager_type (vendor_hal_perf2_aidl_service))
(allow lmkd vendor_hal_perf2_aidl_service (service_manager (find)))
(type vendor_hal_display_config_aidl_service)
(roletype object_r vendor_hal_display_config_aidl_service)
(typeattributeset service_manager_type (vendor_hal_display_config_aidl_service))
(allow surfaceflinger vendor_hal_display_config_aidl_service (service_manager (find)))
(allow surfaceflinger oplus_scheduler_sched_assist_proc (dir (search getattr open read)))
(allow criticallog hal_project_oplus_aidl (binder (call transfer)))
(allow occe_create graphics_config_prop (file (read getattr map open)))
(allow priv_app_36 hal_urcc_service (service_manager (find)))
; --- Auto-minimized denial rules (secilc verified) ---
(allow init_30_0 tmpfs_30_0 (file (write)))
(allow ueventd_30_0 vendor_firmware_data_file (dir (getattr search)))
(allow ueventd_30_0 wifi_data_file_30_0 (dir (getattr search)))
(allow hal_sensors_default vendor_diag_device (chr_file (open)))
(allow kernel_30_0 vendor_debugfs_ipc (dir (getattr search)))
(allow vendor_hal_perf_default system_server_30_0 (file (getattr open read)))
(allow vendor_sensors_qti vendor_diag_device (chr_file (read write)))
(allow vendor_qti_init_shell configfs_30_0 (dir (write)))
(allow system_server_30_0 sysfs_30_0 (file (getattr open read)))
(allow untrusted_app_30_0 vendor_display_prop (file (getattr open read)))
(allow priv_app_30_0 vendor_file_30_0 (file (getattr open read)))
(allow debuglog_30_0 system_data_file_30_0 (file (create setattr)))
(allow system_server_30_0 vendor_system_prop (file (getattr open read)))
(allow untrusted_app_30_0 gboard_prop (file (getattr open read)))
(allow vendor_init_30_0 default_prop_30_0 (property_service (set)))
(allow system_server_30_0 gboard_prop (file (map)))
(allow system_server_30_0 wifi_hal_prop (file (getattr open read)))
(allow installd_30_0 apex_art_data_file (dir (getattr search)))
(allow boringssl_self_test tmpfs_30_0 (chr_file (write)))
(allow surfaceflinger_30_0 oplus_scheduler_sched_assist_proc (dir (getattr search)))
(allow bootanim_30_0 oplus_scheduler_sched_assist_proc (dir (getattr search)))
(allow criticallog_30_0 hal_project_oplus_aidl (binder (call)))
(allow occe_create graphics_config_prop_30_0 (file (getattr open read)))
(allow audioserver_30_0 vendor_default_prop_30_0 (file (getattr open read)))
(allow rild system_data_root_file_30_0 (dir (create)))
(allow kernel_30_0 vendor_debugfs_wlan (dir (getattr search)))
(allow platform_app_30_0 cgroup_v2 (dir (getattr search)))
(allow platform_app_30_0 cgroup_30_0 (dir (getattr search)))
(allow priv_app_30_0 proc_frame_boost_ctrl (file (getattr open read write)))
(allow priv_app_30_0 vendor_display_prop (file (getattr open read)))
(allow untrusted_app_30_0 mnt_sdcard_file_30_0 (lnk_file (read)))
(allow generate_runtime_prop cache_file_30_0 (lnk_file (read)))
(allow hal_camera_default last_boot_reason_prop_30_0 (file (getattr open read)))
(allow vendor_hal_imsrtp vendor_diag_device (chr_file (read write)))
(allow vendor_netmgrd vendor_diag_device (chr_file (read write)))
(allow cameraserver_30_0 vendor_default_prop_30_0 (file (getattr open read)))
(allow zygote_30_0 vendor_default_prop_30_0 (file (getattr open read)))
(allow bluetooth_30_0 hal_charger_service (service_manager (find)))
(allow hal_oplus_performance_aidl proc_30_0 (file (getattr open read write)))
(allow fsck_30_0 sysfs_30_0 (file (getattr)))
(allow vold_30_0 vendor_lii_file (dir (getattr search)))
(allow vendor_init_30_0 debugkit_data_file (dir (getattr)))
(allow vendor_init_30_0 tmpfs_30_0 (file (getattr)))
(allow vendor_install_recovery oppo_reserve_file (file (setattr)))
(allow init_30_0 sysfs_30_0 (file (write)))
(allow self_init system_file_30_0 (file (getattr open read)))
(allow bootanim_30_0 vendor_display_prop (file (getattr open read)))
(allow occe_create servicemanager_30_0 (binder (call)))
(allow vendor_qti_init_shell vendor_default_prop_30_0 (property_service (set)))
(allow system_server_30_0 oplus_scheduler_sched_assist_proc (file (ioctl)))
(allow rild cache_file_30_0 (dir (create)))
(allow criticallog_30_0 mnt_vendor_file_30_0 (dir (getattr search)))
(allow system_server_30_0 vendor_wfd_sys_debug_prop (file (getattr open read)))
(allow system_server_30_0 vendor_wfd_sys_prop (file (getattr open read)))
(allow system_server_30_0 vendor_bluetooth_prop (file (getattr open read)))
(allow platform_app_30_0 bluetooth_lea_prop (file (getattr open read)))
(allow surfaceflinger_30_0 default_prop_30_0 (property_service (set)))
(allow vendor_qti_init_shell linkerconfig_file_30_0 (dir (getattr)))
(allow vendor_qti_init_shell mnt_user_file_30_0 (dir (getattr)))
(allow bluetooth_30_0 vendor_default_prop_30_0 (property_service (set)))
(allow bluetooth_30_0 ISubsysService (service_manager (find)))
(allow vendor_wcnss_service rootfs_30_0 (dir (open)))
(allow priv_app_30_0 proc_filesystems_30_0 (file (getattr open read)))
(allow untrusted_app_30_0 oppo_klogd_device_30_0 (dir (getattr search)))
(allow oplus_phonemanager_app proc_filesystems_30_0 (file (getattr open read)))
(allow untrusted_app_30_0 serialno_prop_30_0 (file (getattr open read)))
(allow audioserver_30_0 mediaserver_30_0 (file (getattr)))
(allow vendor_init_30_0 build_prop (property_service (set)))
(allow vendor_init_30_0 bluetooth_prop_30_0 (property_service (set)))
(allow vendor_init_30_0 device_30_0 (file (create)))
(allow ofm-service mnt_vendor_file_30_0 (dir (getattr search)))
(allow hal_bootctl_default gsi_metadata_file_30_0 (dir (getattr search)))
(allow vendor_init_30_0 update_engine_log_data_file_30_0 (dir (getattr)))
(allow init_30_0 vendor_sys_qti_display_exec (file (getattr)))
(allow vendor_hal_capabilityconfigstore_qti_default vendor_cap_configstore_dbg_prop (file (getattr open read)))
(allow hal_cryptoeng_oplus hal_cryptoeng_oplus (qipcrtr_socket (create)))
(allow self_init default_prop_30_0 (file (getattr open read)))
(allow vendor_init_30_0 vendor_logdump_partition (lnk_file (setattr)))
(allow hal_graphics_composer_default vendor_diag_device (chr_file (read write)))
(allow audioserver_30_0 proc_frame_boost_ctrl (file (getattr open read write)))
(allow audioserver_30_0 proc_frame_boost_sys_ctrl (file (getattr open read write)))
(allow audioserver_30_0 oplus_binder_proc (dir (getattr search)))
(allow vendor_init_30_0 oplus_multimedia_file_30_0 (dir (getattr search)))
(allow vendor_init_30_0 system_data_file_30_0 (dir (create)))
(allow vendor_init_30_0 proc_security_30_0 (file (write)))
(allow vendor_subsystem_ramdump vendor_subsystem_ramdump (netlink_kobject_uevent_socket (create)))
(allow bootanim_30_0 proc_frame_boost_ctrl (file (getattr open read write)))
(allow bootanim_30_0 proc_frame_boost_sys_ctrl (file (getattr open read write)))
(allow bootanim_30_0 oplus_binder_proc (dir (getattr search)))
(allow bootanim_30_0 game_service (service_manager (find)))
(allow bootanim_30_0 oplusoiface_service (service_manager (find)))
(allow hal_tetheroffload_default vendor_diag_device (chr_file (read write)))
(allow occe_create zygote_config_prop (file (getattr open read)))
(allow occe_create graphics_config_writable_prop (file (getattr open read)))
(allow hal_project_oplus_aidl oppo_log_sysfs (file (getattr open read)))
(allow debuglog_30_0 oppo_fingerprint_prop_30_0 (file (getattr open read)))
(allow debuglog_30_0 vendor_bluetooth_prop (file (getattr open read)))
(allow vendor_cnd vendor_diag_device (chr_file (read write)))
(allow vl53l1_daemon_main sysfs_30_0 (file (getattr open read)))
(allow vendor_qti vendor_diag_device (chr_file (read write)))
(allow vendor_adpl vendor_diag_device (chr_file (read write)))
(allow hal_face_oplus default_prop_30_0 (file (getattr open read)))
(allow oplus_dump_netcfg_30_0 netd_service_30_0 (service_manager (find)))
(allow hal_camera_default system_prop_30_0 (file (getattr open read)))
(allow hal_audio_default default_prop_30_0 (file (getattr open read)))
(allow zygote_30_0 oppo_fingerprint_prop_30_0 (file (getattr open read)))
(allow zygote_30_0 vendor_display_notch_prop_30_0 (file (getattr open read)))
(allow vendor_hal_rcsservice vendor_diag_device (chr_file (read write)))
(allow hal_face_oplus camera_config_prop (file (getattr open read)))
(allow system_server_30_0 system_data_root_file_30_0 (dir (write)))
(allow system_server_30_0 oplus_imflag_app_proc (file (write)))
(allow system_app_30_0 vendor_display_prop (file (getattr open read)))
(allow vendor_hal_gnss_qti vendor_pd_locater_dbg_prop (file (getattr open read)))
(allow network_stack_30_0 osense_service (service_manager (find)))
(allow mediaserver_30_0 proc_frame_boost_ctrl (file (getattr open read write)))
(allow mediaserver_30_0 proc_frame_boost_sys_ctrl (file (getattr open read write)))
(allow vendor_qtidataservices_app vendor_qtidataservices_app (anon_inode (create ioctl read write)))
(allow vendor_qtidataservices_app osense_service (service_manager (find)))
(allow wifi_debug_30_0 vendor_sysfs_ssr_toggle (file (write)))
(allow radio_30_0 bluetooth_prop_30_0 (file (getattr open read)))
(allow radio_30_0 proc_frame_boost_ctrl (file (getattr open read)))
(allow radio_30_0 log_tag_prop_30_0 (property_service (set)))
(allow platform_app_30_0 bluetooth_prop_30_0 (file (getattr open read)))
(allow system_server_30_0 log_tag_prop_30_0 (property_service (set)))
(allow installd_30_0 apex_info_file (file (getattr)))
(allow installd_30_0 tmpfs_30_0 (file (write)))
(allow horae_30_0 vendor_sysfs_usb_supply (lnk_file (read)))
(allow untrusted_app_30_0 hal_cryptoeng_service (service_manager (find)))
(allow vendor_qti_init_shell metadata_file_30_0 (dir (getattr)))
(allow system_app_30_0 incremental_prop_30_0 (file (getattr open read)))
(allow system_app_30_0 proc_filesystems_30_0 (file (getattr open read)))
(allow priv_app_30_0 bluetooth_prop_30_0 (file (getattr open read)))
(allow logd_30_0 bluetooth_prop_30_0 (file (getattr open read)))
(allow oplus_game_service_30_0 app_function_service (service_manager (find)))
(allow platform_app_30_0 mnt_user_file_30_0 (dir (setattr)))
(allow untrusted_app_30_0 bluetooth_prop_30_0 (file (getattr open read)))
(allow gmscore_app_30_0 bluetooth_prop_30_0 (file (getattr open read)))
(allow platform_app_30_0 incremental_prop_30_0 (file (getattr open read)))
(allow platform_app_30_0 proc_filesystems_30_0 (file (getattr open read)))
(allow rkpdapp osense_service (service_manager (find)))
(allow untrusted_app_30_0 cgroup_30_0 (dir (getattr search)))
(allow oplus_backuprestore_app_30_0 proc_frame_boost_ctrl (file (getattr open read write)))
(allow vold_30_0 proc_devinfo_file (dir (getattr search)))
(allow priv_app_30_0 property_socket_30_0 (sock_file (write)))
(allow untrusted_app_30_0 opluscustomize_service (service_manager (find)))
; --- Round 2 denial cleanup (secilc verified) ---
(allow priv_app_36 vendor_display_prop (file (getattr map open read)))
(allow vendor_sensors_qti vendor_diag_device (chr_file (getattr open read write)))
(allow untrusted_app_30_0 gboard_prop (file (getattr map open read)))
(allow vendor_qti_init_shell configfs_30_0 (dir (add_name getattr)))
(allow untrusted_app_30_0 vendor_display_prop (file (getattr map open read)))
(allow hal_camera_default default_prop_30_0 (file (getattr map open read)))
(allow priv_app_30_0 vendor_display_prop (file (getattr map open read)))
(allow priv_app_36 vendor_camera_update_data_file_30_0 (dir (getattr search)))
(allow untrusted_app_34 vendor_display_prop (file (getattr map open read)))
(allow vendor_init_30_0 vendor_ims_prop (property_service (set)))
(allow system_server_30_0 vendor_system_prop (file (getattr map open read)))
(allow priv_app_36 proc_frame_boost_ctrl (file (getattr map open read write)))
(allow opluscamera_app_30_0 vendor_display_prop (file (getattr map open read)))
(allow opluscamera_app_30_0 hal_urcc_service (service_manager (find)))
(allow audioserver_30_0 vendor_default_prop_30_0 (file (getattr map open read)))
(allow system_server_30_0 wifi_hal_prop (file (getattr map open read)))
(allow oplus_backuprestore_app_30_0 proc_frame_boost_ctrl (file (ioctl)))
(allow hal_camera_default last_boot_reason_prop_30_0 (file (getattr map open read)))
(allow occe_create graphics_config_prop_30_0 (file (getattr map open read)))
(allow rild system_data_file_30_0 (dir (getattr write)))
(allow radio_30_0 proc_frame_boost_ctrl (file (ioctl)))
(allow untrusted_app_34 opluscustomize_service (service_manager (find)))
(allow priv_app_36 cgroup_v2 (dir (getattr search)))
(allow priv_app_36 cgroup_30_0 (dir (getattr search)))
(allow opluscamera_app_30_0 adsprpcd_file (dir (read)))
(allow vendor_hal_imsrtp vendor_diag_device (chr_file (getattr open read write)))
(allow vendor_netmgrd vendor_diag_device (chr_file (getattr open read write)))
(allow cameraserver_30_0 vendor_default_prop_30_0 (file (getattr map open read)))
(allow bootanim_30_0 oplus_scheduler_sched_assist_proc (file (getattr map open read write)))
(allow zygote_30_0 vendor_default_prop_30_0 (file (getattr map open read)))
(allow untrusted_app_30_0 cgroup_30_0 (file (getattr map open read)))
(allow priv_app_36 property_socket_30_0 (sock_file (write)))
(allow opluscamera_app_30_0 oplusoiface_service (service_manager (find)))
(allow fsck_30_0 sysfs_30_0 (file (getattr map open read)))
(allow vendor_init_30_0 debugkit_data_file (dir (read)))
(allow init_30_0 sysfs_30_0 (file (getattr map open read)))
(allow hal_camera_default system_prop_30_0 (file (getattr map open read)))
(allow vendor_subsystem_ramdump vendor_subsystem_ramdump (netlink_kobject_uevent_socket (bind setopt)))
(allow bootanim_30_0 vendor_display_prop (file (getattr map open read)))
(allow system_server_30_0 vendor_wfd_sys_debug_prop (file (getattr map open read)))
(allow system_server_30_0 vendor_wfd_sys_prop (file (getattr map open read)))
(allow system_server_30_0 vendor_bluetooth_prop (file (getattr map open read)))
(allow platform_app_30_0 bluetooth_prop_30_0 (file (getattr map open read)))
(allow platform_app_30_0 bluetooth_lea_prop (file (getattr map open read)))
(allow platform_app_30_0 incremental_prop_30_0 (file (getattr map open read)))
(allow gmscore_app_30_0 bluetooth_prop_30_0 (file (getattr map open read)))
(allow untrusted_app_34 oppo_klogd_device_30_0 (dir (getattr search)))
(allow untrusted_app_30_0 bluetooth_prop_30_0 (file (getattr map open read)))
(allow untrusted_app_34 serialno_prop_30_0 (file (getattr map open read)))
(allow isolated_app_30_0 incremental_prop_30_0 (file (getattr map open read)))
(allow isolated_app_30_0 proc_filesystems_30_0 (file (getattr map open read)))
(allow cameraserver_30_0 vendor_perf_service (service_manager (find)))
(allow lmkd_30_0 vendor_default_prop_30_0 (file (getattr map open read)))
(allow vendor_init_30_0 device_30_0 (file (write)))
(allow vendor_init_30_0 update_engine_log_data_file_30_0 (dir (read)))
(allow init_30_0 vendor_sys_qti_display_exec (file (execute)))
(allow vendor_hal_capabilityconfigstore_qti_default vendor_cap_configstore_dbg_prop (file (getattr map open read)))
(allow self_init default_prop_30_0 (file (getattr map open read)))
(allow hal_graphics_composer_default vendor_diag_device (chr_file (getattr open read write)))
(allow audioserver_30_0 oplus_binder_proc (file (getattr map open read write)))
(allow vendor_init_30_0 system_data_file_30_0 (dir (setattr)))
(allow occe_create zygote_config_prop (file (getattr map open read)))
(allow occe_create graphics_config_writable_prop (file (getattr map open read)))
(allow vendor_cnd vendor_diag_device (chr_file (getattr open read write)))
(allow debuglog_30_0 oppo_fingerprint_prop_30_0 (file (getattr map open read)))
(allow debuglog_30_0 vendor_bluetooth_prop (file (getattr map open read)))
(allow occe_create game_service (service_manager (find)))
(allow hal_tetheroffload_default vendor_diag_device (chr_file (getattr open read write)))
(allow vendor_qti vendor_diag_device (chr_file (getattr open read write)))
(allow vendor_adpl vendor_diag_device (chr_file (getattr open read write)))
(allow hal_face_oplus default_prop_30_0 (file (getattr map open read)))
(allow oplus_dump_netcfg_30_0 netd_30_0 (binder (call)))
(allow bootanim_30_0 oplus_binder_proc (file (getattr map open read write)))
(allow zygote_30_0 oppo_fingerprint_prop_30_0 (file (getattr map open read)))
(allow zygote_30_0 vendor_display_notch_prop_30_0 (file (getattr map open read)))
(allow hal_audio_default default_prop_30_0 (file (getattr map open read)))
(allow vendor_hal_rcsservice vendor_diag_device (chr_file (getattr open read write)))
(allow hal_face_oplus camera_config_prop (file (getattr map open read)))
(allow system_server_30_0 system_data_root_file_30_0 (dir (add_name getattr)))
(allow system_server_30_0 oplus_imflag_app_proc (file (getattr map open read)))
(allow system_app_30_0 vendor_display_prop (file (getattr map open read)))
(allow vendor_hal_gnss_qti vendor_pd_locater_dbg_prop (file (getattr map open read)))
(allow wifi_debug_30_0 vendor_sysfs_ssr_toggle (file (getattr map open read)))
(allow radio_30_0 bluetooth_prop_30_0 (file (getattr map open read)))
(allow installd_30_0 apex_info_file (file (getattr map open read)))
(allow vendor_qti_init_shell shell_data_file_30_0 (dir (getattr)))
(allow vendor_qti_init_shell vm_data_file (dir (getattr)))
(allow vendor_qti_init_shell firmware_file (filesystem (getattr)))
(allow vendor_qti_init_shell bt_firmware_file (filesystem (getattr)))
(allow vendor_qti_init_shell oppo_reserve_file (dir (getattr search)))
(allow hal_urcc_default prefer_silver_enabled (file (getattr map open read)))
(allow hal_urcc_default oplus_sched_assist_proc (file (getattr map open read)))
(allow hal_urcc_default vendor_latency_device (chr_file (getattr open read write)))
(allow hal_urcc_default default_prop_30_0 (file (getattr map open read)))
(allow installd_30_0 tmpfs_30_0 (file (getattr map open read)))
(allow untrusted_app_30_0 hal_cryptoeng_oplus (binder (call)))
(allow priv_app_30_0 bluetooth_prop_30_0 (file (getattr map open read)))
(allow platform_app_36 mnt_user_file_30_0 (dir (setattr)))
(allow untrusted_app_34 bluetooth_prop_30_0 (file (getattr map open read)))
(allow oplus_game_service_30_0 virtual_device_native_service (service_manager (find)))
(allow vold_30_0 proc_devinfo_file (file (getattr map open read)))
(allow untrusted_app_30_0 serialno_prop_30_0 (file (getattr map open read)))
(allow priv_app_36 proc_filesystems_30_0 (file (getattr map open read)))
(allow opluscamera_app_30_0 proc_frame_boost_ctrl (file (getattr map open read write)))
(allow cameraserver_30_0 vendor_display_prop (file (getattr map open read)))
(allow opluscamera_app_30_0 adsprpcd_file (file (getattr map open read)))
(allow webview_zygote_30_0 zygote_tmpfs_30_0 (file (getattr map open read)))
(allow oplus_assistantscreen_app_30_0 incremental_prop_30_0 (file (getattr map open read)))
(allow oplus_assistantscreen_app_30_0 proc_filesystems_30_0 (file (getattr map open read)))
; --- Zero-denial pass (secilc verified) ---
(allow priv_app_36 proc_frame_boost_ctrl (file (ioctl)))
(allow system_server_30_0 default_android_service_30_0 (service_manager (find)))
(allow lmkd_30_0 default_android_service_30_0 (service_manager (find)))
(allow debuglog_30_0 debuglog_30_0 (capability (dac_override)))
(allow untrusted_app_34 cgroup_30_0 (dir (getattr search)))
(allow platform_app_30_0 default_android_service_30_0 (service_manager (find)))
(allow platform_app_30_0 sysfs_net_30_0 (dir (getattr search)))
(allow init_30_0 system_file_30_0 (file (execute_no_trans)))
(allow vendor_qti_init_shell mirror_data_file_30_0 (dir (getattr search)))
(allow isolated_app_30_0 app_data_file_30_0 (file (setattr)))
(allow fsck_30_0 fsck_30_0 (capability (kill)))
(allow vendor_qti_init_shell configfs_30_0 (dir (create)))
(allow vendor_qti_init_shell configfs_30_0 (lnk_file (create)))
(allow surfaceflinger_30_0 default_android_service_30_0 (service_manager (find)))
(allow vendor_init_30_0 default_prop_30_0 (file (getattr map open read)))
(allow vendor_init_30_0 debugkit_data_file (dir (open relabelfrom)))
(allow vendor_sensors_qti vendor_diag_device (chr_file (ioctl)))
(allow rild system_data_file_30_0 (dir (add_name getattr search)))
(allow untrusted_app_34 cgroup_v2 (dir (getattr search)))
(allow untrusted_app_30_0 system_lib_file_30_0 (file (execmod)))
(allow hal_urcc_default priv_app_30_0 (file (getattr map open read)))
(allow cameraserver_30_0 oplus_scheduler_sched_assist_proc (dir (getattr search)))
(allow hal_camera_default radio_prop_30_0 (file (getattr map open read)))
(allow priv_app_36 hal_urcc_default (binder (call)))
(allow vendor_qti_init_shell configfs_30_0 (file (create)))
(allow untrusted_app_34 proc_30_0 (file (getattr map open read)))
(allow crash_dump_30_0 init_30_0 (process (ptrace)))
(allow fsck_30_0 vendor_efs_boot_dev (blk_file (read write)))
(allow fsck_30_0 block_device_30_0 (blk_file (read write)))
(allow vdc_30_0 vdc_30_0 (capability (kill)))
(allow vold_prepare_subdirs_30_0 vold_prepare_subdirs_30_0 (capability (fsetid)))
(allow vendor_init_30_0 tmpfs_30_0 (file (relabelfrom)))
(allow vendor_qtelephony_30_0 default_android_service_30_0 (service_manager (find)))
(allow platform_app_36 proc_frame_boost_ctrl (file (getattr map open read write)))
(allow priv_app_36 init_30_0 (unix_stream_socket (connectto)))
(allow vendor_init_30_0 persist_debug_prop_30_0 (file (getattr map open read)))
(allow init_30_0 tmpfs_30_0 (file (relabelfrom)))
(allow vendor_init_30_0 update_engine_log_data_file_30_0 (dir (open)))
(allow init_30_0 vendor_sys_qti_display_exec (file (getattr map open read)))
(allow hal_graphics_composer_default vendor_diag_device (chr_file (ioctl)))
(allow netd_30_0 oplus_dump_netcfg_30_0 (fifo_file (write)))
(allow system_server_30_0 system_data_root_file_30_0 (file (create)))
(allow su_30_0 shell_exec_30_0 (file (entrypoint)))
(allow installd_30_0 statsdw_socket_30_0 (sock_file (write)))
(allow system_app_30_0 incremental_prop_30_0 (file (getattr map open read)))
(allow untrusted_app_34 proc_tty_drivers_30_0 (file (getattr map open read)))
(allow untrusted_app_34 qemu_hw_prop (file (getattr map open read)))
(allow untrusted_app_34 qemu_sf_lcd_density_prop (file (getattr map open read)))
(allow vendor_perfservice_30_0 default_android_service_30_0 (service_manager (find)))
(allow untrusted_app_34 selinuxfs_30_0 (file (getattr map open read)))
(allow logd_30_0 bluetooth_prop_30_0 (file (getattr map open read)))
(allow untrusted_app_34 proc_pid_max_30_0 (file (getattr map open read)))
(allow cameraserver_30_0 proc_frame_boost_ctrl (file (getattr map open read write)))
(allow cameraserver_30_0 proc_frame_boost_sys_ctrl (file (getattr map open read write)))
(allow vendor_hal_neuralnetworks_default default_prop_30_0 (file (getattr map open read)))
(allow untrusted_app_34 vendor_sysfs_kgsl (file (getattr map open read)))
; --- Zero-denial pass (secilc verified) ---
(allow vendor_qti_init_shell system_userdir_file (dir (getattr)))
(allow crash_dump_30_0 selinuxfs_30_0 (file (getattr map open read)))
(allow system_app_30_0 configfs_30_0 (dir (getattr search)))
(allow platform_app_30_0 sysfs_net_30_0 (file (getattr map open read)))
(allow rild system_data_file_30_0 (file (create)))
(allow init_30_0 su_30_0 (process (noatsecure rlimitinh siginh)))
(allow prng_seeder tmpfs_30_0 (chr_file (getattr open read write)))
(allow vendor_boringssl_self_test tmpfs_30_0 (chr_file (getattr open read write)))
(allow fsck_30_0 vendor_efs_boot_dev (blk_file (open)))
(allow fsck_30_0 block_device_30_0 (blk_file (open)))
(allow system_server_30_0 system_data_root_file_30_0 (file (getattr map open read write)))
(allow init_30_0 init_30_0 (perf_event (open)))
(allow linkerconfig linkerconfig (capability (kill)))
(allow init_30_0 debugfs_tracing_debug_30_0 (dir (mounton)))
(allow init_30_0 vendor_sys_qti_display_30_0 (process (transition)))
(allow su_30_0 debugkit_data_file (dir (getattr search)))
(allow vold_prepare_subdirs_30_0 checkin_data_file (dir (relabelfrom)))
(allow installd_30_0 tmpfs_30_0 (file (execute)))
(allow vendor_qti_init_shell proc_page_cluster_30_0 (file (write)))
(allow vendor_qti_init_shell proc_watermark_boost_factor (file (write)))
(allow installd_30_0 oplus_dex_prop (file (getattr map open read)))
(allow mediaserver_30_0 default_android_service_30_0 (service_manager (find)))
; --- Zero-denial pass (secilc verified) ---
(allow fsck_30_0 block_device_30_0 (blk_file (ioctl)))
(allow installd_30_0 build_attestation_prop (file (getattr map open read)))
(allow rild system_data_file_30_0 (file (getattr map open read write)))
(allow vendor_qti_init_shell debugkit_data_file (dir (getattr search)))
(allow nandswap mnt_vendor_file_30_0 (dir (getattr search)))
(allow vendor_qti_init_shell system_data_file_30_0 (dir (getattr)))
(allow init_30_0 init_30_0 (perf_event (cpu)))
(allow mdm_feature vendor_default_prop_30_0 (property_service (set)))
(allow init_30_0 oplus_charger_cycle_proc (file (setattr)))
(allow fsck_30_0 vendor_efs_boot_dev (blk_file (map)))
(allow vendor_sys_qti_display_30_0 vendor_sys_qti_display_exec (file (entrypoint)))
(allow su_30_0 debugkit_data_file (dir (getattr search write)))
(allow vendor_qti_init_shell proc_page_cluster_30_0 (file (getattr map open read)))
(allow vendor_qti_init_shell proc_watermark_boost_factor (file (getattr map open read)))
(allow vendor_qti_init_shell user_profile_root_file (dir (getattr)))
(allow vendor_qti_init_shell user_profile_data_file_30_0 (dir (getattr)))
(allow system_app_30_0 vendor_engineer_prop (file (getattr map open read)))
(allow nandswap metadata_file_30_0 (dir (getattr)))
(allow hal_cryptoeng_oplus untrusted_app_30_0 (dir (getattr search)))
; --- Zero-denial pass (secilc verified) ---
(allow vendor_qti_init_shell oppo_reserve_media_log (dir (getattr)))
(allow vendor_qti_init_shell oppo_reserve_media_file (dir (getattr search)))
(allow init_30_0 vendor_sys_qti_display_30_0 (process (noatsecure rlimitinh siginh)))
(allow init_30_0 init_30_0 (perf_event (write)))
(allow vendor_sys_qti_display_30_0 vendor_sys_qti_display_exec (file (getattr map open read)))
(allow su_30_0 debugkit_data_file (dir (add_name getattr search)))
; --- Zero-denial pass (secilc verified) ---
(allow priv_app_36 proc_frame_boost_ctrl (file (getattr ioctl map open read)))
(allow platform_app_36 proc_frame_boost_ctrl (file (getattr ioctl map open read)))
(allow radio_30_0 proc_frame_boost_ctrl (file (getattr ioctl map open read)))
(allow vendor_qti_init_shell oppo_reserve_media_log (dir (getattr search)))
(allow occe_create graphics_config_prop_30_0 (file (getattr ioctl map open read)))
(allow mediaserver_30_0 vendor_perf_service (service_manager (find)))
(allow installd_30_0 vendor_default_prop_30_0 (file (getattr ioctl map open read)))
(allow hal_cryptoeng_oplus untrusted_app_30_0 (file (getattr ioctl map open read)))
(allow device_as_webcam osense_service (service_manager (find)))
(allow untrusted_app_34 block_device_30_0 (dir (getattr search)))
(allow system_server_30_0 oplus_scheduler_sched_assist_proc (file (getattr ioctl map open read)))
(allow installd_30_0 system_oplus_tango_prop (file (getattr ioctl map open read)))
(allow init_30_0 servicemanager_30_0 (binder (call)))
(allow mediaserver_30_0 game_service (service_manager (find)))
(allow mediaserver_30_0 vendor_hal_qspmhal_hwservice (hwservice_manager (find)))
(allow hal_wifi_default vendor_tombstone_data_file (dir (getattr search)))
(allow adservices osense_service (service_manager (find)))
(allow platform_app_36 mnt_user_file_30_0 (dir (getattr search setattr)))
(allow su_30_0 debugkit_data_file (file (create)))
(allow installd_30_0 oplus_translator_prop (file (getattr ioctl map open read)))
(allow installd_30_0 statsd_30_0 (unix_dgram_socket (sendto)))
(allow installd_30_0 proc_devinfo_file (dir (getattr search)))
EOF_SELINUX_EXTRA
    fi
done

for cil_file in build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy.cil build/portrom/images/system_ext/etc/selinux/system_ext_sepolicy_debug.cil; do
    if [[ -f "$cil_file" ]] && ! grep -q "ROM-side allowx & logspam cleanup" "$cil_file"; then
        cat << 'EOF_SELINUX_ROM_LOGSPAM' >> "$cil_file"
; --- ROM-side allowx & logspam cleanup (secilc verified) ---
(allowx priv_app_36 proc_frame_boost_ctrl (ioctl file ((range 0xde01 0xde03))))
(allowx platform_app_36 proc_frame_boost_ctrl (ioctl file ((range 0xde01 0xde03))))
(allowx radio_30_0 proc_frame_boost_ctrl (ioctl file ((range 0xde01 0xde03))))
(allow omoji proc_frame_boost_ctrl (file (getattr ioctl map open read write)))
(allowx omoji proc_frame_boost_ctrl (ioctl file ((range 0xde01 0xde03))))
(allow gmscore_app proc_frame_boost_ctrl (file (getattr ioctl map open read write)))
(allowx gmscore_app proc_frame_boost_ctrl (ioctl file ((range 0xde01 0xde03))))
(allow nandswap self (capability (fsetid)))
(allow platform_app_36 cgroup (dir (search)))
(allow platform_app_36 cgroup_v2 (dir (search)))
(allow installd_30_0 proc_devinfo_file (file (getattr open read)))
(allow gmscore_app opluscustomize_service (service_manager (find)))
(allow init toolbox_exec (file (execute_no_trans)))
EOF_SELINUX_ROM_LOGSPAM
    fi
    if [[ -f "$cil_file" ]] && ! grep -q "Vendor-compat sys_ext logspam cleanup" "$cil_file"; then
        cat << 'EOF_SELINUX_SYSEXT_VENDOR_COMPAT' >> "$cil_file"
; --- Vendor-compat sys_ext logspam cleanup (secilc verified) ---
(allow system_server_30_0 vendor_hal_perf2_aidl_service (service_manager (find)))
(allow surfaceflinger_30_0 vendor_hal_perf2_aidl_service (service_manager (find)))
(allow mediaserver_30_0 vendor_hal_perf2_aidl_service (service_manager (find)))
(allow vendor_qti_init_shell media_userdir_file (dir (getattr)))
EOF_SELINUX_SYSEXT_VENDOR_COMPAT
    fi
    if [[ -f "$cil_file" ]] && ! grep -q "Runtime AVC & camera FrameBoost cleanup" "$cil_file"; then
        cat << 'EOF_SELINUX_RUNTIME_CAM_AVC' >> "$cil_file"
; --- Runtime AVC & camera FrameBoost cleanup (secilc verified) ---
(allow opluscamera_app proc_frame_boost_ctrl (file (getattr ioctl map open read write)))
(allowx opluscamera_app proc_frame_boost_ctrl (ioctl file ((range 0xde01 0xde03))))
(allow mediaserver_30_0 system_app_30_0 (dir (getattr search)))
(allow priv_app_36 qemu_hw_prop (file (getattr map open read)))
EOF_SELINUX_RUNTIME_CAM_AVC
    fi
done

for cil_file in build/portrom/images/vendor/etc/selinux/vendor_sepolicy.cil build/portrom/images/vendor/etc/selinux/vendor_sepolicy_debug.cil; do
    if [[ -f "$cil_file" ]] && ! grep -q "Vendor-side allowx & logspam cleanup" "$cil_file"; then
        cat << 'EOF_SELINUX_VENDOR_LOGSPAM' >> "$cil_file"
; --- Vendor-side allowx & logspam cleanup (secilc verified) ---
(allowx system_server_30_0 oplus_scheduler_sched_assist_proc (ioctl file ((range 0x2700 0x27ff))))
(typeattributeset mlstrustedsubject (vendor_qti_init_shell))
(allow vendor_init oplus_multimedia_file (dir (search)))
(allow platform_app_30_0 proc_touchpanel_file (dir (search)))
(allow vendor_timeservice_app vendor_timeservice_app (anon_inode (create)))
EOF_SELINUX_VENDOR_LOGSPAM
    fi
    if [[ -f "$cil_file" ]] && ! grep -q "Vendor runtime AVC cleanup" "$cil_file"; then
        cat << 'EOF_SELINUX_VENDOR_RUNTIME_AVC' >> "$cil_file"
; --- Vendor runtime AVC cleanup (secilc verified) ---
(allow hal_urcc_default priv_app_36 (dir (getattr search)))
(allow vendor_qti_init_shell mnt_pass_through_file (dir (getattr search)))
EOF_SELINUX_VENDOR_RUNTIME_AVC
    fi
done

# Shared helper: apply Touch, Input Resampling, IME 60Hz-block & Dolphin-disable props
_port::apply_touch_dolphin_props() {
    local prop_file="$1"
    [[ -f "$prop_file" ]] || return 0
    local kv k
    for kv in \
        "ro.input.resampling=false" \
        "sys.input.resample.latency=0" \
        "debug.sf.enable_gl_backpressure=0" \
        "ro.min_pointer_dur=8" \
        "debug.sf.skip_dolphin=true" \
        "debug.ime.lowerfps.allow=false" \
        "vendor.perf.dolphin.enable=false" \
        "vendor.perf.phr.enable=false" \
        "vendor.perf.gpu_jank_detect.enable=false" \
        "vendor.qape.enable.target_fps=false" \
        "debug.vendor.perf.smart_touch=false" \
        "debug.vendor.perf.smart_touch.move=false"
    do
        k="${kv%%=*}"
        sed -i "/^${k}=/d" "$prop_file"
        echo "$kv" >> "$prop_file"
    done
}

# Touch & Input Latency Optimizations + Disable Dolphin completely (my_manifest)
_port::apply_touch_dolphin_props "build/portrom/images/my_manifest/build.prop"

# Enable Gallery AI Editor via OnePlus RE879AL1 odm identity
if [[ -f build/portrom/images/odm/build.prop ]]; then
    python3 - << 'EOF_ODM_AI_EDITOR'
p = "build/portrom/images/odm/build.prop"
lines = open(p, encoding="utf-8").read().splitlines()
drop_keys = {"ro.product.brand.ui", "ro.vendor.oplus.market.name"}
set_kv = {
    "ro.product.manufacturer": "OnePlus",
    "ro.product.brand": "OnePlus",
    "ro.product.device": "RE879AL1",
    "ro.commonsoft.ota": "RE879AL1",
    "ro.product.authentication": "2021CP6116",
    "ro.rom.featrue": "allnet",
}
out, seen = [], set()
for l in lines:
    if "=" in l and not l.lstrip().startswith("#"):
        k = l.split("=", 1)[0].strip()
        if k in drop_keys:
            continue
        if k in set_kv:
            if k not in seen:
                out.append(f"{k}={set_kv[k]}")
                seen.add(k)
            continue
    out.append(l)
for k, v in set_kv.items():
    if k not in seen:
        out.append(f"{k}={v}")
open(p, "w", encoding="utf-8").write("\n".join(out) + "\n")
EOF_ODM_AI_EDITOR
fi

# Native Lock-Screen, Capsule & AOD Lyrics and SystemUI optimizations already handled in main build step

if [[ $(cat build/baserom/images/my_product/build.prop | grep "ro.oplus.audio.effect.type" | cut -d "=" -f 2) == "dolby" ]] ;then
blue "Fix Dolby + App Specific volume adjustment for SM8250/SM8350"
     #cp $source_dolby_lib build/portrom/images/system_ext/lib64/
     cp build/baserom/images/my_product/etc/permissions/oplus.product.features_dolby_stereo.xml build/portrom/images/my_product/etc/permissions/oplus.product.features_dolby_stereo.xml
     if [[ -f build/baserom/images/my_product/etc/com.dolby_v3_6.daxservice.xml ]]; then
         cp -rf build/baserom/images/my_product/etc/com.dolby_v3_6.daxservice.xml build/portrom/images/my_product/etc/
     fi
     if ensure_resource_available "devices/common/dolby_fix.zip"; then
         unzip -o devices/common/dolby_fix.zip -d build/portrom/images/ 
     fi
fi


# Fix wechat/whatsapp volume isue
cp -rf build/baserom/images/my_product/etc/audio*.xml build/portrom/images/my_product/etc/
cp -rf build/baserom/images/my_product/etc/default_volume_tables.xml build/portrom/images/my_product/etc/
if [[ -d build/baserom/images/my_product/etc/breenospeech2 ]];then
    cp -rf build/baserom/images/my_product/etc/breenospeech2/* build/portrom/images/my_product/etc/breenospeech2/
fi
rm -rf build/portrom/images/my_product/etc/fusionlight_profile/*
cp -rf build/baserom/images/my_product/etc/fusionlight_profile/*  build/portrom/images/my_product/etc/fusionlight_profile/
# Fix game audio issue on 15.0.2 (13t)



sed -i "/persist.vendor.display.pxlw.iris_feature=.*/d" build/portrom/images/my_product/etc/bruce/build.prop

# Apply automated my_product animation-stall and display fixes
if [[ -d "${work_dir}/build/portrom/images/my_product" ]]; then
    blue "Applying automated my_product animation, backlight, and overlay fixes..."
    python3 - "${work_dir}/build/portrom/images/my_product" << 'EOF_MYPRODUCT'
import os, sys, shutil

target_dir = sys.argv[1]
if os.path.exists(target_dir):
    clean_bench_xml = """<?xml version="1.0" encoding="utf-8"?>
<filter-conf>
    <version>20260706</version>
    <filter-name>sys_bench_control_list</filter-name>
</filter-conf>
"""
    for bp in [
        os.path.join(target_dir, "etc", "extension", "sys_bench_control_list.xml"),
        os.path.join(target_dir, "etc", "sys_bench_control_list.xml"),
    ]:
        if os.path.exists(os.path.dirname(bp)):
            with open(bp, "w", encoding="utf-8") as f:
                f.write(clean_bench_xml)

    bad_features = [
        "oplus.software.display.dcbacklight_support",
        "oplus.software.audio.audiox_support",
    ]
    permissions_dir = os.path.join(target_dir, "etc", "permissions")
    if os.path.exists(permissions_dir):
        for root, dirs, files in os.walk(permissions_dir):
            for file in files:
                if file.endswith(".xml"):
                    xml_path = os.path.join(root, file)
                    try:
                        with open(xml_path, "r", encoding="utf-8", errors="ignore") as f:
                            lines = f.readlines()
                        new_lines = [l for l in lines if not any(feat in l for feat in bad_features)]
                        if len(new_lines) != len(lines):
                            with open(xml_path, "w", encoding="utf-8") as f:
                                f.writelines(new_lines)
                    except Exception:
                        pass

    cust_dir = os.path.join(target_dir, "cust")
    if os.path.exists(cust_dir):
        for root, dirs, files in os.walk(cust_dir):
            for d in list(dirs):
                if d == "overlay":
                    try:
                        shutil.rmtree(os.path.join(root, d))
                        dirs.remove(d)
                    except Exception:
                        pass

    for prop_file in [
        os.path.join(target_dir, "build.prop"),
        os.path.join(target_dir, "etc", "bruce", "build.prop"),
    ]:
        if os.path.exists(prop_file):
            try:
                with open(prop_file, "r", encoding="utf-8", errors="ignore") as f:
                    lines = f.readlines()
                new_lines = [
                    l for l in lines 
                    if not any(k in l for k in [
                        "ro.lcd.backlight.samsung_tenbit", 
                        "persist.vendor.display.pxlw.iris_feature",
                    ])
                ]
                if len(new_lines) != len(lines):
                    with open(prop_file, "w", encoding="utf-8") as f:
                        f.writelines(new_lines)
            except Exception:
                pass

    if os.path.exists(cust_dir):
        in_dir = os.path.join(cust_dir, "IN")
        os.makedirs(in_dir, exist_ok=True)
        in_build_prop = os.path.join(in_dir, "build.prop")
        if not os.path.exists(in_build_prop):
            with open(in_build_prop, "w", encoding="utf-8") as f:
                f.write("persist.sys.oplus.bt.chre_ble_scan=true\npersist.sys.oplus.region=IN\n")

    for root, dirs, files in os.walk(target_dir):
        for f in files:
            if f.endswith(".xml") or f.endswith(".prop") or f.endswith(".txt"):
                path = os.path.join(root, f)
                try:
                    with open(path, "rb") as fp:
                        head = fp.read(3)
                    if head == b"\xef\xbb\xbf":
                        with open(path, "rb") as fp:
                            data = fp.read()
                        with open(path, "wb") as fp:
                            fp.write(data[3:])
                except Exception:
                    pass
    print("[+] my_product animation-stall and display fixes applied successfully!")
EOF_MYPRODUCT
fi

if grep -q "ro.build.version.oplusrom.display" build/portrom/images/my_manifest/build.prop;then
    sed -i '/^ro.build.version.oplusrom.display=/ s/$/ | Shivv/' build/portrom/images/my_manifest/build.prop
else
    sed -i '/^ro.build.version.oplusrom.display=/ s/$/ | Shivv/' build/portrom/images/my_product/etc/bruce/build.prop
fi

if [[ $portIsRealmeUI == true ]]; then
    case $port_android_version in
        16) rui_version=7.0;;
        15) rui_version=6.0;;
        14) rui_version=5.0;;
        *) rui_version="";;
    esac
    if [[ -n "${rui_version}" ]] && ! grep -qF "ro.build.version.realmeui=${rui_version}" \
        build/portrom/images/my_product/etc/bruce/build.prop 2>/dev/null; then
        echo "ro.build.version.realmeui=${rui_version}" >> build/portrom/images/my_product/etc/bruce/build.prop
    fi

fi

propfile="build/portrom/images/my_product/etc/bruce/build.prop"

# PropsHook now stores per-app rules in Settings.Global.  Predeclaring the old
# persist.oplus.* entries consumes the small Android property area and can
# prevent unrelated system_server properties from being created.  Remove only
# rules emitted by older builds; explicit user-managed properties are left
# untouched.
if [[ -f "${propfile}" ]]; then
    sed -i -E \
        -e '/^persist\.sys\.prophook\.com\.oplus\.(ai\.magicstudio|aiunit)=/d' \
        -e '/^persist\.oplus\.prophook\.com\.oplus\.(ai\.magicstudio|aiunit)=/d' \
        -e '/^persist\.sys\.prophook\.com\.coloros\.smartsidebar=/d' \
        -e '/^persist\.oplus\.prophook\.com\.coloros\.smartsidebar=/d' \
        "${propfile}"
fi

if [[ "${stock_is_tablet}" == false && "${port_is_tablet}" == true ]]; then
    blue "Cross-tablet mode detected, removing tablet properties"
    remove_prop_v2 "ro.oplus.vpp.device.type" force
    remove_prop_v2 "ro.build.characteristics" force
    remove_prop_v2 "ro.panel.pad" force
    remove_prop_v2 "ro.oplus.vrr.pencil.support"
    remove_prop_v2 "ro.audio.tablet.mic_type"
    remove_prop_v2 "persist.settings.large_screen_opt.enabled"
    remove_prop_v2 "ro.oplus.tablet"
    remove_prop_v2 "ro.vendor.radio.noril"
    remove_prop_v2 "ro.radio.noril"
    add_feature_v2 app_feature "com.android.launcher.TASKBAR_ENABLE"
    add_feature_v2 app_feature "com.oplus.aimemory.mind_map_enable"
    add_feature_v2 permission_feature "oplus.software.ai_key_multi_enable"
    remove_feature "oplus.hardware.type.tablet"

    # Phone-compatible framework APKs are safer than carrying tablet overlays
    # across an otherwise phone base.
    for apk_name in Aod.apk PhoneManager.apk OplusBootReg.apk; do
        baserom_apk=$(find build/baserom/images -type f -name "${apk_name}" -print -quit)
        if [[ -n "${baserom_apk}" ]]; then
            baserom_apk_dir=$(dirname "${baserom_apk}")
            portrom_apk_dir="${baserom_apk_dir/build\/baserom\/images/build\/portrom\/images}"
            mkdir -p "${portrom_apk_dir}"
            cp -p -- "${baserom_apk}" "${portrom_apk_dir}/" || exit 1
        fi
    done
    for apk_name in StudyCenter.apk PadConnect.apk PCEngine.apk HotGamesFolder.apk WpsLauncher.apk; do
        portrom_apk=$(find build/portrom/images -type f -name "${apk_name}" -print -quit)
        [[ -n "${portrom_apk}" ]] || continue
        apk_dir=$(dirname "${portrom_apk}")
        case "$(basename "${apk_dir}")" in
            app|priv-app|del-app) rm -f -- "${portrom_apk}" || exit 1 ;;
            *) rm -rf -- "${apk_dir}" || exit 1 ;;
        esac
    done
fi
remove_prop_v2 "ro.oplus.resolution"
remove_prop_v2 "ro.oplus.display.wm_size_resolution_switch.support"
remove_prop_v2 "ro.density.screenzoom"
remove_prop_v2 "ro.oplus.resolution"
remove_prop_v2 "ro.oplus.density.qhd_default"
remove_prop_v2 "ro.oplus.density.fhd_default"
remove_prop_v2 "ro.oplus.key.actionbutton"
remove_prop_v2 "ro.oplus.audio.support.foldingmode"
remove_prop_v2 "ro.config.fold_disp"
remove_prop_v2 "persist.oplus.display.fold.support"
remove_prop_v2 "ro.oplus.haptic"

remove_prop_v2 "ro.vendor.mtk"
remove_prop_v2 "ro.oplus.mtk"
# OnePlus 8T: Fix OpSynergy crash 
remove_prop_v2 "persist.sys.oplus.wlan.atpc.qcom_use_iw"

remove_prop_v2 "ro.product.oplus.cpuinfo"
remove_prop_v2 "ro.product.oplus.device"
if [[ $base_android_version -lt 15 ]] && [[ $port_android_version -gt 15 ]];then
    remove_prop_v2 "ro.lcd.display.screen" 
    remove_prop_v2 "ro.display.brightness"
    remove_prop_v2 "ro.oplus.lcd.display"
    #remove_prop_v2 "ro.display.brightness.curve.name" force
fi

add_prop_v2 "ro.oplus.game.camera.support_1_0" "true"
add_prop_v2 "ro.oplus.audio.quiet_start" "true"
add_prop_v2 "ro.mediaserver.64b.enable" "true"
add_prop_v2 "persist.sys.boot_monitor.mode" "disabled"
add_prop_v2 "persist.sys.phoenix.disabled" "true"
add_prop_v2 "persist.sys.enable_rescue" "false"
add_prop_v2 "persist.device_config.configuration.disable_rescue_party" "true"
add_prop_v2 "ro.hw_timeout_multiplier" "2"
if ! grep -q "ro.mediaserver.64b.enable" build/portrom/images/system/system/build.prop 2>/dev/null; then
    echo "ro.mediaserver.64b.enable=true" >> build/portrom/images/system/system/build.prop
fi
if [[ -f build/portrom/images/system/system/bin/mediaserver64 && ! -e build/portrom/images/system/system/bin/mediaserver ]]; then
    ln -sf mediaserver64 build/portrom/images/system/system/bin/mediaserver
fi
if [[ $portIsOOS == "true" ]];then
    remove_prop_v2 "ro.oplus.camera.quickshare.support" force
fi

if [[ $port_android_version -lt 16 ]];then

    if [[ $base_device_family == "OPSM8250" ]] || [[ $base_device_family == "OPSM8350" ]];then
        add_prop_v2 "persist.sys.oplus.anim_level" "2"
        add_prop_v2 "ro.oplus.anim_level" "2"
        add_prop_v2 "persist.sys.oplus.anim.lv" "2"
        add_prop_v2 "ro.oplus.anim.lv" "2"
        add_prop_v2 "persist.sys.oplus.systemui.dynamic_blur" "true"
        add_prop_v2 "ro.oplus.systemui.dynamic_blur" "true"
    else
        add_prop_v2 "persist.sys.oplus.anim_level" "2"
        add_prop_v2 "ro.oplus.anim_level" "2"
        add_prop_v2 "persist.sys.oplus.anim.lv" "2"
        add_prop_v2 "ro.oplus.anim.lv" "2"
        add_prop_v2 "persist.sys.oplus.systemui.dynamic_blur" "true"
        add_prop_v2 "ro.oplus.systemui.dynamic_blur" "true"
    fi
fi
add_prop_v2 "ro.sf.lcd_density" "${base_rom_density}"

cp -rf build/baserom/images/my_product/app/com.oplus.vulkanLayer build/portrom/images/my_product/app/
cp -rf build/baserom/images/my_product/app/com.oplus.gpudrivers.* build/portrom/images/my_product/app/

mkdir -p tmp/etc/permissions tmp/etc/extension
cp -fv build/portrom/images/my_product/etc/permissions/*.xml tmp/etc/permissions/
cp -fv build/portrom/images/my_product/etc/extension/*.xml tmp/etc/extension/
cp -rf build/baserom/images/my_product/etc/permissions/*.xml build/portrom/images/my_product/etc/permissions/
find tmp/etc/permissions/ -type f \( -name "multimedia*.xml" -o -name "*permissions*.xml" -o -name "*google*.xml"  -o -name "*configs*.xml" -o -name "*gsm*.xml" -o -name "feature_activity_preload.xml" -o -name "*gemini*.xml" -o -name "*gms*.xml" \) -exec cp -fv {} build/portrom/images/my_product/etc/permissions/ \;


if [[ $regionmark != "CN" ]];then
   for i in com.android.contacts com.android.incallui com.android.mms com.oplus.blacklistapp com.oplus.phonenoareainquire com.ted.number; do 
        sed -i "/$i/d" build/portrom/images/my_stock/etc/config/app_v2.xml
   done
fi

cp -rf build/baserom/images/my_product/etc/permissions/*.xml build/portrom/images/my_product/etc/permissions/
cp -rf build/baserom/images/my_product/etc/extension/*.xml build/portrom/images/my_product/etc/extension/
cp -rf  build/baserom/images/my_product/etc/refresh_rate_config.xml build/portrom/images/my_product/etc/refresh_rate_config.xml
if [[ -f build/portrom/images/my_product/etc/refresh_rate_config.xml ]]; then
    # Stop ColorOS from dropping to 60 Hz 1s after IME opens (causes fast-typing lag)
    sed -i 's/inputMethodLowRate="true"/inputMethodLowRate="false"/g' build/portrom/images/my_product/etc/refresh_rate_config.xml
fi

#cp -rf build/baserom/images/my_product/etc/extension/*.xml build/portrom/images/my_product/etc/extension/

cp -rf  build/baserom/images/my_product/etc/sys_resolution_switch_config.xml build/portrom/images/my_product/etc/sys_resolution_switch_config.xml

cp -rf build/baserom/images/my_product/etc/permissions/com.oplus.sensor_config.xml build/portrom/images/my_product/etc/permissions/
# add_feature "com.android.systemui.support_media_show" build/portrom/images/my_product/etc/extension/com.oplus.app-features.xml

# Features Extension

oplus_features=(
    "oplus.software.directservice.finger_flashnotes_enable^Breeno Memory" 
    "oplus.software.support_quick_launchapp"  
    "oplus.software.support_blockable_animation" 
    "oplus.software.support.zoom.multi_mode" 
    #"oplus.software.radio.networkless_support^Offline Call" 
    #"oplus.software.display.ai_eyeprotect_v1_support^AI Eye Protect"
    "oplus.software.display.reduce_white_point^Reduce White Point"
    "oplus.software.audio.media_control"
    "oplus.software.support.zoom.open_wechat_mimi_program"
    "oplus.software.support.zoom.center_exit"
    "oplus.software.support.zoom.game_enter" 
    "oplus.software.coolex.support"
    "oplus.software.display.game.dapr_enable"
    "oplus.software.display.eyeprotect_game_support"
    "oplus.software.multi_app.volume.adjust.support^Per-App Volume" 
    "oplus.software.systemui.navbar_pick_color^Navbar Pick Color"
    "oplus.software.string_gc_support"
    "oplus.software.display.rgb_ball_support^Color Temp Slider"
    "oplus.software.camera_volume_quick_launch" #GT5Pro
    "oplus.software.display.intelligent_color_temperature_support"
    "oplus.software.display.oha_support"
    "oplus.software.display.smart_color_temperature_rhythm_health_support"
    "oplus.software.display.mura_enhance_brightness_support"
    "oplus.software.audio.assistant_volume_support"
    "oplus.software.audio.volume_default_adjust"
    "oplus.software.notification_alert_support_fifo"
    "oplus.software.game_scroff_act_preload"
    "oplus.software.display.game_dark_eyeprotect_support^Game Night Eye Protect"
    "oplus.software.systemui.navbar_pick_color^Navbar Color Opt"
    "oplus.software.smart_sidebar_video_assistant^Sidebar Video Assistant"
    "oplus.video.audio.volume.enhancement^Video Volume Boost" 
    "oplus.software.display.lux_small_debounce_expand_support"
    "oplus.hardware.display.no_bright_eyes_low_freq_strobe^Low-Brightness DC Dimming"
    "oplus.software.radio.networkless_sms_support"
    "com.oplus.location.car_phone_connection"
    "oplus.software.adaptive_smooth_animation^Adaptive Smooth Animation"
    "oplus.software.radio.ai_link_boost"
    "oplus.software.radio.ai_link_boost_notification"
    "oplus.software.radio.ai_link_boost_railway_notification"
    "oplus.software.radio.hfp_comm_shared_support^Cross-Device Call Share"
    "oplus.hardware.display.motion_sickness^Motion Sickness Cues"
    "oplus.software.radio.nwpower_amc_special_sim"
    "oplus.software.radio.mdlog_buffer_qdss_enable"
    "oplus.software.radio.hfp_comm_shared_support"
)

for oplus_feature in "${oplus_features[@]}"; do
    add_feature_v2 oplus_feature $oplus_feature
done

if [[ $vndk_version -gt 33 ]];then
 add_feature_v2 oplus_feature "oplus.software.radio.networkless_support^Offline Communication"
fi
#add_feature "com.android.systemui.aod_notification_infor_text" build/portrom/images/my_product/etc/extension/com.oplus.app-features.xml
#add_feature 'com.oplus.mediacontroller.fluidConfig^^args=\"String:{&quot;statusbar_enable_default&quot;:1}' build/portrom/images/my_product/etc/extension/com.oplus.app-features.xml


app_features=(
    "os.personalization.flip.agile_window.enable"
    "os.personalization.wallpaper.live.ripple.enable"
    "com.oplus.infocollection.screen.recognition"
    "os.graphic.gallery.os15_secrecy^^args=\"boolean:true\""
    "com.coloros.colordirectservice.cm_enable^^args=\"boolean:true\""
    "com.oplus.exserviceui.feature_zoom_drag"
    "feature.hottouch.anim.support"
    "os.charge.settings.longchargeprotection.ai"
    "os.charge.settings.smartchargeswitch.open"
    "com.oplus.eyeprotect.ai_intelligent_eye_protect_support"
    "com.android.settings.network_access_permission"
    "os.charge.settings.batterysettings.batteryhealth^Battery Health"
    "com.oplus.mediaturbo.service"
    "com.oplus.mediaturbo.game_live^Live Streaming Assistant"
    "oplus.aod.wakebyclick.support^Tap to Wake AOD"
    "com.oplus.screenrecorder.area_record^Partial Screenshot^args=\"boolean:true\""
    "com.oplus.systemui.panoramic_aod.enable^^args=\"boolean:true\""
    "com.android.systemui.qs_deform_enable^^args=\"boolean:true\""
    "com.oplus.mediaturbo.tencent_meeting^Meeting Opt^args=\"boolean:true\""
    "com.oplus.note.aigc.ai_rewrtie.support^AI Rewrite"
    #"feature.super_settings_smart_touch_v2.support^Smart Touch V2"
    "com.oplus.games.show_bypass_charging_when_gameapps^Bypass Charging^args=\"boolean:true\""
    "com.oplus.wallpapers.livephoto_wallpaper^^args=\"boolean:true\""
    "com.oplus.battery.autostart_limit_num^^args=\"String:8|10-16|15-24|20\""
    "com.android.launcher.recent_lock_limit_num^^args=\"String:8|10-16|15-24|20\""
    "com.oplus.battery.whitelist_vowifi^^args=\"boolean:true\""
    "com.oplus.battery.support.smart_refresh" # GT5Pro
    "com.oplus.battery.life.mode.notificate^^args=\"int:1\"" # 13T indicate if the device is support life mode 1.0：1 2.0：2 
    # "feature.support.game.AI_PLAY" #GT5Pro
    # "feature.support.game.AI_PLAY_version3" # GT5Pro

    "feature.super_app_alive.support_min_ram^^args=\"int:12\""
    "feature.super_app_alive.support_flag^^args=\"int:15\""
    # "feature.super_alive_game.support^^args=\"int:1\""
    "feature.super_settings_smart_touch.support^Smart Touch V1"
    "com.android.launcher.folder_content_recommend_disable"
    "com.android.launcher.rm_disable_folder_footer_ad"
    # "feature.support.game.ASSIST_KEY"
    "oplus.software.vibration_custom"
    "com.oplus.smartmediacontroller.lss_assistant_enable^Sidebar Audio Track Split"
    # "com.android.incallui.share_screen_and_touch_cmd_support^Call Screen Share" causes OOS dialer crash
    "com.oplus.phonemanager.ai_voice_detect^AI Voice Fraud Detect^args=\"int:1\""
    "com.oplus.directservice.aitoolbox_enable^^args=\"boolean:true\""
    "com.coloros.support_gt_boost^^args=\"boolean:true\""
    "com.oplus.aicall.call_translate"
    "com.oplus.gesture.camera_space_gesture_support^Air Gestures" # Requires Realme OplusGesture APK
    "com.oplus.gesture.intelligent_perception"
    "com.oplus.dmp.aiask_enable^AI Search^args=\"int:1\""
    "os.graphic.gallery.photoeditor.aibesttake^AI Best Take^args=\"int:1\""
    "com.oplus.tips.os_recommend_page_index^New Feature Tips^args=\"String:indexOS15_0_2_new\""
    "com.oplus.mediaturbo.transcoding^^args=\"boolean:true\""
    "com.android.launcher.app_advice_autoadd^^args=\"boolean:true\""
    "com.android.launcher.INDICATOR_BREENO_ENTRY_ENABLE^Launcher Breeno Entry^args=\"boolean:true\""
    #ColorOS 16 new added
    "com.oplus.systemui.panoramic_aod.enable^AOD^args=\"boolean:true\""
    "oplus.software.disable_aod_all_day_mode^^args=\"boolean:false\""
    "com.oplus.systemui.panoramic_aod_all_day_default_open.enable^^args=\"boolean:false\""
    "com.oplus.systemui.panoramic_aod_all_day.enable^^args=\"boolean:true\""
    "oplus_keyguard_panoramic_aod_all_day_support^^args=\"boolean:true\""
    "com.oplus.securityguard.sample.feature_enable^Security Guard^args=\"boolean:true\""
    "com.oplus.aiwriter.input_entrance_enabled^^args=\"boolean:true\""
    "com.oplus.persona.card_datamining_support^^args=\"boolean:true\""
    "os.graphic.gallery.collage.livephoto^^args=\"boolean:true\""
    "com.android.systemui.qs_deform_enable^^args=\"boolean:true\""
    "com.oplus.wallpapers.ai_camera_movement^^args=\"boolean:true\""
    "com.oplus.wallpapers.livephoto_wallpaper_support_4k^^args=\"boolean:true\""
    "com.oplus.gallery3d.aihd_support"
    "os.graphic.gallery.collage.asset_bounds_break^Collage Cutout^args=\"boolean:true\""
    "os.graphic.gallery.collage.livephoto^^args=\"boolean:true\""
    "com.oplus.wallpapers.3d_wallpaper^3D Wallpaper^args=\"boolean:true\""
    "com.oplus.wallpapers.weather_wallpaper^^args=\"boolean:true\""
    "com.oplus.wallpapers.mountain_weather^^args=\"boolean:true\""
    "os.personalization.wallpaper.weather.enable^^args=\"boolean:true\""
    "com.oplus.aipaint^^args=\"boolean:true\""
    "com.oplus.aipaint.function_switch^^args=\"boolean:true\""
    "com.oplus.software.support.mini_capsule^Live Alerts capsule^args=\"boolean:true\""
    "os.graphic.gallery.photoeditor.eliminate_pen"
    "os.graphic.gallery.photoeditor.ai_composition"
    "os.graphic.gallery.photoeditor.auto_correction"
    "os.graphic.gallery.photoeditor.ailighting"
    "os.graphic.gallery.supertextv2"

)
for app_feature in "${app_features[@]}"; do
    add_feature_v2 app_feature $app_feature
done

 if [[ ${port_oplusrom_version} == "16.0.1" ]];then
    add_feature_v2  app_feature  "com.oplus.wallpapers.ai_camera_movement^^args=\"boolean:true\""
 else
    add_feature_v2  app_feature  "com.oplus.wallpapers.ai_camera_movement_for_products_before_15^^args=\"boolean:true\""
fi

add_feature_v2 permission_oplus_feature "oplus.software.game.cold.start.speedup.enable"
add_feature_v2 permission_feature "com.plus.press_power_botton_experiment"
add_feature_v2 permission_feature "oplus.video.hdr10_support"
add_feature_v2 permission_feature "oplus.video.hdr10plus_support"
add_feature_v2 permission_feature "oppo.display.screen.gloablehbm.support"
add_feature_v2 permission_feature "oppo.high.brightness.support"
add_feature_v2 permission_feature "oppo.multibits.dimming.support"
add_feature_v2 permission_feature "oplus.software.display.refreshrate_default_smart"
if [[ "${base_product_device}" == "OnePlus9Pro" ]] ;then
    add_feature_v2 app_feature "os.charge.settings.wirelesscharging.power^Wireless Charging Wattage Display^args=\"int:50\"" "oplus.power.wirelesschgwhenwired.support" "com.oplus.battery.wireless.charging.notificate" "os.charge.settings.wirelesschargingcoil.position" "os.charge.settings.wirelesscharge.support"
elif [[ "${base_product_device}" == "OP4E3F" ]] || [[ "${base_product_device}" == "OP4E5D" ]];then
    add_feature_v2 app_feature "os.charge.settings.wirelesscharging.power^Wireless Charging Wattage Display^args=\"int:30\"" "oplus.power.wirelesschgwhenwired.support" "com.oplus.battery.wireless.charging.notificate" "os.charge.settings.wirelesschargingcoil.position" "os.charge.settings.wirelesscharge.support"
else
  remove_feature "oplus.power.wirelesschgwhenwired.support"
  remove_feature "com.oplus.battery.wireless.charging.notificate"
  remove_feature "os.charge.settings.wirelesscharge.support"
  remove_feature "os.charge.settings.wirelesscharging.power"
  remove_feature "os.charge.settings.wirelesschargingcoil.position"
  remove_feature "oplus.power.onwirelesscharger.support"
fi

# Call recording restriction
xmlstarlet ed -L -d '//app_feature[@name="com.android.incallui.support_call_record_prompt_mcc"]' build/portrom/images/my_stock/etc/extension/com.oplus.app-features.xml 

xmlstarlet ed -L -d '//app_feature[@name="com.android.incallui.hide_call_record_mcc"]' build/portrom/images/my_stock/etc/extension/com.oplus.app-features.xml 

#echo "ro.build.version.oplusrom=$ota_version" >> build/portrom/images/system/system/build.prop
#echo "oplus_hex_nv_id=$oplus_hex_nv_id" >> build/portrom/images/system/system/build.prop

if [[ $port_vendor_brand == "realme" ]];then
     if ensure_resource_available "devices/common/ai_memory_16.zip"; then
      unzip -o devices/common/ai_memory_16.zip -d build/portrom/images/
     fi
fi

aimemory_app=$(find build/portrom -type f -name "AIMemory.apk")

if [[ ! -f $aimemory_app ]]; then
    
    if [[ $regionmark == "CN" ]];then 
        if ensure_resource_available "devices/common/ai_memory.zip"; then
            unzip -o devices/common/ai_memory.zip -d build/portrom/images/
        fi
    else
         if ensure_resource_available "devices/common/ai_memory_in/aimemory.zip"; then
            unzip -o devices/common/ai_memory_in/aimemory.zip -d build/portrom/images/
         fi
    fi
fi

for pkg in com.oplus.aimemory com.oplus.appbooster; do 
    if ! grep -q "<enable pkg=\"$pkg\"" build/portrom/images/my_product/etc/config/app_v2.xml;then
        sed -i "/<\/app>/i\  <enable pkg=\"$pkg\" priority=\"7\"/>" build/portrom/images/my_product/etc/config/app_v2.xml
    fi
done

if [[ ! -d build/portrom/images/my_product/etc/aisubsystem ]]; then
     if [[ $regionmark != "CN" ]];then 
         if ensure_resource_available "devices/common/ai_memory_in/aisubsystem.zip"; then
            unzip -o devices/common/ai_memory_in/aisubsystem.zip -d build/portrom/images/
         fi
     fi
fi

if [[ -d devices/common/GTMode/overlay ]] && [[ $port_android_version != "16" ]];then
    #add_feature "oplus.software.support.gt.mode" build/portrom/images/my_product/etc/permissions/oplus.feature.android.xml
    add_feature_v2 oplus_feature "oplus.software.support.gt.mode^GT Mode" 
    add_feature_v2 app_feature "com.android.settings.device_rm^Realme device flag for GT Mode UI"
    #add_feature "com.oplus.battery.support.gt_open_gamecenter" build/portrom/images/my_product/etc/extension/com.oplus.app-features.xml
    if [[ $port_vendor_brand != "realme" ]];then
        cp -rfv devices/common/GTMode/overlay/* build/portrom/images/
    fi
fi

if [[ $port_vendor_brand == "realme" ]] && [[ $regionmark == "CN" ]] ;then
    add_feature_v2 oplus_feature "oplus.software.support.gt.mode^GT Mode" 
    add_feature_v2 app_feature "com.android.settings.device_rm^Realme device flag for GT Mode UI"
    add_feature_v2 app_feature "com.oplus.smartsidebar.space.roulette.support^AI Portal" \
            "com.oplus.smartsidebar.space.roulette.bootreg" \
            "com.coloros.support_gt_boost^^args=\"boolean:true\""
    add_feature_v2 permission_oplus_feature "oplus.software.aigc_global_drag" "oplus.software.smart_loop_drag"

    #temp
    #unzip -o devices/common/glassui_rui7.zip -d build/portrom/images/
fi

#echo "ro.surface_flinger.supports_background_blur=1" >> build/portrom/images/my_product/build.prop
#echo "ro.surface_flinger.media_panel_bg_blur=1" >> build/portrom/images/my_product/build.prop

# High-brightness outdoor display mode
add_feature_v2 oplus_feature "oplus.software.display.manual_hbm.support"
add_prop_v2 "ro.oplus.display.sell_mode.max_normal_nit" "800"

add_feature "android.hardware.biometrics.face"  build/portrom/images/my_product/etc/permissions/android.hardware.fingerprint.xml


add_feature_v2 oplus_feature "oplus.software.display.smart_color_temperature_rhythm_health_support"

# Voice isolation enhancement
add_feature "oplus.hardware.audio.voice_isolation_support" build/portrom/images/my_product/etc/permissions/oplus.product.feature_multimedia_unique.xml
add_feature "oplus.hardware.audio.voice_denoise_support" build/portrom/images/my_product/etc/permissions/oplus.product.feature_multimedia_unique.xml

# Bypass charging
sed -i '/<\/extend_features>/i\
    <app_feature name="com.oplus.plc_charge.support">\
        <StringList args="true"/>\
    </app_feature>' build/portrom/images/my_product/etc/extension/com.oplus.app-features-ext-bruce.xml
add_feature_v2 app_feature "com.android.settings.device_rm^Realme Device"
add_feature_v2  app_feature "com.oplus.fullscene_plc_charge.support^Full-Scene Bypass Charging^args=\"boolean:true\""
# Alert slider support
if grep -q "oplus.software.audio.alert_slider"  build/portrom/images/my_product/etc/permissions/* ;then
    add_feature "oplus.software.audio.alert_slider" build/portrom/images/my_product/etc/permissions/oplus.product.feature_multimedia_unique.xml
fi

remove_feature "oplus.software.display.wcg_2.0_support" # Fix soft reboot when switching display color modes
remove_feature "oplus.software.display.origin_roundcorner_support"
remove_feature "oplus.software.vibration_ring_mute"
remove_feature  "oplus.software.vibration_alarm_clock"
remove_feature  "oplus.software.vibration_ringtone"
remove_feature  "oplus.software.vibration_threestage_key"
remove_feature "oppo.common.support.curved.display"
remove_feature "oplus.feature.largescreen"
remove_feature "oplus.feature.largescreen.land"
remove_feature "oplus.software.audio.audiox_support" "force"
remove_feature "oppo.breeno.three.words.support"
remove_feature "oplus.software.vibrator_qcom_lmvibrator"
remove_feature "oplus.hardware.vibrator_style_switch"
remove_feature "oplus.software.vibrator_luxunvibrator"
remove_feature "oplus.software.palmprint_non_unify"
remove_feature "oplus.software.palmprint_v1"
remove_feature "oplus.software.palmprint"
remove_feature "com.android.settings.processor_detail_gen2"
remove_feature "com.android.settings.processor_detail"
#remove_feature "os.charge.settings.batterysettings.batteryhealth"
remove_feature "oplus.software.display.adfr_v32_hp"  # Fix OOS Breeno Memory crash

remove_feature "com.oplus.battery.phoneusage.screenon.hide"

EUICC_GOOGLE=$(find build/portrom/images/ -name "EuiccGoogle" -type d )
if [[ -d $EUICC_GOOGLE ]];then
    rm -rfv $EUICC_GOOGLE
    remove_feature "android.hardware.telephony.euicc"
    remove_feature "oplus.software.radio.esim_support_sn220u"
    remove_feature "oplus.software.radio.esim_support"
    remove_feature "com.android.systemui.keyguard_support_esimcard"
fi

cp -rf  build/baserom/images/my_product/vendor/etc/* build/portrom/images/my_product/vendor/etc/

 # Camera
 if [[ $base_android_version -lt 33 ]];then
    cp -rf  build/baserom/images/my_product/etc/camera/* build/portrom/images/my_product/etc/camera
    old_camera_app=$(find build/baserom/images/my_product -type f -name "OnePlusCamera.apk")
    if [[ -f $old_camera_app ]];then
        cp -rfv $(dirname "$old_camera_app")* build/portrom/images/my_product/priv-app/
        if [ ! -d build/portrom/images/my_product/priv-app/etc/permissions/ ];then
            mkdir -p build/portrom/images/my_product/priv-app/etc/permissions/
        fi
        rm -rf build/portrom/images/my_product/product_overlay/framework/*
        cp -rf build/baserom/images/my_product/product_overlay/* build/portrom/images/my_product/product_overlay/
    #    find build/portrom/images/ -type f -name "*.prop" -exec  sed -i "s/ro.product.model=.*/ro.product.model=${base_market_name}/g" {} \;
    #   find build/portrom/images/ -type f -name "*.prop" -exec  grep "ro.product.model" {} \;
        cp -rfv  build/baserom/images/my_product/priv-app/etc/permissions/*   build/portrom/images/my_product/priv-app/etc/permissions/
        new_camera=$(find build/portrom/images/my_product -type f -name "OplusCamera.apk")
        if [[ -f $new_camera ]]; then
            rm -rfv $(dirname $new_camera)
        fi
        base_scanner_app=$(find build/baserom/images/ -type d -name "OcrScanner")                  
        target_scanner_app=$(find build/portrom/images/ -type d -name "OcrScanner")
        if [[ -n $base_scanner_app ]] && [[ -n $target_scanner_app ]];then
                blue "Replacing Stock OrcScanner"
            rm -rfv $target_scanner_app/*
            cp -rfv $base_scanner_app $target_scanner_app
        fi
    fi
else
    add_prop_v2 "ro.vendor.oplus.camera.isSupportExplorer" "1"
    base_oplus_camera_dir=$(find build/baserom/images/my_product -type d -name "OplusCamera")
    port_oplus_camera_dir=$(find build/portrom/images/my_product -type d -name "OplusCamera")

    if [[ -d "${base_oplus_camera_dir}" ]] && [[ -d "${port_oplus_camera_dir}" ]];then
        rm -rf "$port_oplus_camera_dir"/* 
        cp -rf "$base_oplus_camera_dir"/* "$port_oplus_camera_dir"/
        cp -rf build/baserom/images/my_product/product_overlay/framework/* build/portrom/images/my_product/product_overlay/framework/
    fi
 fi

if [[ ${base_device_family} == "OPSM8250" ]]; then
  camera_optimize_file=$(find build/portrom/images/ -type f -name "sys_camera_optimize_config.xml")
  # Fix wechat /alipay scan crash issue
   if [[ -f $camera_optimize_file ]]; then
      rm -f $camera_optimize_file
   fi
fi

sourceOvoiceManagerService=$(find build/baserom/images/my_product -type d -name "OVoiceManagerService")
if [[ -d "$sourceOvoiceManagerService" ]];then
    targetOvoiceManagerService=$(find build/portrom/images/my_product -type d -name "OVoiceManagerService")
    if [[ -d "$targetOvoiceManagerService" ]];then
       # rm -rfv $targetOvoiceManagerService/* 
        cp -rfv $sourceOvoiceManagerService/* $targetOvoiceManagerService/
    else
        cp -rfv $sourceOvoiceManagerService build/portrom/images/my_product/priv-app/
    fi
fi

if [[ ${base_product_device} == "OnePlus8T" ]];then 
    # Voice_trigger for OnePlus 8T
    add_feature_v2 oplus_feature "oplus.software.audio.voice_wakeup_support^Legacy Voice Wakeup" "oplus.software.audio.voice_wakeup_3words_support"
    #add_feature "oplus.software.speechassist.oneshot.support" build/portrom/images/my_product/etc/extension/com.oplus.oplus-feature.xml
    if ensure_resource_available "${work_dir}/devices/common/voice_trigger_fix.zip"; then
        unzip -o ${work_dir}/devices/common/voice_trigger_fix.zip -d ${work_dir}/build/portrom/images/
    fi
fi


cp -rf build/baserom/images/my_product/etc/Multimedia_*.xml build/portrom/images/my_product/etc/


if [[ -f "tmp/etc/permissions/multimedia_privapp-permissions-oplus.xml" ]];then
    cp -rfv tmp/etc/permissions/multimedia_*.xml build/portrom/images/my_product/etc/permissions/
fi



for file in $(find build/baserom/images/my_product/etc/ -type f -name "OVMS_*");do
    if [[ -f "$file" ]];then
        cp -rfv $file build/portrom/images/my_product/etc/
    fi
done
#fix chinese char
find build/portrom/images/config -type f -name "*file_contexts" \
	    -exec perl -i -ne 'print if /^[\x00-\x7F]+$/' {} \;
#find build/portrom/images/config -type f -name "*file_contexts" -exec sed -i -E '/[\x{4e00}-\x{9fa5}]/d' {} \;

# bootanimation
if [[ $baseIsOOS == "true" && $portIsOOS == "true" ]]; then
    rm -rf build/portrom/images/my_product/media/bootanimation
    cp -rf build/baserom/images/my_product/media/bootanimation build/portrom/images/my_product/media/
elif [[ $baseIsColorOSCN == "true" && ( $portIsColorOSGlobal == "true" || $portIsColorOS == "true" ) ]]; then
    rm -rf build/portrom/images/my_product/media/bootanimation
    cp -rf build/baserom/images/my_product/media/bootanimation build/portrom/images/my_product/media/
fi
 
rm -rf build/portrom/images/my_product/media/quickboot
cp -rf build/baserom/images/my_product/media/quickboot build/portrom/images/my_product/media/
if ensure_resource_available "devices/common/wallpaper.zip" && [[ "$portIsColorOSGlobal" == "false" ]] && [[ "$portIsOOS" == "false" ]] && [[ "$port_android_version" -lt 16 ]];then
    unzip -o devices/common/wallpaper.zip -d build/portrom/images
 fi   

rm -rf build/portrom/images/my_product/res/*
cp -rf build/baserom/images/my_product/res/* build/portrom/images/my_product/res/

#rm -rf build/portrom/images/my_product/vendor/*
cp -rf build/baserom/images/my_product/vendor/* build/portrom/images/my_product/vendor/
rm -rf  build/portrom/images/my_product/overlay/*display*[0-9]*.apk
for overlay in $(find build/baserom/images/ -type f -name "*${base_my_product_type}*".apk);do
    cp -rf $overlay build/portrom/images/my_product/overlay/
done

super_computing=$(find build/portrom/images/my_product -name "string_super_computing*")
if [[ ! -f $super_computing ]];then
    cp -rf devices/common/super_computing/* build/portrom/images/my_product/etc/
fi

baseCarrierConfigOverlay=$(find build/baserom/images/ -type f -name "CarrierConfigOverlay*.apk")
portCarrierConfigOverlay=$(find build/portrom/images/ -type f -name "CarrierConfigOverlay*.apk")
if [ -f "${baseCarrierConfigOverlay}" ] && [ -f "${portCarrierConfigOverlay}" ];then
    blue "Replacing [CarrierConfigOverlay.apk]"
    rm -rf ${portCarrierConfigOverlay}
    cp -rf ${baseCarrierConfigOverlay} $(dirname ${portCarrierConfigOverlay})
else
    cp -rf ${baseCarrierConfigOverlay} build/portrom/images/my_product/overlay/
fi



#add_feature "oplus.software.display.eyeprotect_paper_texture_support" build/portrom/images/my_product/etc/extension/com.oplus.oplus-feature.xml

add_feature "oplus.software.display.reduce_brightness_rm" build/portrom/images/my_product/etc/permissions/oplus.product.feature_multimedia_unique.xml
add_feature "oplus.software.display.reduce_brightness_rm_manual" build/portrom/images/my_product/etc/permissions/oplus.product.feature_multimedia_unique.xml

add_feature "oplus.software.display.brightness_memory_rm" build/portrom/images/my_product/etc/permissions/oplus.product.feature_multimedia_unique.xml
add_feature "oplus.software.display.sec_max_brightness_rm" build/portrom/images/my_product/etc/permissions/oplus.product.feature_multimedia_unique.xml

{
    echo "# Added props"
    echo "persist.lowbrightnessthreshold=0"
    echo "persist.sys.renderengine.maxLuminance=500"

    echo "ro.oplus.display.peak.brightness.duration_time=15"
    echo "ro.oplus.display.peak.brightness.effect_interval_time=1800000"
    echo "ro.oplus.display.peak.brightness.effect_times_every_day=2"
    echo "ro.display.brightness.thread.priority=true"
    echo "# Speaker cleaner"
    echo "ro.oplus.audio.speaker_clean=true"
    echo "ro.vendor.oplus.radio.use_nitz_name=true"
    # Fixeme A16 crash with AndroidRuntime: 	at com.android.server.display.feature.panel.OplusFeatureDCBacklight.applyApolloDCMode(OplusFeatureDCBacklight.java:300)
    #echo "persist.brightness.apollo=1"

} >> build/portrom/images/my_product/etc/bruce/build.prop

if [[ ${base_product_device} == "OnePlus8Pro" ]] ;then 
    if [[ ${port_android_version} -gt 15 ]];then
            {
    echo "# OnePlus 8 Pro removed props"
    echo "ro.display.brightness.hbm_xs="
    echo "ro.display.brightness.hbm_xs_min="
    echo "ro.display.brightness.hbm_xs_max="
    echo "ro.oplus.display.brightness.xs="
    echo "ro.oplus.display.brightness.ys="
    echo "ro.oplus.display.brightness.hbm_ys="
    echo "ro.oplus.display.brightness.default_brightness="
    echo "ro.oplus.display.brightness.normal_max_brightness="
    echo "ro.oplus.display.brightness.max_brightness="
    echo "ro.oplus.display.brightness.normal_min_brightness="
    echo "ro.oplus.display.brightness.min_light_in_dnm="
    echo "ro.oplus.display.brightness.smooth="
    echo "ro.display.brightness.mode.exp.per_20="
    echo "ro.vendor.display.AIRefreshRate.brightness="
    echo "ro.oplus.display.dwb.threshold="
    echo "ro.oplus.display.dynamic.dither="
    echo "persist.oplus.display.initskipconfig="

} >> build/portrom/images/my_product/etc/bruce/build.prop
    fi
fi

 if [[ $regionmark == "CN" ]];then
     echo "ro.oplus.display.brightness.min_settings.rm=1,1,25,4.0,0" >> build/portrom/images/my_product/etc/bruce/build.prop
 fi


# Vibrator waveforms
if [[ -f devices/${base_product_device}/vibrator.zip ]]; then
    echo "Extracting vibrator config from devices/${base_product_device}/vibrator.zip to my_product/etc/..."
    unzip -q -o devices/${base_product_device}/vibrator.zip -d build/portrom/images/my_product/etc/
elif [[ -f devices/common/vibrator.zip ]]; then
    echo "Extracting vibrator config from devices/common/vibrator.zip to my_product/etc/..."
    unzip -q -o devices/common/vibrator.zip -d build/portrom/images/my_product/etc/
elif [[ -d build/baserom/images/my_product/etc/vibrator ]];then
    rm -rfv build/portrom/images/my_product/etc/vibrator
    cp -rfv build/baserom/images/my_product/etc/vibrator build/portrom/images/my_product/etc/
fi

# Stock audio resources
if [[ -d build/portrom/images/my_stock/media ]]; then
    if [[ -f devices/${base_product_device}/audio.zip ]]; then
        echo "Extracting audio resources from devices/${base_product_device}/audio.zip to my_stock/media/..."
        unzip -q -o devices/${base_product_device}/audio.zip "audio/*" -d build/portrom/images/my_stock/media/
    elif [[ -f devices/common/audio.zip ]]; then
        echo "Extracting audio resources from devices/common/audio.zip to my_stock/media/..."
        unzip -q -o devices/common/audio.zip "audio/*" -d build/portrom/images/my_stock/media/
    fi
fi


if [[ $base_device_family == "OPSM8350" ]]; then
    if ensure_resource_available "devices/common/aon_fix_sm8350.zip"; then
        rm -rfv build/portrom/images/my_product/overlay/aon*.apk
        unzip -o devices/common/aon_fix_sm8350.zip -d build/portrom/images/
    fi

elif [[ $base_device_family == "OPSM8250" ]]; then
    if ensure_resource_available "devices/common/aon_fix_sm8250.zip"; then
        rm -rfv build/portrom/images/my_product/overlay/aon*.apk
        unzip -o devices/common/aon_fix_sm8250.zip -d build/portrom/images/
    fi
else

    sourceAONService=$(find build/baserom/images/my_product -type d -name "AONService")

    if [[ -d "$sourceAONService" ]];then
        targetAONService=$(find build/portrom/images/my_product -type d -name "AONService")
        if [[ -d "$targetAONService" ]];then
            rm -rfv $targetAONService/* 
            cp -rfv $sourceAONService/* $targetAONService/
        else
            cp -rfv $sourceAONService build/portrom/images/my_product/app/
        fi
        
        add_feature "oplus.software.aon_pay_qrcode_enable" build/portrom/images/my_product/etc/extension/com.oplus.oplus-feature.xml
        remove_feature "oplus.software.aon_sensorhub_enable" 

    fi
    if ! compgen -G "build/baserom/images/my_product/overlay/aon*.apk" >/dev/null && [[ $regionmark == "CN" ]];then
        rm -rfv build/portrom/images/my_product/overlay/aon*.apk
    fi
fi
# Realme Air Gestures (CN region)
if ensure_resource_available "devices/common/realme_gesture.zip" && [[ port_vendor_brand != "realme" ]] && [[ $port_android_version -lt "16" ]];then
    unzip -o devices/common/realme_gesture.zip -d build/portrom/images/
    sed -i "s/ro.camera.privileged.3rdpartyApp=.*/ro.camera.privileged.3rdpartyApp=com.aiunit.aon\;com.oplus.gesture\;/g" build/portrom/images/my_stock/build.prop
fi


if [[ "${base_product_device}" == "OnePlus9Pro" ]] ||[[ "${base_product_device}" == "OnePlus9" ]] ||  [[ "${base_product_device}" == "OP4E5D" ]] || [[ "${base_product_device}" == "OP4E3F" ]]; then
    if [[ "$portIsColorOS" == "true" ]];then
        if [[ $port_android_version == "17" ]];then
            if ensure_resource_available "devices/common/camera6.0-fix_cos.zip"; then
                blue "ColorOS17 Camera Fix"
                rm -rf build/portrom/images/my_product/app/OplusCamera
                rm -rf build/portrom/images/my_product/product_overlay/framework/com.oplus.camera.*.jar
                echo "ro.vendor.oplus.camera.isSupportLumo=1" >> build/portrom/images/my_product/etc/bruce/build.prop
                unzip -o devices/common/camera6.0-fix_cos.zip -d build/portrom/images/
                if ensure_resource_available "devices/${base_product_device}/camera6.0-fix_odm.zip"; then
                    unzip -o devices/${base_product_device}/camera6.0-fix_odm.zip -d build/portrom/images/
                else
                    unzip -o devices/${base_product_device}/camera5.0-fix_odm.zip -d build/portrom/images/
                fi
            fi
        elif [[ $port_android_version == "16" ]];then
            if ensure_resource_available "devices/common/camera6.0-fix_cos.zip"; then
                blue "ColorOS16 Camera Fix"
                rm -rf build/portrom/images/my_product/app/OplusCamera
                rm -rf build/portrom/images/my_product/product_overlay/framework/com.oplus.camera.*.jar
                echo "ro.vendor.oplus.camera.isSupportLumo=1" >> build/portrom/images/my_product/etc/bruce/build.prop
                unzip -o devices/common/camera6.0-fix_cos.zip -d build/portrom/images/
                if ensure_resource_available "devices/${base_product_device}/camera6.0-fix_odm.zip"; then
                    unzip -o devices/${base_product_device}/camera6.0-fix_odm.zip -d build/portrom/images/
                else
                    unzip -o devices/${base_product_device}/camera5.0-fix_odm.zip -d build/portrom/images/
                fi
            fi
        elif [[ $port_android_version -ge "15" ]];then
            if ensure_resource_available "devices/${base_product_device}/camera5.0-fix_cos.zip"; then
                blue "ColorOS15 Camera Fix"
                rm -rf build/portrom/images/my_product/app/OplusCamera
                rm -rf build/portrom/images/my_product/product_overlay/framework/com.oplus.camera.*.jar
                echo "ro.vendor.oplus.camera.isSupportLumo=1" >> build/portrom/images/my_product/etc/bruce/build.prop
                unzip -o devices/${base_product_device}/camera5.0-fix_cos.zip -d build/portrom/images/
                if ensure_resource_available "devices/${base_product_device}/camera5.0-fix_odm.zip"; then
                    unzip -o devices/${base_product_device}/camera5.0-fix_odm.zip -d build/portrom/images/
                fi
            fi
        else
            blue "Live Photo support"
            rm -rf build/portrom/images/my_product/app/OplusCamera
            rm -rf build/portrom/images/my_product/product_overlay/framework/com.oplus.camera.*.jar
            if ensure_resource_available "devices/${base_product_device}/live_photo_adds.zip"; then
                unzip -o devices/${base_product_device}/live_photo_adds.zip -d build/portrom/images/
            fi
        fi
    elif  [[ "$portIsColorOSGlobal" == "true" ]];then
        if ensure_resource_available "devices/${base_product_device}/camera5.0-fix_cos_global.zip"; then
            blue "ColorOS15 Global Camera Fix"
            rm -rf build/portrom/images/my_product/app/OplusCamera
            rm -rf build/portrom/images/my_product/product_overlay/framework/com.oplus.camera.*.jar
            echo "ro.vendor.oplus.camera.isSupportLumo=1" >> build/portrom/images/my_product/etc/bruce/build.prop
            unzip -o devices/${base_product_device}/camera5.0-fix_cos_global.zip -d build/portrom/images/
            if ensure_resource_available "devices/${base_product_device}/camera5.0-fix_odm.zip"; then
                unzip -o devices/${base_product_device}/camera5.0-fix_odm.zip -d build/portrom/images/
            fi
        fi

    elif  [[ "$portIsOOS" == "true" ]];then
        if ensure_resource_available "devices/${base_product_device}/camera5.0-fix_oos.zip"; then
            blue "OxygenOS 15 Camera Fix"
            rm -rf build/portrom/images/my_product/app/OplusCamera
            rm -rf build/portrom/images/my_product/product_overlay/framework/com.oplus.camera.*.jar
            echo "ro.vendor.oplus.camera.isSupportLumo=1" >> build/portrom/images/my_product/etc/bruce/build.prop
            unzip -o devices/${base_product_device}/camera5.0-fix_oos.zip -d build/portrom/images/
            if ensure_resource_available "devices/${base_product_device}/camera5.0-fix_odm.zip"; then
                unzip -o devices/${base_product_device}/camera5.0-fix_odm.zip -d build/portrom/images/
            fi
        fi
    fi
fi
# Outdoor High-Brightness Mode
add_prop_v2 "ro.oplus.ridermode.support_feature_switch" "11"

# Unlock HD social media live photos
cp -rf build/portrom/images/system_ext/etc/Multimedia_Daemon_List.xml  tmp/

xmlstarlet ed -u '//wechat-livephoto/name[text()="com.tencent.mm"]/following-sibling::attribute[1]' -v "all" tmp/Multimedia_Daemon_List.xml > build/portrom/images/system_ext/etc/Multimedia_Daemon_List.xml

# Fix atfwd@2.0.policy 
atfwd_policy_file=$(find build/portrom/images/vendor/ -name "atfwd@2.0.policy" -print -quit)

if [ -n "$atfwd_policy_file" ]; then
  echo "Found policy file: $atfwd_policy_file"
  for prop in getid gettid setpriority; do
    if ! grep -q "${prop}: 1" "$atfwd_policy_file"; then
      echo "${prop}: 1" >> "$atfwd_policy_file"
    else
      blue "⚙️  Already contains ${prop}: 1"
    fi
  done
else
  blue "❌ No atfwd@2.0.policy found."
fi

if  [[ "${base_product_device}" == "OnePlus9Pro" ]] ||[[ "${base_product_device}" == "OnePlus9" ]];then
    echo -e "\n[FeatureTorch]\n    isSupportTorchStrengthLevel = TRUE\n    maxStrengthLevel = 4\n    defaultStrengthLevel = 4\n " >> build/portrom/images/odm/etc/camera/CameraHWConfiguration.config
fi


# Fix SystemUI Bluetooth runtime permissions
for perm_xml in build/portrom/images/system_ext/etc/permissions/*.xml; do
    if grep -q 'package="com.android.systemui"' "$perm_xml" && ! grep -q 'android.permission.BLUETOOTH_CONNECT' "$perm_xml"; then
        sed -i '/BLUETOOTH_PRIVILEGED/a \        <permission name="android.permission.BLUETOOTH"/>\
        <permission name="android.permission.BLUETOOTH_ADMIN"/>\
        <permission name="android.permission.BLUETOOTH_CONNECT"/>\
        <permission name="android.permission.BLUETOOTH_SCAN"/>\
        <permission name="android.permission.BLUETOOTH_ADVERTISE"/>' "$perm_xml"
    fi
done

if [[ "${base_product_device}" == "RE54E4L1" ]] || [[ "${base_product_device}" == "RMX3371" ]]; then
    # -------------------------------------------------------------
    # 4. GT Neo 3T Display Brightness Curve Fix (2047 Levels, No Apollo)
    #    & Purge HDR / 4x Volume / Pin Task
    # -------------------------------------------------------------
    blue "Configuring GT Neo 3T native 2047-level brightness & purging HDR/Apollo..."
    for pfile in build/portrom/images/my_product/build.prop build/portrom/images/my_product/etc/bruce/build.prop; do
        if [[ -f "$pfile" ]]; then
            # Strip all Apollo brightness scaling
            sed -i '/ro.oplus.display.brightness.apollo/d' "$pfile"
            sed -i '/ro.display.brightness.apollo/d' "$pfile"
            sed -i '/persist.brightness.apollo/d' "$pfile"
            sed -i '/ro.display.brightness.hbm_xs/d' "$pfile"
            sed -i '/ro.display.brightness.mode.exp.per_20/d' "$pfile"
            # Strip all HDR properties
            sed -i '/persist.sys.feature.localhdr/d' "$pfile"
            sed -i '/persist.sys.feature.uhdr/d' "$pfile"
            sed -i '/persist.sys.feature.support.edrlistener/d' "$pfile"
            # Fix curve name from powersaving to default
            sed -i 's/ro.display.brightness.curve.name=powersaving/ro.display.brightness.curve.name=default/g' "$pfile"
        fi
    done

    # Strip 4x volume and pin task from extension XMLs
    sed -i '/oplus.software.audio.super_volume_4x/d' build/portrom/images/my_product/etc/extension/*.xml 2>/dev/null
    sed -i '/oplus.software.systemui.pin_task/d' build/portrom/images/my_product/etc/extension/*.xml 2>/dev/null
    sed -i '/oplus.software.display.enhance_brightness_with_uidimming/d' build/portrom/images/my_product/etc/extension/*.xml 2>/dev/null

    # Remove donor-only panel brightness curves absent from baserom so samsung1024.xml is not shadowed
    for donor_disp_cfg in \
        display_brightness_config_P_3.xml \
        multimedia_display_brightness_config.xml \
        display_apollo_list_AA634_P_3_A0036_dsc_cmd_mode_panel.xml \
        display_brightness_app_list.xml \
        p_3_a0036_sensor_lock.xml; do
        if [[ ! -f "build/baserom/images/my_product/vendor/etc/${donor_disp_cfg}" ]]; then
            rm -rf "build/portrom/images/my_product/vendor/etc/${donor_disp_cfg}"
        fi
    done

    # Rescale display_brightness_config_samsung1024.xml to 2047 normal / 4095 HBM (min=15)
    if [[ -f build/portrom/images/my_product/vendor/etc/display_brightness_config_samsung1024.xml ]]; then
        python3 - << 'PYEOF_2047'
import xml.etree.ElementTree as ET
from pathlib import Path

dst_xml = Path("build/portrom/images/my_product/vendor/etc/display_brightness_config_samsung1024.xml")
src_xml = Path("build/baserom/images/my_product/vendor/etc/display_brightness_config_samsung1024.xml")
if not src_xml.exists():
    src_xml = dst_xml

tree = ET.parse(src_xml)
bt = tree.getroot().find(".//brightness_table")
if bt is not None and len(bt.findall("level")) > 4096:
    kernel_map = {}
    for elem in bt.findall("level"):
        parts = elem.text.strip().split(",")
        k = int(parts[1])
        if k not in kernel_map:
            kernel_map[k] = (float(parts[2]), float(parts[3]))
    known_ks = sorted(kernel_map.keys())
    full_entries = []
    for k in range(4096):
        if k in kernel_map:
            nit, gamma = kernel_map[k]
        else:
            lo = max(x for x in known_ks if x < k)
            hi = min(x for x in known_ks if x > k)
            t = (k - lo) / (hi - lo)
            nit = kernel_map[lo][0] + t * (kernel_map[hi][0] - kernel_map[lo][0])
            gamma = kernel_map[lo][1] + t * (kernel_map[hi][1] - kernel_map[lo][1])
        full_entries.append(f"    <level>{k},{k},{nit:.7g},{gamma:.6g}</level>")
    header = """<?xml version="1.0" encoding="UTF-8"?>
<root>
    <!-- add for RUS brightness configurations. -->
    <version>20220810</version>

    <!-- add for lux tables mode.  -->
    <lux_table_mode>8</lux_table_mode>

    <!-- add for hbm lux tables mode.  -->
    <hbm_lux_table_mode>8</hbm_lux_table_mode>

    <!-- add for brightness level of nit look up tables.  -->
    <brightness_table max="2047" min="15">
"""
    dst_xml.write_text(header + "\n".join(full_entries) + "\n</brightness_table>\n</root>\n")
PYEOF_2047
    fi

    # Inject verified 2047-level display brightness mapping & usehwc=1
    if [[ -f build/portrom/images/my_product/build.prop ]]; then
        sed -i -E '/^(ro\.oplus\.display\.brightness\.(xs|ys|hbm_ys|default_brightness|normal_max_brightness|max_brightness|normal_min_brightness|min_light_in_dnm|remap|min_settings\.rm)|ro\.display\.brightness\.(brightness\.mode|new\.animation|mode\.exp\.per_20|curve\.name)|persist\.brightness\.apollo\.usehwc|persist\.sys\.oplus\.anim_level|ro\.oplus\.anim_level|persist\.sys\.oplus\.anim\.lv|ro\.oplus\.anim\.lv|persist\.sys\.oplus\.systemui\.dynamic_blur|ro\.oplus\.systemui\.dynamic_blur)=/d' build/portrom/images/my_product/build.prop
        cat << 'EOF_BRIGHTNESS' >> build/portrom/images/my_product/build.prop

# Verified 2047-level Brightness Mapping (min=15, max=2047, HBM=4095)
persist.brightness.apollo.usehwc=1
ro.display.brightness.brightness.mode=1
ro.display.brightness.new.animation=1
ro.oplus.display.brightness.normal_min_brightness=15
ro.oplus.display.brightness.normal_max_brightness=2047
ro.oplus.display.brightness.default_brightness=1024
ro.display.brightness.mode.exp.per_20=410
ro.oplus.display.brightness.min_settings.rm=1,1,25,15.0,2.5#0
persist.sys.oplus.anim_level=2
persist.sys.oplus.upgrade_anim_level=2
ro.oplus.anim_level=2
persist.sys.oplus.anim.lv=2
ro.oplus.anim.lv=2
persist.sys.oplus.systemui.dynamic_blur=true
ro.oplus.systemui.dynamic_blur=true
persist.sys.oplus.gpu_panel.disable=true
persist.vendor.qspm.enable=false

# Flagship Gaussian Blur & Luminous Engine (v3.2)
ro.oplus.gaussianlevel=3
ro.launcher.blur.appLaunch=1
persist.sys.oplus.material_blur_switch=true
persist.sys.oplus.blur=true
persist.sys.oplus.blur.enabled=true
persist.sys.oplus.ui.blur=true
persist.sys.oneplus.blur.enabled=1
persist.sys.launcher.blur.support=true
persist.sys.oplus.background.blur.enable=true
persist.sys.oplus.wallpaper.blur.enable=true
oplus.camera.cross.window.blur.support=true
persist.sys.oplus.render.engine.quality=2
debug.hwui.use_hint_manager=true
debug.hwui.skip_empty_damage=true
debug.hwui.use_partial_updates=true
persist.vendor.touchboost.enable=true
persist.sys.touch.smoothness=1
persist.oplus.multimedia.smoother=1
persist.vendor.perf.iop_v3.enable=true
persist.vendor.perf.scroll_opt=true
persist.vendor.perf.gestureflingboost.enable=true

# Sleep, Fast Doze & Telemetry Suppression
persist.sys.assert.panic=false
persist.sys.oplus.radiolog=0
persist.sys.oidt.enable=0
persist.sys.cameramonitor.enable=0
persist.sys.oplus.camera.monitor.disable=1
persist.sys.oplus.smart_standby=1
persist.sys.oplus.energy.opt=1
EOF_BRIGHTNESS
    fi

    # -------------------------------------------------------------
    # 1. SM8250 3-Cluster Power Profile (Fixes OStats CpuCalc Crashes & Battery Capacity)
    # -------------------------------------------------------------
    target_power_profile=""
    if [[ -f "devices/${base_product_device}/power_profile.xml" ]]; then
        target_power_profile="devices/${base_product_device}/power_profile.xml"
    elif [[ -f "devices/common/power_profile_sm8250.xml" ]]; then
        target_power_profile="devices/common/power_profile_sm8250.xml"
    fi

    if [[ -n "$target_power_profile" ]]; then
        blue "Deploying SM8250 3-cluster (4+3+1) power profile..."
        mkdir -p build/portrom/images/my_product/etc/power_profile
        cp -rf "$target_power_profile" build/portrom/images/my_product/etc/power_profile/power_profile.xml
        for pxml in build/portrom/images/my_product/cust/*/etc/power_profile/power_profile.xml; do
            if [[ -f "$pxml" ]]; then
                cp -rf "$target_power_profile" "$pxml"
            fi
        done
    fi

    # -------------------------------------------------------------
    # 1.1 Latest Dolby AudioEffectCenter Deployment
    # -------------------------------------------------------------
    if [[ -d "devices/common/AudioEffectCenter" && -d "build/portrom/images/my_product/app" ]]; then
        blue "Deploying latest Dolby AudioEffectCenter..."
        rm -rf build/portrom/images/my_product/app/AudioEffectCenter
        cp -rf devices/common/AudioEffectCenter build/portrom/images/my_product/app/
        rm -rf build/portrom/images/my_product/app/AudioEffectCenter/oat
        if [[ -f "build/portrom/images/my_product/build.prop" ]]; then
            sed -i 's/ro.vendor.dolby.dax.version=.*/ro.vendor.dolby.dax.version=DAX3_3.8.5.20_r1/g' build/portrom/images/my_product/build.prop
        fi
    fi

    # -------------------------------------------------------------
    # 2. Nuke com.oplus.subsys (SubsystemApp) to stop 16-thread binder starvation
    # -------------------------------------------------------------
    if [[ -d "build/portrom/images/system_ext/app/SubsystemApp" ]]; then
        blue "Nuking SubsystemApp to prevent binder starvation..."
        rm -rf build/portrom/images/system_ext/app/SubsystemApp
        if [[ -f build/portrom/images/config/system_ext_fs_config ]]; then
            sed -i '/SubsystemApp/d' build/portrom/images/config/system_ext_fs_config
        fi
    fi

    # -------------------------------------------------------------
    # 2.1 Nuke OPlus Telemetry, Logging & Diagnostic daemons (LogKit, QualityProtect, PowerMonitor)
    # -------------------------------------------------------------
    for deapp in OplusLogKit LogKit OplusQualityProtect PowerMonitor; do
        for ppart in my_product system_ext product system; do
            for subdir in app priv-app; do
                if [[ -d "build/portrom/images/${ppart}/${subdir}/${deapp}" ]]; then
                    blue "Nuking background telemetry app ${ppart}/${subdir}/${deapp}..."
                    rm -rf "build/portrom/images/${ppart}/${subdir}/${deapp}"
                    if [[ -f "build/portrom/images/config/${ppart}_fs_config" ]]; then
                        sed -i "/${deapp}/d" "build/portrom/images/config/${ppart}_fs_config"
                    fi
                fi
            done
        done
    done

    # -------------------------------------------------------------
    # 2.1b Remove Google Messages (prefer native ColorOS Stock Mms)
    # -------------------------------------------------------------
    for ppart in my_product product system system_ext; do
        for subdir in app priv-app; do
            if [[ -d "build/portrom/images/${ppart}/${subdir}/Messages" ]]; then
                blue "Removing Google Messages in favor of ColorOS Stock Mms (${ppart}/${subdir})..."
                rm -rf "build/portrom/images/${ppart}/${subdir}/Messages"
                if [[ -f "build/portrom/images/config/${ppart}_fs_config" ]]; then
                    sed -i "/${subdir}\/Messages/d" "build/portrom/images/config/${ppart}_fs_config"
                fi
            fi
        done
    done

    # -------------------------------------------------------------
    # 2.2 Unconditional XEU Toolbox & Init Smoothness / Telemetry Nuke Init Script
    # -------------------------------------------------------------
    if [[ -f "devices/common/xeutoolbox.zip" && -d "build/portrom/images/system_ext" ]]; then
        blue "Deploying XEU Toolbox & smoothness/Fast Doze init script..."
        unzip -qo "devices/common/xeutoolbox.zip" -d "build/portrom/images/"
        chmod 755 build/portrom/images/system_ext/xbin/resetprop 2>/dev/null || true
        chmod 755 build/portrom/images/system_ext/xbin/xeu_toolbox 2>/dev/null || true
        chmod 644 build/portrom/images/system_ext/etc/init/init.xeu.ext.rc 2>/dev/null || true
        if [[ -f build/portrom/images/system_ext/etc/init/init.xeu.ext.rc ]]; then
            # Run display/touch latency props before SurfaceFlinger & system_server start
            python3 - << 'EOF_XEU_TOUCH'
p = "build/portrom/images/system_ext/etc/init/init.xeu.ext.rc"
txt = open(p, encoding="utf-8").read()
early = (
    "# Early Touch/Display Latency Fixes (must run before SurfaceFlinger & system_server)\n"
    "on post-fs\n"
    "    setprop sys.input.resample.latency 0\n"
    "    setprop debug.sf.skip_dolphin true\n"
    "    setprop debug.sf.enable_gl_backpressure 0\n"
    "    setprop debug.ime.lowerfps.allow false\n\n"
)
if "on post-fs\n" not in txt:
    txt = early + txt
if "resetprop sys.input.resample.latency 0" not in txt:
    txt = txt.rstrip() + "\n    # Ensure input resample latency stays 0\n    exec u:r:init:s0 root root -- /system_ext/xbin/resetprop sys.input.resample.latency 0\n"
# Remove AOSP neverallow-blocked init binder calls (pm/settings/cmd cannot find Java services from u:r:init:s0)
blocked_prefixes = (
    "    exec u:r:init:s0 root root -- /system/bin/settings ",
    "    exec u:r:init:s0 root root -- /system/bin/pm disable-user ",
    "    exec u:r:init:s0 root root -- /system/bin/cmd role ",
)
txt = "\n".join(line for line in txt.splitlines() if not line.startswith(blocked_prefixes)) + "\n"
open(p, "w", encoding="utf-8").write(txt)
EOF_XEU_TOUCH
        fi

        for _xeu_fc in build/portrom/images/config/system_ext_file_contexts build/portrom/images/system_ext/etc/selinux/system_ext_file_contexts; do
            if [[ -f "${_xeu_fc}" ]]; then
                sed -i 's|u:object_r:xeu_toolbox_exec:s0|u:object_r:toolbox_exec:s0|g' "${_xeu_fc}"
                grep -q "init\\.xeu\\.ext\\.rc" "${_xeu_fc}" || echo "/system_ext/etc/init/init\\.xeu\\.ext\\.rc  u:object_r:system_file:s0" >> "${_xeu_fc}"
                grep -q "/system_ext/xbin/resetprop" "${_xeu_fc}" || echo "/system_ext/xbin/resetprop  u:object_r:toolbox_exec:s0" >> "${_xeu_fc}"
                grep -q "/system_ext/xbin/xeu_toolbox" "${_xeu_fc}" || echo "/system_ext/xbin/xeu_toolbox  u:object_r:toolbox_exec:s0" >> "${_xeu_fc}"
            fi
        done
    fi

    # Remove libdolphin.so completely so neither SurfaceFlinger nor app libgui/libinput can load Dolphin
    rm -f build/portrom/images/system_ext/lib64/libdolphin.so build/portrom/images/system_ext/lib/libdolphin.so
    if [[ -f build/portrom/images/config/system_ext_fs_config ]]; then
        sed -i '/libdolphin\.so/d' build/portrom/images/config/system_ext_fs_config
    fi
    if [[ -f build/portrom/images/config/system_ext_file_contexts ]]; then
        sed -i '/libdolphin\\\.so/d' build/portrom/images/config/system_ext_file_contexts
    fi

    # Also set touch/Dolphin/IME props in system_ext/etc/build.prop so init loads them before SurfaceFlinger
    _port::apply_touch_dolphin_props "build/portrom/images/system_ext/etc/build.prop"

    # -------------------------------------------------------------
    # 2.3 Fix Incoming SMS Reception on ColorOS 17 (disable modem poweron optimization)
    # -------------------------------------------------------------
    if [[ -f "build/portrom/images/system_ext/etc/build.prop" ]]; then
        blue "Fixing ColorOS 17 incoming SMS reception (persist.vendor.radio.poweron_opt=0)..."
        sed -i 's/persist.vendor.radio.poweron_opt=1/persist.vendor.radio.poweron_opt=0/g' build/portrom/images/system_ext/etc/build.prop
    fi

    # -------------------------------------------------------------
    # 3. SM8250 Dex2oat64 8-Core & Cortex-A77 Build Properties
    # -------------------------------------------------------------
    if [[ -f build/portrom/images/system/system/build.prop ]]; then
        if ! grep -q "dalvik.vm.boot-dex2oat-threads=8" build/portrom/images/system/system/build.prop; then
            blue "Configuring SM8250 Dex2oat64 multi-core compilation props..."
            cat << 'EOF_DEX2OAT' >> build/portrom/images/system/system/build.prop

# SM8250 Dex2oat64 Multi-Core & Cortex-A77 Optimizations
dalvik.vm.dex2oat64.enabled=true
dalvik.vm.isa.arm64.variant=cortex-a77
dalvik.vm.isa.arm64.features=default
dalvik.vm.boot-dex2oat-threads=8
dalvik.vm.boot-dex2oat-cpu-set=0,1,2,3,4,5,6,7
dalvik.vm.image-dex2oat-threads=8
dalvik.vm.image-dex2oat-cpu-set=0,1,2,3,4,5,6,7
dalvik.vm.dex2oat-threads=6
dalvik.vm.dex2oat-cpu-set=0,1,2,3,4,5
dalvik.vm.background-dex2oat-threads=2
dalvik.vm.background-dex2oat-cpu-set=0,1
pm.dexopt.first-boot=speed-profile
pm.dexopt.boot-after-ota=speed-profile
pm.dexopt.install=speed-profile
pm.dexopt.bg-dexopt=speed-profile
dalvik.vm.systemuicompilerfilter=speed
pm.dexopt.systemui=speed
EOF_DEX2OAT
        fi
    fi

    blue "Configuring GT Neo 3T flashlight brightness service..."
    mkdir -p build/portrom/images/system_ext/etc/init
    cat << 'EOF_TORCH_RC' > build/portrom/images/system_ext/etc/init/init.torch_slider.rc
on boot
    chmod 0666 /sys/class/leds/led:torch_0/brightness
    chmod 0666 /sys/class/leds/led:torch_1/brightness
    chmod 0666 /sys/devices/platform/soc/c440000.qcom,spmi/spmi-0/spmi0-05/c440000.qcom,spmi:qcom,pm8150l@5:qcom,leds@d300/leds/led:torch_0/brightness
    chmod 0666 /sys/devices/platform/soc/c440000.qcom,spmi/spmi-0/spmi0-05/c440000.qcom,spmi:qcom,pm8150l@5:qcom,leds@d300/leds/led:torch_1/brightness

on property:sys.boot_completed=1
    chmod 0666 /sys/class/leds/led:torch_0/brightness
    chmod 0666 /sys/class/leds/led:torch_1/brightness
    chmod 0666 /sys/devices/platform/soc/c440000.qcom,spmi/spmi-0/spmi0-05/c440000.qcom,spmi:qcom,pm8150l@5:qcom,leds@d300/leds/led:torch_0/brightness
    chmod 0666 /sys/devices/platform/soc/c440000.qcom,spmi/spmi-0/spmi0-05/c440000.qcom,spmi:qcom,pm8150l@5:qcom,leds@d300/leds/led:torch_1/brightness

on property:persist.sys.torch.level=*
    exec u:r:init:s0 root root -- /system/bin/sh -c "echo ${persist.sys.torch.level} > /sys/class/leds/led:torch_0/brightness; echo ${persist.sys.torch.level} > /sys/class/leds/led:torch_1/brightness"
    write /sys/class/leds/led:torch_0/brightness ${persist.sys.torch.level}
    write /sys/class/leds/led:torch_1/brightness ${persist.sys.torch.level}
    write /sys/devices/platform/soc/c440000.qcom,spmi/spmi-0/spmi0-05/c440000.qcom,spmi:qcom,pm8150l@5:qcom,leds@d300/leds/led:torch_0/brightness ${persist.sys.torch.level}
    write /sys/devices/platform/soc/c440000.qcom,spmi/spmi-0/spmi0-05/c440000.qcom,spmi:qcom,pm8150l@5:qcom,leds@d300/leds/led:torch_1/brightness ${persist.sys.torch.level}

EOF_TORCH_RC
    if [[ -f build/portrom/images/config/system_ext_fs_config ]] && ! grep -q 'init.torch_slider.rc' build/portrom/images/config/system_ext_fs_config; then
        echo 'system_ext/etc/init/init.torch_slider.rc 0 0 0644' >> build/portrom/images/config/system_ext_fs_config
    fi
fi

if [[ ${port_android_version} == 16 || ${port_android_version} == 17 ]] && [[ ${base_android_version} -lt 15 ]];then
    rm -rf build/portrom/images/system_ext/priv-app/com.qualcomm.location
    #remove_feature "oplus.software.display.dcbacklight_support" force
if ensure_resource_available "devices/common/nfc_fix_a16_v2.zip"; then
    rm -rf build/portrom/images/system/system/priv-app/NfcNci/*
    unzip -o devices/common/nfc_fix_a16_v2.zip -d ${work_dir}/build/portrom/images/
fi
    if ensure_resource_available "devices/common/wifi_fix_a16.zip" && [[ $regionmark == "CN" ]];then
    unzip -o devices/common/wifi_fix_a16.zip -d ${work_dir}/build/portrom/images/
    rm -rf build/portrom/images/system/system/apex/com.google.android.wifi*.apex
    fi
    if [[ ${port_oplusrom_version} == "16.0.1" ]] && [[ $regionmark != "CN" ]] ;then
        if ensure_resource_available "devices/common/oos_1601_fix.zip"; then
            unzip -o devices/common/oos_1601_fix.zip -d build/portrom/images/
        fi
    fi

# (power_profile moved to unconditional device block below)

    #camera fix
    echo "vendor.audio.c2.preferred=true" >> build/portrom/images/vendor/build.prop
    echo "vendor.audio.hdr.record.enable=false" >> build/portrom/images/vendor/build.prop



    # Qualcomm SM8250 VoLTE & IMS Telephony fix:
    if [[ -d build/baserom/images/system_ext/app/imssettings && -d build/portrom/images/system_ext/app ]]; then
        cp -rf build/baserom/images/system_ext/app/imssettings build/portrom/images/system_ext/app/
    fi
    if [[ -d build/baserom/images/system_ext/app/ImsRcsService && -d build/portrom/images/system_ext/app ]]; then
        cp -rf build/baserom/images/system_ext/app/ImsRcsService build/portrom/images/system_ext/app/
    fi
    if [[ -d build/baserom/images/system_ext/app/uceShimService && -d build/portrom/images/system_ext/app ]]; then
        cp -rf build/baserom/images/system_ext/app/uceShimService build/portrom/images/system_ext/app/
    fi
    if [[ -f build/baserom/images/system_ext/etc/permissions/vendor.qti.ims.rcsservice.xml && -d build/portrom/images/system_ext/etc/permissions ]]; then
        cp -f build/baserom/images/system_ext/etc/permissions/vendor.qti.ims.rcsservice.xml build/portrom/images/system_ext/etc/permissions/
    fi
    if [[ -f build/baserom/images/system_ext/lib64/libimscamera_jni.so && -d build/portrom/images/system_ext/lib64 ]]; then
        cp -f build/baserom/images/system_ext/lib64/libimscamera_jni.so build/portrom/images/system_ext/lib64/
    fi
    if [[ -f devices/common/ims-hidl-android17.apk ]]; then
        mkdir -p build/portrom/images/system_ext/priv-app/ims
        cp -fp devices/common/ims-hidl-android17.apk build/portrom/images/system_ext/priv-app/ims/ims.apk
        rm -rf build/portrom/images/system_ext/priv-app/ims/oat
    elif [[ -d build/baserom/images/system_ext/priv-app/ims && -d build/portrom/images/system_ext/priv-app ]]; then
        cp -rf build/baserom/images/system_ext/priv-app/ims build/portrom/images/system_ext/priv-app/
    fi

    # OSense background swap thrashing fix (reduce standby battery drain & direct reclaim freeze):
    if [[ -f build/portrom/images/my_stock/etc/extension/sys_osense_memory_config.xml ]]; then
        sed -i 's/<item name="swap\.switch" type="bool" value="true"\/>/<item name="swap\.switch" type="bool" value="false"\/>/g' build/portrom/images/my_stock/etc/extension/sys_osense_memory_config.xml
        sed -i 's/<item name="swap\.nandSwitch" type="bool" value="true"\/>/<item name="swap\.nandSwitch" type="bool" value="false"\/>/g' build/portrom/images/my_stock/etc/extension/sys_osense_memory_config.xml
        blue "Optimized OSense memory policy: disabled idle swap thrashing"
    fi

    # ColorOS Athena RAM & Background process clamping:
    for athena_cfg in "${work_dir}/build/portrom/images/my_product/etc/extension/feature_com.coloros.athena.xml" "${work_dir}/build/baserom/images/my_product/etc/extension/feature_com.coloros.athena.xml"; do
        if [[ -f "${athena_cfg}" ]]; then
            sed -i 's/12|64-8|48-6|32/12|64-8|48-6|22/g' "${athena_cfg}"
            blue "Optimized Athena RAM pool: clamped 6GB tier to 22 cached processes"
        fi
    done

    # Google Hotword Enrollment crash fix:
    if [[ -d build/portrom/images/my_product/etc/permissions ]]; then
        ln -sf /system/etc/permissions/com.android.hotwordenrollment.common.util.xml build/portrom/images/my_product/etc/permissions/com.android.hotwordenrollment.common.util.xml 2>/dev/null || true
    fi
    if [[ -f build/portrom/images/system/system/etc/init/hw/init.rc ]]; then
        # Blur & compositor smoothness: pin SurfaceFlinger, display, and window frames to Big/Prime cores (4-7)
        sed -i 's#copy /dev/cpuset/cpus /dev/cpuset/display/cpus#write /dev/cpuset/display/cpus 4-7#g' build/portrom/images/system/system/etc/init/hw/init.rc
        sed -i 's#copy /dev/cpuset/cpus /dev/cpuset/sf/cpus#write /dev/cpuset/sf/cpus 4-7#g' build/portrom/images/system/system/etc/init/hw/init.rc
        sed -i 's#copy /dev/cpuset/cpus /dev/cpuset/foreground_window/cpus#write /dev/cpuset/foreground_window/cpus 4-7#g' build/portrom/images/system/system/etc/init/hw/init.rc
        # Standby power & EAS: foreground keeps full 0-7 access for EAS scaling; restrict throttled tasks to Little cores (0-3)
        sed -i 's#copy /dev/cpuset/cpus /dev/cpuset/restricted/cpus#write /dev/cpuset/restricted/cpus 0-3#g' build/portrom/images/system/system/etc/init/hw/init.rc
    fi
    if [[ $base_product_device == "OP4E3F" ]];then
        # Fix Find X3 Pro brightness
        sed -i "/ro.oplus.display.brightness.apollo*/d" build/portrom/images/my_product/build.prop
        sed -i "/persist.brightness.apollo/d" build/portrom/images/my_product/build.prop
        rm -rf build/portrom/images/my_product/vendor/etc/display_apollo_list.xml
    fi
fi

# Patch vendor file-contexts used both at runtime and by mkfs.erofs.  The
# helper a17_patch_vendor_context_file() lives in functions.sh and is also
# re-applied inside _port::repack_partition before mkfs.erofs consumes it.

# Android 17 + legacy vendor post-boot compatibility fixes.
# 1. Restore the 30.0 SELinux compatibility mapping needed by first-stage init
#    when an Android 11 vendor (SM8250/SM8350) is combined with A17 system.
# 2. Allow renameat2 in qspm seccomp policy so qspmhal does not die with SIGSYS.
# 3. Bridge the legacy /vendor/ueventd.rc through /vendor/etc/ueventd.rc,
#    which is imported by the Android 17 platform ueventd rules.
# 4. Keep the A17 Wi-Fi APEX and set config_wifiChannelUtilizationOverrideEnabled
#    to true in the Oplus Wi-Fi RRO, avoiding the radioStats NPE.
# 5. Label vendor overlays and /dev/ion for enforcing-mode Android 17 policy.
if [[ ${port_android_version} == 17 ]];then
    blue "Android 17 compatibility fixes"
    mkdir -p build/diagnostics/a17-compat/originals

    # SELinux 30.0 mapping: only copy from trusted assets, never rename the
    # Android 17 31.0 mapping to 30.0.
    selinux_map_source="${PORT_SELINUX_MAP_SOURCE:-devices/common/selinux_mapping/android11_vendor}"
    if [[ ! -d ${selinux_map_source}/system ]];then
        error "Missing trusted SELinux 30.0 mapping source: ${selinux_map_source}"
        exit 1
    fi
    for map_part in system system_ext product;do
        source_map_dir="${selinux_map_source}/${map_part}"
        case ${map_part} in
            system) target_map_dir="build/portrom/images/system/system/etc/selinux/mapping" ;;
            system_ext|product) target_map_dir="build/portrom/images/${map_part}/etc/selinux/mapping" ;;
        esac
        mkdir -p "${target_map_dir}"
        for map_file in 30.0.cil 30.0.compat.cil;do
            source_map_file="${source_map_dir}/${map_file}"
            target_map_file="${target_map_dir}/${map_file}"
            [[ ${map_part} != "system" && ${map_file} == "30.0.compat.cil" ]] && continue
            if [[ -s "${target_map_file}" ]] && grep -Eq '^\((type|typeattribute|typeattributeset|expandtypeattribute|roletype|allow|neverallow)[[:space:]]' "${target_map_file}";then
                blue "Keeping existing valid ${map_part}/${map_file}"
                continue
            fi
            if [[ ! -f "${source_map_file}" ]] || ! grep -Eq '^\((type|typeattribute|typeattributeset|expandtypeattribute|roletype|allow|neverallow)[[:space:]]' "${source_map_file}";then
                error "Invalid SELinux mapping source: ${source_map_file}"
                exit 1
            fi
            [[ -f "${target_map_file}" ]] && cp -p "${target_map_file}" "build/diagnostics/a17-compat/originals/${map_part}-${map_file}"
            cp -p "${source_map_file}" "${target_map_file}"
            green "Installed ${map_part}/${map_file}"
        done
    done

    # ueventd compatibility: Android 17's system/etc/ueventd.rc imports
    # /vendor/etc/ueventd.rc, while the Android 11 SM8250 vendor keeps the
    # actual rules at /vendor/ueventd.rc.  Without this bridge, the legacy
    # device-node permissions and firmware_directories rules are skipped.
    a17_vendor_ueventd_legacy="build/portrom/images/vendor/ueventd.rc"
    a17_vendor_ueventd_compat="build/portrom/images/vendor/etc/ueventd.rc"
    if [[ -f "${a17_vendor_ueventd_legacy}" ]];then
        a17_install_ueventd=true
        if [[ -f "${a17_vendor_ueventd_compat}" ]];then
            if grep -Eq '^[[:space:]]*import[[:space:]]+/vendor/ueventd\.rc[[:space:]]*$' "${a17_vendor_ueventd_compat}";then
                a17_install_ueventd=false
                green "Vendor ueventd compatibility bridge already exists"
            else
                a17_vendor_ueventd_size=$(wc -c < "${a17_vendor_ueventd_compat}")
                # Do not replace a complete modern vendor ueventd file.  Only
                # replace the old empty/short stub with the import bridge.
                if [[ ${a17_vendor_ueventd_size} -gt 1024 ]];then
                    a17_install_ueventd=false
                    yellow "Keeping existing complete vendor/etc/ueventd.rc (${a17_vendor_ueventd_size} bytes)"
                fi
            fi
        fi
        if [[ ${a17_install_ueventd} == true ]];then
            a17_ueventd_backup="build/diagnostics/a17-compat/originals/vendor-ueventd.rc"
            [[ -f "${a17_vendor_ueventd_compat}" && -f "${a17_ueventd_backup}" ]] || \
                { [[ -f "${a17_vendor_ueventd_compat}" ]] && cp -p "${a17_vendor_ueventd_compat}" "${a17_ueventd_backup}"; }
            mkdir -p "$(dirname "${a17_vendor_ueventd_compat}")"
            printf '%s\n' \
                '# Android 17 reads vendor uevent rules from /vendor/etc/ueventd.rc.' \
                '# Import the legacy vendor layout used by this Android 11 device image.' \
                'import /vendor/ueventd.rc' > "${a17_vendor_ueventd_compat}"
            chmod 0644 "${a17_vendor_ueventd_compat}"
            if ! grep -Eq '^import /vendor/ueventd\.rc$' "${a17_vendor_ueventd_compat}";then
                error "Failed to install vendor ueventd compatibility bridge"
                exit 1
            fi
            green "Added vendor/etc/ueventd.rc -> /vendor/ueventd.rc compatibility bridge"
        fi
    else
        yellow "Legacy vendor/ueventd.rc is missing; skipping the ueventd bridge"
    fi

    # SELinux file contexts: the generated vendor config is consumed by
    # mkfs.erofs, while the runtime copy is used by restorecon/servicemanager.
    a17_vendor_contexts="build/portrom/images/config/vendor_file_contexts"
    a17_vendor_runtime_contexts="build/portrom/images/vendor/etc/selinux/vendor_file_contexts"
    if [[ ! -f "${a17_vendor_contexts}" ]];then
        error "vendor_file_contexts is missing; cannot fix Android 17 SELinux labels"
        exit 1
    fi
    if ! a17_patch_vendor_context_file "${a17_vendor_contexts}" \
        "build/diagnostics/a17-compat/originals/vendor-file-contexts";then
        error "Failed to patch vendor_file_contexts"
        exit 1
    fi
    if [[ -f "${a17_vendor_runtime_contexts}" ]];then
        if ! a17_patch_vendor_context_file "${a17_vendor_runtime_contexts}" \
            "build/diagnostics/a17-compat/originals/vendor-runtime-file-contexts";then
            error "Failed to patch runtime vendor_file_contexts"
            exit 1
        fi
    else
        yellow "Runtime vendor_file_contexts is absent; skipping runtime label patch"
    fi

    # qspm seccomp: add renameat2 after the existing renameat rule (or at end).
    qspm_policy="build/portrom/images/vendor/etc/seccomp_policy/qspm.policy"
    if [[ -f "${qspm_policy}" ]];then
        [[ -f build/diagnostics/a17-compat/originals/qspm.policy ]] || cp -p "${qspm_policy}" build/diagnostics/a17-compat/originals/qspm.policy
        if ! grep -qxF "renameat2: 1" "${qspm_policy}";then
            if grep -qxF "renameat: 1" "${qspm_policy}";then
                sed -i '/^renameat: 1$/a renameat2: 1' "${qspm_policy}"
            else
                echo "renameat2: 1" >> "${qspm_policy}"
            fi
        fi
        [[ $(grep -cFx "renameat2: 1" "${qspm_policy}") -eq 1 ]] || { error "Invalid renameat2 rule count in qspm.policy"; exit 1; }
        green "qspm allows renameat2"
    else
        yellow "qspm.policy not found; skipping qspm fix"
    fi

    # Wi-Fi RRO: rebuild only when both framework resources and the RRO exist.
    wifi_rro="build/portrom/images/system_ext/overlay/OplusWifiResource.apk"
    framework_res="build/portrom/images/system/system/framework/framework-res.apk"
    oplus_framework_res="build/portrom/images/system_ext/framework/oplus-framework-res.apk"
    if [[ -f "${wifi_rro}" ]] && [[ -f "${framework_res}" ]] && [[ -f "${oplus_framework_res}" ]];then
        [[ -f build/diagnostics/a17-compat/originals/OplusWifiResource.apk ]] || cp -p "${wifi_rro}" build/diagnostics/a17-compat/originals/OplusWifiResource.apk
        if otatools/bin/aapt2 dump resources "${wifi_rro}" 2>/dev/null | awk '/bool\/config_wifiChannelUtilizationOverrideEnabled/{seen=1;next} seen && /^[[:space:]]*resource /{exit} seen && /^[[:space:]]*\(\)[[:space:]]+true[[:space:]]*$/{found=1;exit} END{exit(found?0:1)}';then
            blue "OplusWifiResource.apk already compatible"
        else
            a17_tmp=$(mktemp -d "${TMPDIR:-tmp}/a17-wifi.XXXXXX")
            mkdir -p "${a17_tmp}/framework"
            java -jar bin/apktool/apktool.jar if -p "${a17_tmp}/framework" "${framework_res}" || { error "Failed to install framework-res"; exit 1; }
            java -jar bin/apktool/apktool.jar if -p "${a17_tmp}/framework" "${oplus_framework_res}" || { error "Failed to install oplus-framework-res"; exit 1; }
            java -jar bin/apktool/apktool.jar d -f -p "${a17_tmp}/framework" -o "${a17_tmp}/OplusWifiResource" "${wifi_rro}" || { error "Failed to decode OplusWifiResource"; exit 1; }
            bool_file=$(grep -R -l --include="bools.xml" "config_wifiChannelUtilizationOverrideEnabled" "${a17_tmp}/OplusWifiResource/res" 2>/dev/null | head -n 1)
            [[ -n "${bool_file}" ]] || { error "RRO bool not found"; exit 1; }
            sed -E -i 's#(<bool[[:space:]]+name="config_wifiChannelUtilizationOverrideEnabled">)[^<]*(</bool>)#\1true\2#' "${bool_file}"
            grep -Eq '<bool[[:space:]]+name="config_wifiChannelUtilizationOverrideEnabled">true</bool>' "${bool_file}" || { error "Failed to set Wi-Fi bool"; exit 1; }
            java -jar bin/apktool/apktool.jar b -f -p "${a17_tmp}/framework" -o "${a17_tmp}/OplusWifiResource-unsigned.apk" "${a17_tmp}/OplusWifiResource" || { error "Failed to rebuild OplusWifiResource"; exit 1; }
            otatools/bin/apksigner sign --in "${a17_tmp}/OplusWifiResource-unsigned.apk" --out "${a17_tmp}/OplusWifiResource-signed.apk" --key otatools/key/testkey.pk8 --cert otatools/key/testkey.x509.pem --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true || { error "Failed to sign OplusWifiResource"; exit 1; }
            otatools/bin/apksigner verify --verbose "${a17_tmp}/OplusWifiResource-signed.apk" || { error "Signature verification failed"; exit 1; }
            cp -p "${a17_tmp}/OplusWifiResource-signed.apk" "${wifi_rro}"
            green "OplusWifiResource.apk rebuilt and signed"
            rm -rf "${a17_tmp}"
        fi
    else
        yellow "Missing RRO or framework resources; skipping Wi-Fi RRO fix"
    fi
fi

if ensure_resource_available "devices/common/hdr_fix.zip" && [[ $base_android_version -le 14 ]];then
    unzip -o devices/common/hdr_fix.zip -d build/portrom/images/
    # (uhdr removed)
fi


# Custom device overlays


# Place partition-structured files under devices/<device_code>/overlay/ to override targets.

if [[ -d "devices/common/overlay" ]]; then
    cp -rfv  devices/common/overlay/* build/portrom/images/
fi

if [[ -d "devices/${base_product_device}/overlay" ]]; then
    cp -rfv  devices/${base_product_device}/overlay/* build/portrom/images/
else
    yellow "devices/${base_product_device}/overlay not found" 
fi

if ensure_resource_available "devices/${base_product_device}/odm_selinux_fix_a16.zip" && [[ $port_android_version == 16 || $port_android_version == 17 ]]; then
    unzip -o devices/${base_product_device}/odm_selinux_fix_a16.zip -d ${work_dir}/build/portrom/images/
fi

anykernel_device_dir="${work_dir}/devices/${base_product_device}"
_port::clear_anykernel_outputs "${anykernel_device_dir}" || exit 1

# Kernel integration is opt-in.  A stale boot_ksu/boot_noksu artifact from an
# earlier run must never be selected when enable_ksu is false.
if [[ "${enable_ksu}" == "true" ]]; then
    blue "Enabling KernelSU support..."
    mkdir -p "${work_dir}/tmp" "${anykernel_device_dir}" || exit 1
    rm -rf -- \
        "${work_dir}/tmp/anykernel" \
        "${work_dir}/tmp/anykernel-ksu" \
        "${work_dir}/tmp/anykernel-noksu"

    while IFS= read -r -d '' zip; do
        if unzip -l "${zip}" | grep -q "anykernel.sh"; then
            blue "Custom Kernel zip ${zip} detected [Anykernel]"
            anykernel_variant="$(_port::anykernel_variant_for_zip "${zip}")"
            if ! unzip -qo "${zip}" -d "${work_dir}/tmp/anykernel-${anykernel_variant}" > /dev/null 2>&1; then
                yellow "Failed to extract AnyKernel archive; skipping ${zip}"
                rm -rf -- "${work_dir}/tmp/anykernel-${anykernel_variant}"
            fi
        fi
    done < <(find "${work_dir}/devices/${base_product_device}/" -type f -name "*.zip" -print0)

    for anykernel_dir in \
        "${work_dir}/tmp/anykernel" \
        "${work_dir}/tmp/anykernel-ksu" \
        "${work_dir}/tmp/anykernel-noksu"; do
        if [[ -d "${anykernel_dir}" ]]; then
            blue "Start integrating custom kernel into boot.img"
            kernel_file=$(find "${anykernel_dir}" -type f -name "Image" -print -quit)
            dtb_file=$(find "${anykernel_dir}" -type f -name "dtb" -print -quit)
            dtbo_img=$(find "${anykernel_dir}" -type f -name "dtbo.img" -print -quit)
            if [[ -z "${kernel_file}" || ! -f "${kernel_file}" ]]; then
                yellow "AnyKernel archive has no Image; skipping kernel integration"
                rm -rf -- "${anykernel_dir}"
                continue
            fi
            if [[ "${anykernel_dir}" == *"-ksu" ]]; then
                [[ -f "${dtbo_img}" ]] && cp -f -- "${dtbo_img}" "${anykernel_device_dir}/dtbo_ksu.img"
                patch_kernel "${kernel_file}" "${dtb_file}" "boot_ksu.img"
                blue "New boot_ksu.img generated"
            elif [[ "${anykernel_dir}" == *"-noksu" ]]; then
                [[ -f "${dtbo_img}" ]] && cp -f -- "${dtbo_img}" "${anykernel_device_dir}/dtbo_noksu.img"
                patch_kernel "${kernel_file}" "${dtb_file}" "boot_noksu.img"
                blue "New boot_noksu.img generated"
            else
                [[ -f "${dtbo_img}" ]] && cp -f -- "${dtbo_img}" "${anykernel_device_dir}/dtbo_custom.img"
                patch_kernel "${kernel_file}" "${dtb_file}" "boot_custom.img"
                blue "New boot_custom.img generated"
            fi
        fi
        [[ -d "${anykernel_dir}" ]] && rm -rf -- "${anykernel_dir}"
    done

    # Determine the target image and KMI before invoking the modern KSU
    # helpers.  They perform their own unpack/repack checks and leave the
    # original image untouched on failure.
    ksu_target_img=""
    if [[ -f "${work_dir}/build/baserom/images/init_boot.img" ]]; then
        ksu_target_img="${work_dir}/build/baserom/images/init_boot.img"
    elif [[ -f "${work_dir}/build/baserom/images/boot.img" ]]; then
        ksu_target_img="${work_dir}/build/baserom/images/boot.img"
    elif [[ -f "${work_dir}/build/baserom/boot.img" ]]; then
        ksu_target_img="${work_dir}/build/baserom/boot.img"
    fi

    if [[ -z "${ksu_target_img}" ]]; then
        yellow "Neither init_boot.img nor boot.img found, skipping KSU patch"
    else
        if [[ -z "${kmi:-}" ]]; then
            kmi=""
            while IFS= read -r prop; do
                kernel_id=$(grep -E '^ro.build.kernel.id=' "${prop}" | cut -d= -f2)
                [[ -n "${kernel_id}" ]] && break
            done < <(find "${work_dir}/build/portrom/images" -type f -name "build.prop")
            kernel_major=$(printf '%s' "${kernel_id:-}" | grep -Eo '^[0-9]+\.[0-9]+' || true)
            case "${kernel_major}" in
                6.1)  kmi="android14-6.1" ;;
                6.6)  kmi="android15-6.6" ;;
                6.12) kmi="android16-6.12" ;;
            esac
        fi
        if [[ -z "${kmi}" ]] && analyze_kmi_from_boot "${ksu_target_img}"; then
            kmi="${PORT_KMI_RESULT:-}"
        fi
        if [[ -z "${kmi}" ]]; then
            yellow "Could not determine KMI version, skipping KSU patch"
        elif ! is_kmi_ksu_supported "${kmi}"; then
            yellow "KMI ${kmi} does not support KernelSU; skipping integration"
        elif prepare_ksu_assets "${kmi}" && apply_ksu_patch "${ksu_target_img}" "${kmi}"; then
            green "KernelSU integration successful"
            if [[ "${ksu_target_img}" == *"/init_boot.img" ]]; then
                cp -f -- "${ksu_target_img}" "${work_dir}/build/baserom/images/init_boot-kernelsu.img"
            fi
        else
            yellow "KSU assets or patch failed; skipping integration"
        fi
    fi
fi

# If an externally built, locally authorized TEE-simulator payload is present,
# materialize it before image repacking.  The public clone intentionally does
# not ship that binary payload; absent assets are a clean no-op.
if ! _port::stage_patch_teesim; then
    error "TEE simulator integration failed"
    exit 1
fi

# Apply the remaining Android 16/17 post-data compatibility fixes from the
# optimized pipeline while staying inside the remote monolithic flow.  This
# stage is intentionally placed after device overlays and before fspatch/
# contextpatch/repack so all generated metadata sees the final file tree.
if ! _port::stage_postdata_compat; then
    error "Android 16/17 post-data compatibility fixes failed"
    exit 1
fi

# Android 17 Qualcomm HIDL ports optionally use the common VNDK-30 IMS APK.
# The helper is gated by the extracted VINTF declarations and is a no-op when
# the release asset is unavailable or the target already exposes AIDL IMS.
if ! _port::patch_ims_stack_for_vndk30; then
    error "IMS compatibility patch failed"
    exit 1
fi

# Keep the platform-specific SELinux fixes in the same monolithic repack
# boundary. They are type-gated and no-op for unrelated devices; when a host
# secilc is available they also refresh the ODM precompiled policy blobs.
if ! _port::patch_performance_sepolicy; then
    error "Performance HAL SELinux fix failed"
    exit 1
fi
if ! _port::patch_display_panel_sepolicy; then
    error "Display panel SELinux fix failed"
    exit 1
fi
if ! _port::recompile_odm_precompiled_sepolicy; then
    error "ODM precompiled SELinux policy refresh failed"
    exit 1
fi

# Add EROFS mount entries to vendor fstab
# if [ ${pack_type} == "EROFS" ];then
#     yellow "Validating whether adding erofs mount points is needed."
#     if ! grep -q "erofs" build/portrom/images/vendor/etc/fstab.qcom ; then
#                for pname in system odm vendor product mi_ext system_ext; do
#                      sed -i "/\/${pname}[[:space:]]\+ext4/{p;s/ext4/erofs/;s/ro,barrier=1,discard/ro/;}" build/portrom/images/vendor/etc/fstab.qcom
#                      added_line=$(sed -n "/\/${pname}[[:space:]]\+erofs/p" build/portrom/images/vendor/etc/fstab.qcom)
#                     if [ -n "$added_line" ]; then
#                         yellow "Adding mount point $pname"
#                     else
#                         error "Failed to add mount point."
#                         exit 1
                        
#                     fi
#                 done
#     fi
# fi

# Disable userdata encryption if configured
# Use the already parsed, comment-safe configuration value instead of reading
# the file again with grep (which could accidentally match a commented line).
remove_data_encrypt="${remove_data_encryption}"
if [[ ${remove_data_encrypt} == "true" ]];then
    DECRYPTRD="-DECRYPTED"
    blue "Removing userdata encryption in fstab"
	while IFS= read -r -d '' fstab; do
		blue "Target: $fstab"
		sed -i "s/,fileencryption=aes-256-xts:aes-256-cts:v2+inlinecrypt_optimized+wrappedkey_v0//g" "${fstab}"
		sed -i "s/,fileencryption=aes-256-xts:aes-256-cts:v2+emmc_optimized+wrappedkey_v0//g" "${fstab}"
		sed -i "s/,fileencryption=aes-256-xts:aes-256-cts:v2//g" "${fstab}"
		sed -i "s/,metadata_encryption=aes-256-xts:wrappedkey_v0//g" "${fstab}"
		sed -i "s/,fileencryption=aes-256-xts:wrappedkey_v0//g" "${fstab}"
		sed -i "s/,metadata_encryption=aes-256-xts//g" "${fstab}"
		sed -i "s/,fileencryption=aes-256-xts//g" "${fstab}"
        sed -i "s/,fileencryption=ice//g" "${fstab}"
		sed -i "s/fileencryption/encryptable/g" "${fstab}"
	done < <(find build/portrom/images -type f -name "fstab.*" -print0)
fi

# for pname in ${port_partition};do
#     rm -rf build/portrom/images/${pname}.img
# done
echo "${pack_type}">fstype.txt
if [[ $super_extended == true ]];then
    superSize=$(bash bin/getSuperSize.sh "others") || exit 1
elif [[ $base_product_model == "KB2000" ]] && [[ "$is_ab_device" == false ]] ; then
    # OnePlus 8T A-only ROM
    grep -qF 'ro.product.cpuinfo=SM8250' build/portrom/images/my_manifest/build.prop 2>/dev/null || \
        echo 'ro.product.cpuinfo=SM8250' >> build/portrom/images/my_manifest/build.prop
    superSize=$(bash bin/getSuperSize.sh OnePlus9R) || exit 1
elif [[ $base_product_model == "LE2101" ]]; then
    # "9R IN"
    superSize=$(bash bin/getSuperSize.sh OnePlus8T) || exit 1
else
    superSize=$(bash bin/getSuperSize.sh "${base_product_device}") || exit 1
fi

green "Super image size: ${superSize}"
auto_fix_framework_and_dex || exit 1

green "Packing img"
if [[ "${ONLY_SYSTEM}" == "1" || "${ONLY_PARTITIONS}" == "system" ]]; then
    super_list="system"
fi
for pname in ${super_list};do
    if [ -d "build/portrom/images/$pname" ];then
        _port::repack_partition "${pname}" "${pack_type}" "" || exit 1
    fi
done

if [[ "${PACK_ONLY}" == "1" ]]; then
    rm -f -- fstype.txt
    green "All partition images packed successfully (--pack-only mode)! Stopping."
    exit 0
fi

if [[ "${ONLY_SYSTEM}" == "1" ]]; then
    rm -f -- fstype.txt
    green "System-only packing complete: build/portrom/images/system.img"
    exit 0
fi

rm -f -- fstype.txt

if [[ ${port_vendor_brand} == "realme" ]];then
    os_type="RealmeUI"
else
    os_type="ColorOS"
fi
rom_version=$(cat build/portrom/images/my_manifest/build.prop | grep "ro.build.display.id=" |  awk 'NR==1' | cut -d "=" -f2 | cut -d "(" -f1)
for img in $(find build/baserom/ -type f -name "vbmeta*.img");do
    blue "Disable vbmeta verify: $img"
    python3 bin/patch-vbmeta.py ${img} > /dev/null 2>&1
done
if [[ -f devices/${base_product_device}/recovery.img ]]; then
  cp -rfv devices/${base_product_device}/recovery.img build/baserom/images/
fi

if [[ -f devices/${base_product_device}/vendor_boot.img ]]; then
  cp -rfv devices/${base_product_device}/vendor_boot.img build/baserom/images/
fi

if [[ -f devices/${base_product_device}/abl.img ]]; then
  cp -rfv devices/${base_product_device}/abl.img build/portrom/images/
fi

if [[ -f devices/${base_product_device}/odm.img ]]; then
  cp -rfv devices/${base_product_device}/odm.img build/portrom/images/
fi

if [[ -f devices/${base_product_device}/vendor.img ]]; then
  cp -rfv devices/${base_product_device}/vendor.img build/portrom/images/
fi

if [[ -f devices/${base_product_device}/tz.img ]]; then
  cp -rfv devices/${base_product_device}/tz.img build/baserom/images/
fi

if [[ -f devices/${base_product_device}/keymaster.img ]]; then
  cp -rfv devices/${base_product_device}/keymaster.img build/baserom/images/
fi

if [[ $is_ab_device == true ]]; then
    if [[ ! -f build/portrom/images/my_preload.img ]];then
        cp -rfv devices/common/my_preload_empty.img build/portrom/images/my_preload.img
    fi
    if [[ ! -f build/portrom/images/my_company.img ]];then
        cp -rfv devices/common/my_company_empty.img build/portrom/images/my_company.img
    fi
elif [[ $is_ab_device == false ]];then
    rm -rf build/portrom/images/my_company.img
    rm -rf build/portrom/images/my_preload.img
fi

pack_timestamp=$(date +"%m%d%H%M")
if [[ $pack_method == "stock" ]];then
    rm -rf out/target/product/${base_product_device}/
    mkdir -p out/target/product/${base_product_device}/IMAGES
    mkdir -p out/target/product/${base_product_device}/META
    for part in SYSTEM SYSTEM_EXT PRODUCT VENDOR MY_MANIFEST; do
        mkdir -p out/target/product/${base_product_device}/$part
    done
    mv -fv build/portrom/images/*.img out/target/product/${base_product_device}/IMAGES/
    if [[ -d build/baserom/firmware-update ]];then
        bootimg=$(find build/baserom/ -name "boot.img")
        cp -rf $bootimg out/target/product/${base_product_device}/IMAGES/
    else
        if [[ -f build/baserom/images/init_boot-kernelsu.img ]];then
            mv build/baserom/images/init_boot-kernelsu.img build/baserom/images/init_boot.img
        fi
        mv -fv build/baserom/images/*.img out/target/product/${base_product_device}/IMAGES/
    fi

    if [[ -d devices/${base_product_device} ]];then

        ksu_bootimg_file=$(find devices/$base_product_device/ -type f -name "*boot_ksu.img")
        dtbo_file=$(find devices/$base_product_device/ -type f -name "*dtbo_ksu.img")
        if [ -n "$ksu_bootimg_file" ];then
            mv -fv $ksu_bootimg_file out/target/product/${base_product_device}/IMAGES/boot.img
            mv -fv $dtbo_file out/target/product/${base_product_device}/IMAGES/dtbo.img
        else
            spoof_bootimg out/target/product/${base_product_device}/IMAGES/boot.img
        fi
    fi
    rm -rf out/target/product/${base_product_device}/META/ab_partitions.txt
    rm -rf out/target/product/${base_product_device}/META/update_engine_config.txt
    rm -rf out/target/product/${base_product_device}/target-file.zip
    for part in out/target/product/${base_product_device}/IMAGES/*.img; do
        partname=$(basename "$part" .img)
        echo $partname >> out/target/product/${base_product_device}/META/ab_partitions.txt
        if echo $super_list | grep -q -w "$partname"; then
            super_list_info+="$partname "
            otatools/bin/map_file_generator $part ${part%.*}.map
        fi
    done 
    rm -rf out/target/product/${base_product_device}/META/dynamic_partitions_info.txt
    let groupSize=superSize-1048576
    {
        echo "super_partition_size=$superSize"
        echo "super_partition_groups=qti_dynamic_partitions"
        echo "super_qti_dynamic_partitions_group_size=$groupSize"
        echo "super_qti_dynamic_partitions_partition_list=$super_list_info"
        echo "virtual_ab=true"
        echo "virtual_ab_compression=true"
    } >> out/target/product/${base_product_device}/META/dynamic_partitions_info.txt

    {
        echo "default_system_dev_certificate=key/testkey"
        echo "recovery_api_version=3"
        echo "fstab_version=2"
        echo "ab_update=true"
     } >> out/target/product/${base_product_device}/META/misc_info.txt
    
    {
        echo "PAYLOAD_MAJOR_VERSION=2"
        echo "PAYLOAD_MINOR_VERSION=8"
    } >> out/target/product/${base_product_device}/META/update_engine_config.txt

    if [[ "$is_ab_device" == false ]];then
        sed -i "/ab_update=true/d" out/target/product/${base_product_device}/META/misc_info.txt
        {
            echo "blockimgdiff_versions=3,4"
            echo "use_dynamic_partitions=true"
            echo "dynamic_partition_list=$super_list_info"
            echo "super_partition_groups=qti_dynamic_partitions"
            echo "super_qti_dynamic_partitions_group_size=$superSize"
            echo "super_qti_dynamic_partitions_partition_list=$super_list_info"
            echo "board_uses_vendorimage=true"
            echo "cache_size=402653184"

        } >> out/target/product/${base_product_device}/META/misc_info.txt
        mkdir -p out/target/product/${base_product_device}/OTA/bin
        for part in MY_PRODUCT MY_BIGBALL MY_CARRIER MY_ENGINEERING MY_HEYTAP MY_MANIFEST MY_REGION MY_STOCK;do
            mkdir -p out/target/product/${base_product_device}/$part
        done

        if [[ -f devices/${base_product_device}/OTA/bin/updater ]];then
            cp -rf devices/${base_product_device}/OTA/bin/updater out/target/product/${base_product_device}/OTA/bin
        else
            cp -rf devices/common/non-ab/OTA/updater out/target/product/${base_product_device}/OTA/bin
        fi
        if [[ -d build/baserom/firmware-update ]];then
            cp -rf build/baserom/firmware-update out/target/product/${base_product_device}/
        elif find build/baserom/ -type f \( -name "*.elf" -o -name "*.mdn" -o -name "*.bin" \) | grep -q .; then
            for firmware in $(find build/baserom/ -type f \( -name "*.elf" -o -name "*.mdn" -o -name "*.bin" \));do
                mv  -rfv $firmware out/target/product/${base_product_device}/firmware-update
            done
            bootimg=$(find build/baserom/ -name "boot.img")
            dtboimg=$(find build/baserom/images -name "dtbo.img")
            vbmetaimg=$(find build/baserom/ -name "vbmeta.img")
            vmbeta_systemimg=$(find build/baserom/ -name "vbmeta_sytem.img")
            cp -rf $bootimg out/target/product/${base_product_device}/IMAGES/
            cp -rf $dtboimg out/target/product/${base_product_device}/firmware-update
            cp -rf $vbmetaimg out/target/product/${base_product_device}/firmware-update
            cp -rf $vmbeta_systemimg out/target/product/${base_product_device}/firmware-update
        fi

        if [[ -d build/baserom/storage-fw ]];then
            cp -rf build/baserom/storage-fw out/target/product/${base_product_device}/
            cp -rf build/baserom/ffu_tool out/target/product/${base_product_device}/storage-fw
        else
            cp -rf build/baserom/ffu_tool out/target/product/${base_product_device}/
	fi

        export OUT=$(pwd)/out/target/product/${base_product_device}/
        if [[ -f devices/${base_product_device}/releasetools.py ]];then
            cp -rf devices/${base_product_device}/releasetools.py out/target/product/${base_product_device}/META/
        else
            cp -rf devices/common/releasetools.py out/target/product/${base_product_device}/META/
        fi

        mkdir -p out/target/product/${base_product_device}/RECOVERY/RAMDISK/etc/
        if [[ -f devices/${base_product_device}/recovery.fstab ]];then
            cp -rf devices/${base_product_device}/recovery.fstab out/target/product/${base_product_device}/RECOVERY/RAMDISK/etc/
        else
            cp -rf devices/common/recovery.fstab out/target/product/${base_product_device}/RECOVERY/RAMDISK/etc/
        fi
    fi
    prop_dirs=(system product system_ext vendor my_manifest)
    prop_targets=(SYSTEM PRODUCT SYSTEM_EXT VENDOR MY_MANIFEST)

    for prop_index in "${!prop_dirs[@]}"; do
        dir="${prop_dirs[$prop_index]}"
        prop_file=$(find "build/portrom/images/$dir" -type f -name "build.prop" -not -path "*/system_dlkm/*" -not -path "*/odm_dlkm/*" -print -quit)
        
        if [ -n "$prop_file" ]; then
            target_dir="out/target/product/${base_product_device}/${prop_targets[$prop_index]}"
            if [ ! -d "$target_dir" ]; then
                mkdir -p "$target_dir"
            fi
            cp "$prop_file" "$target_dir/"
        fi
    done
    target_folder=${rom_version#*_}
    pushd otatools
    export PATH=$(pwd)/bin/:$PATH
    mkdir -p ${work_dir}/out/$target_folder
    ./bin/ota_from_target_files --partial= --force_minor_version 9 ${work_dir}/out/target/product/${base_product_device}/ ${work_dir}/out/${base_product_device}-ota_full-${port_rom_version}-user-${port_android_version}.0.zip
    popd
    ziphash="$(port_sha256_file "out/${base_product_device}-ota_full-${port_rom_version}-user-${port_android_version}.0.zip")" || exit 1
    ziphash="${ziphash:0:10}"
    mv -f out/${base_product_device}-ota_full-${port_rom_version}-user-${port_android_version}.0.zip out/$target_folder/ota_full-${rom_version}-${port_product_model}-${pack_timestamp}-$regionmark-${portrom_version_security_patch}-${ziphash}.zip
	blue "Package complete: out/$target_folder/ota_full-${rom_version}-${port_product_model}-${pack_timestamp}-$regionmark-${portrom_version_security_patch}-${ziphash}.zip"
else
   if [[ $is_ab_device == true ]]; then
        # Pack super.img
        blue "Packing super.img for V-AB device"
        lpargs="-F --virtual-ab --output build/portrom/images/super.img --metadata-size 65536 --super-name super --metadata-slots 3 --device super:$superSize --group=qti_dynamic_partitions_a:$superSize --group=qti_dynamic_partitions_b:$superSize"

        for pname in ${super_list};do
            if [ -f "build/portrom/images/${pname}.img" ];then
                subsize="$(port_file_size_bytes "build/portrom/images/${pname}.img")" || exit 1
                green "Super sub-partition [$pname] size: [$subsize]"
                args="--partition ${pname}_a:none:${subsize}:qti_dynamic_partitions_a --image ${pname}_a=build/portrom/images/${pname}.img --partition ${pname}_b:none:0:qti_dynamic_partitions_b"
                lpargs="$lpargs $args"
                unset subsize
                unset args
            fi
        done
    else
        blue "Packing super.img for A-only device"
        lpargs="-F --output build/portrom/images/super.img --metadata-size 65536 --super-name super --metadata-slots 2 --block-size 4096 --device super:$superSize --group=qti_dynamic_partitions:$superSize"
        for pname in ${super_list};do
            if [ -f "build/portrom/images/${pname}.img" ];then
                subsize="$(port_file_size_bytes "build/portrom/images/${pname}.img")" || exit 1
                green "Super sub-partition [$pname] size: [$subsize]"
                args="--partition ${pname}:none:${subsize}:qti_dynamic_partitions --image ${pname}=build/portrom/images/${pname}.img"
                lpargs="$lpargs $args"
                unset subsize
                unset args
            fi
        done
    fi
    lpmake $lpargs
    if [ -f "build/portrom/images/super.img" ];then
        green "Pakcing super.img done."
    else
        error "Unable to pack super.img."
        exit 1
    fi
    #for pname in ${super_list};do
    #    rm -rf build/portrom/images/${pname}.img
    #done


    blue "Comprising super.img"
    zstd build/portrom/images/super.img -o build/portrom/super.zst

    blue "Generating flashing script"

    mkdir -p out/${os_type}_${rom_version}/META-INF/com/google/android/   
    mkdir -p out/${os_type}_${rom_version}/firmware-update
    mkdir -p out/${os_type}_${rom_version}/bin/windows/
    cp -rf bin/flash/platform-tools-windows/* out/${os_type}_${rom_version}/bin/windows/
    cp -rf bin/flash/windows_flash_script.bat out/${os_type}_${rom_version}/
    cp -rf bin/flash/mac_linux_flash_script.sh out/${os_type}_${rom_version}/
    cp -rf bin/flash/zstd out/${os_type}_${rom_version}/META-INF/
    mv -f build/portrom/*.zst out/${os_type}_${rom_version}/
    if [[ -f devices/${base_product_device}/update-binary ]];then
        cp -rf devices/${base_product_device}/update-binary out/${os_type}_${rom_version}/META-INF/com/google/android/
    else
        cp -rf bin/flash/update-binary out/${os_type}_${rom_version}/META-INF/com/google/android/
    fi
    if [[ $is_ab_device = "false" ]];then
        mv -f build/baserom/firmware-update/*.img out/${os_type}_${rom_version}/firmware-update
        for fwimg in $(ls out/${os_type}_${rom_version}/firmware-update |cut -d "." -f 1 |grep -vE "super|cust|preloader");do
            if [[ $fwimg == *"xbl"* ]] || [[ $fwimg == *"dtbo"* ]] ;then
                # Warning: If wrong xbl img has been flashed, it will cause phone hard brick, so we just skip it with fastboot mode.
                continue

            elif [[ ${fwimg} == "BTFM" ]];then
                part="bluetooth"
            elif [[ ${fwimg} == "cdt_engineering" ]];then
                part="engineering_cdt"
            elif [[ ${fwimg} == "BTFM" ]];then
                part="bluetooth"
            elif [[ ${fwimg} == "dspso" ]];then
                part="dsp"
            elif [[ ${fwimg} == "keymaster64" ]];then
                part="keymaster"
            elif [[ ${fwimg} == "qupv3fw" ]];then
                part="qupfw"
            elif [[ ${fwimg} == "static_nvbk" ]];then
                part="static_nvbk"
            else
                part=${fwimg}                
            fi

            sed -i "/REM firmware/a \\\bin\\\windows\\\fastboot.exe flash "${part}" firmware-update\/"${fwimg}".img || exit /B 1" out/${os_type}_${rom_version}/windows_flash_script.bat
            sed -i "/# firmware/a fastboot flash "${part}" firmware-update\/"${fwimg}".img || exit 1" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        done
        sed -i "/_b/d" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "s/_a//g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "/_b/d" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        sed -i "s/_a//g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        sed -i '/^REM SET_ACTION_SLOT_A_BEGIN/,/^REM SET_ACTION_SLOT_A_END/d' out/${os_type}_${rom_version}/windows_flash_script.bat
        sed -i '/# SET_ACTION_SLOT_A_BEGIN/,/# SET_ACTION_SLOT_A_END/d' out/${os_type}_${rom_version}/mac_linux_flash_script.sh
    else
        mv -f build/baserom/images/*.img out/${os_type}_${rom_version}/firmware-update
        for fwimg in $(ls out/${os_type}_${rom_version}/firmware-update |cut -d "." -f 1 |grep -vE "super|cust|preloader");do
            if [[ $fwimg == *"xbl"* ]] || [[ $fwimg == *"dtbo"* ]] || [[ $fwimg == *"reserve"* ]] || [[ $fwimg == *"boot"* ]];then
                rm -rfv out/${os_type}_${rom_version}/firmware-update/*reserve*
                # Warning: If wrong xbl img has been flashed, it will cause phone hard brick, so we just skip it with fastboot mode.
                continue
            elif [[ $fwimg == "mdm_oem_stanvbk" ]] || [[ $fwimg == "spunvm" ]] ;then
                sed -i "/REM firmware/a \\\bin\\\windows\\\fastboot.exe flash "${fwimg}" firmware-update\/"${fwimg}".img || exit /B 1" out/${os_type}_${rom_version}/windows_flash_script.bat
                sed -i "/\# firmware/a fastboot flash "${fwimg}" firmware-update\/"${fwimg}".img || exit 1" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
            elif [ "$(echo ${fwimg} |grep vbmeta)" != "" ];then
                sed -i "/REM firmware/a \\\bin\\\windows\\\fastboot.exe --disable-verity --disable-verification flash "${fwimg}"_b firmware-update\/"${fwimg}".img || exit /B 1" out/${os_type}_${rom_version}/windows_flash_script.bat
                sed -i "/REM firmware/a \\\bin\\\windows\\\fastboot.exe --disable-verity --disable-verification flash "${fwimg}"_a firmware-update\/"${fwimg}".img || exit /B 1" out/${os_type}_${rom_version}/windows_flash_script.bat
                sed -i "/\# firmware/a fastboot --disable-verity --disable-verification flash "${fwimg}"_b firmware-update\/"${fwimg}".img || exit 1" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
                sed -i "/\# firmware/a fastboot --disable-verity --disable-verification flash "${fwimg}"_a firmware-update\/"${fwimg}".img || exit 1" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
            else
                sed -i "/REM firmware/a \\\bin\\\windows\\\fastboot.exe flash "${fwimg}"_b firmware-update\/"${fwimg}".img || exit /B 1" out/${os_type}_${rom_version}/windows_flash_script.bat
                sed -i "/REM firmware/a \\\bin\\\windows\\\fastboot.exe flash "${fwimg}"_a firmware-update\/"${fwimg}".img || exit /B 1" out/${os_type}_${rom_version}/windows_flash_script.bat
                sed -i "/\# firmware/a fastboot flash "${fwimg}"_b firmware-update\/"${fwimg}".img || exit 1" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
                sed -i "/\# firmware/a fastboot flash "${fwimg}"_a firmware-update\/"${fwimg}".img || exit 1" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
            fi
        done
    fi

    sed -i "s/device_code/${base_product_device}/g" out/${os_type}_${rom_version}/windows_flash_script.bat
    sed -i "s/REGIONMARK/${regionmark}/g" out/${os_type}_${rom_version}/windows_flash_script.bat
    sed -i "s/device_code/${base_product_device}/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
    sed -i "s/REGIONMARK/${regionmark}/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
    sed -i "s/device_code/${base_product_device}/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
    sed -i "s/REGIONMARK/${regionmark}/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
    sed -i "s/portversion/${port_rom_version}/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
    sed -i "s/baseversion/${base_rom_version}/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
    sed -i "s/andVersion/${port_android_version}/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
    sed -i "s/PROJECT_CODE/${base_device_code}/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary

    unix2dos out/${os_type}_${rom_version}/windows_flash_script.bat

    #disable vbmeta
    for img in $(find out/${os_type}_${rom_version}/ -type f -name "vbmeta*.img");do
        blue "Disable vbmeta verify: $img"
        python3 bin/patch-vbmeta.py ${img}
    done

    ksu_bootimg_file=$(find devices/$base_product_device/ -type f -name "*boot_ksu.img")
    nonksu_bootimg_file=$(find devices/$base_product_device/ -type f -name "*boot_noksu.img")
    custom_bootimg_file=$(find devices/$base_product_device/ -type f -name "*boot_custom.img")

    if [[ -f $nonksu_bootimg_file ]];then
        nonksubootimg=$(basename "$nonksu_bootimg_file")
        mv -f $nonksu_bootimg_file out/${os_type}_${rom_version}/
        mv -f  devices/$base_product_device/dtbo_noksu.img out/${os_type}_${rom_version}/firmware-update/dtbo_noksu.img
        sed -i "s/boot_official.img/$nonksubootimg/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "s/boot_official.img/$nonksubootimg/g" out/${os_type}_${rom_version}/windows_flash_script.bat
        sed -i "s/boot_official.img/$nonksubootimg/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        sed -i "s/dtbo.img/dtbo_noksu.img/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "s/dtbo.img/dtbo_noksu.img/g" out/${os_type}_${rom_version}/windows_flash_script.bat
        sed -i "s/dtbo.img/dtbo_noksu.img/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        sed -i '/^REM OFFICAL_BOOT_START/,/^REM OFFICAL_BOOT_END/d' out/${os_type}_${rom_version}/windows_flash_script.bat
    else
        bootimg=$(find build/baserom/ out/${os_type}_${rom_version} -name "boot.img")
        mv -f $bootimg out/${os_type}_${rom_version}/boot_official.img
    fi

    if [[ -f "$ksu_bootimg_file" ]];then
        ksubootimg=$(basename "$ksu_bootimg_file")
        mv -f $ksu_bootimg_file out/${os_type}_${rom_version}/
        mv -f  devices/$base_product_device/dtbo_ksu.img out/${os_type}_${rom_version}/firmware-update/dtbo_ksu.img
        sed -i "s/boot_tv.img/$ksubootimg/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "s/boot_tv.img/$ksubootimg/g" out/${os_type}_${rom_version}/windows_flash_script.bat
        sed -i "s/boot_tv.img/$ksubootimg/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        sed -i "s/dtbo_tv.img/dtbo_ksu.img/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "s/dtbo_tv.img/dtbo_ksu.img/g" out/${os_type}_${rom_version}/windows_flash_script.bat
        sed -i "s/dtbo_tv.img/dtbo_ksu.img/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        sed -i '/^REM OFFICAL_BOOT_START/,/^REM OFFICAL_BOOT_END/d' out/${os_type}_${rom_version}/windows_flash_script.bat
        
    elif [[ -f "$custom_bootimg_file" ]];then
        custombootimg=$(basename "$custom_botimg_file")
        mv -f $custom_botimg_file out/${os_type}_${rom_version}/
        mv -f  devices/$base_product_device/dtbo_custom.img out/${os_type}_${rom_version}/firmware-update/dtbo_custom.img
        sed -i "s/boot_tv.img/$custombootimg/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "s/boot_tv.img/$custombootimg/g" out/${os_type}_${rom_version}/windows_flash_script.bat
        sed -i "s/boot_tv.img/$custombootimg/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        sed -i "s/dtbo_tv.img/dtbo_custom.img/g" out/${os_type}_${rom_version}/META-INF/com/google/android/update-binary
        sed -i "s/dtbo_tv.img/dtbo_custom.img/g" out/${os_type}_${rom_version}/windows_flash_script.bat
        sed -i "s/dtbo_tv.img/dtbo_custom.img/g" out/${os_type}_${rom_version}/mac_linux_flash_script.sh
        
    fi

    find out/${os_type}_${rom_version} |xargs touch
    pushd out/${os_type}_${rom_version}/ >/dev/null || exit
    zip -r ${os_type}_${rom_version}.zip ./*
    mv ${os_type}_${rom_version}.zip ../
    popd >/dev/null || exit
    pack_timestamp=$(date +"%m%d%H%M")
    hash="$(port_sha256_file "out/${os_type}_${rom_version}.zip")" || exit 1
    hash="${hash:0:10}"
    if [[ $pack_type == "EROFS" ]] && [[ -f out/${os_type}_${rom_version}/$ksubootimg ]];then
        pack_type="ROOT_"${pack_type}
    fi
    mv out/${os_type}_${rom_version}.zip out/${os_type}_${rom_version}_${hash}_${port_product_model}_${pack_timestamp}_${pack_type}.zip
    green "Porting completed"    
    green "Output: "
    green "$(pwd)/out/${os_type}_${rom_version}_${hash}_${port_product_model}_${pack_timestamp}_${pack_type}.zip"
fi
