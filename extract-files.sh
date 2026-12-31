#!/bin/bash
#
# Copyright (C) 2020 The LineageOS Project
#
# SPDX-License-Identifier: Apache-2.0

set -e

# Load extract_utils and do some sanity checks
MY_DIR="${BASH_SOURCE%/*}"
if [[ ! -d "${MY_DIR}" ]]; then MY_DIR="${PWD}"; fi

ANDROID_ROOT="${MY_DIR}/../../.."

HELPER="${ANDROID_ROOT}/tools/extract-utils/extract_utils.sh"
if [ ! -f "${HELPER}" ]; then
    echo "Unable to find helper script at ${HELPER}"
    exit 1
fi
source "${HELPER}"

function blob_fixup() {
    case "${1}" in
        vendor/lib/mediadrm/libwvdrmengine.so)
            "${PATCHELF}" --replace-needed "libprotobuf-cpp-lite.so" "libprotobuf-cpp-lite-v29.so" "${2}"
            ;;
        vendor/bin/thermal-engine)
            sed -i 's|/system/etc|/vendor/etc|g' "${2}"
            ;;
        vendor/lib/libmmcamera2_sensor_modules.so)
            sed -i 's|system/etc|vendor/etc|g;
                    s|/system/lib|/vendor/lib|g;
                    s|/system/cameradata|/vendor/cameradata|g' "${2}"
            ;;
        vendor/bin/mm-qcamera-daemon | vendor/lib/libmmcamera_interface.so)
            sed -i 's|/data/cam_socket%d|/data/vendor/c/s%d|g' "${2}"
            ;;
        vendor/lib/libmmjpeg.so)
            python3 - "${2}" <<'PYEOF'
import struct, sys

path = sys.argv[1]
data = bytearray(open(path, "rb").read())

# Rewrite the 10 legacy TEXTREL literal-pool loads in idct_func
# (jpegd_engine_sw_idct_4x4 and jpegd_engine_sw_idct_8x8) to pure
# position-independent ARMv7/NEON instructions so libmmjpeg.so loads
# cleanly under Android 17 Enforcing SELinux (no execmod).
if struct.unpack_from("<2I", data, 0x2a3c8) == (0xe59f335c, 0xe59fc35c):
    # jpegd_engine_sw_idct_4x4 (0x2a3c8..0x2a3e4): load {d0-d7} from RODataArea+0x58
    struct.pack_into("<8I", data, 0x2a3c8,
        0xe59f335c,  # ldr r3, [pc, #0x35c]        @ 0x2a72c -> (0x2c398 - 0x2a3d4)
        0xe08f3003,  # add r3, pc, r3              @ r3 = 0x2c398 + load_bias
        0xf423024d,  # vld1.16 {d0, d1, d2, d3}, [r3]!
        0xf423424f,  # vld1.16 {d4, d5, d6, d7}, [r3]
        0xe320f000,  # nop
        0xe320f000,  # nop
        0xe320f000,  # nop
        0xe320f000,  # nop
    )
    # jpegd_engine_sw_idct_8x8 (0x2a490..0x2a4a8): load {d0-d3}, set r7/r8/r9
    struct.pack_into("<7I", data, 0x2a490,
        0xe59f52a4,  # ldr r5, [pc, #0x2a4]        @ 0x2a73c -> (0x2c340 - 0x2a49c)
        0xe08f5005,  # add r5, pc, r5              @ r5 = 0x2c340 + load_bias
        0xf425024d,  # vld1.16 {d0, d1, d2, d3}, [r5]!  @ r5 = 0x2c360 + load_bias
        0xe1a07005,  # mov r7, r5                  @ 0x2c360 + load_bias
        0xe2858010,  # add r8, r5, #16             @ 0x2c370 + load_bias
        0xe2859020,  # add r9, r5, #32             @ 0x2c380 + load_bias
        0xe320f000,  # nop
    )
    # jpegd_engine_sw_idct_8x8 clamp table (0x2a690): r5 = r9 + 16 = 0x2c390 + load_bias
    struct.pack_into("<I", data, 0x2a690, 0xe2895010)
    # Replace absolute literal-pool targets with PC-relative offsets
    struct.pack_into("<I", data, 0x2a72c, 0x0002c398 - 0x0002a3d4)
    struct.pack_into("<I", data, 0x2a73c, 0x0002c340 - 0x0002a49c)
    # Drop the 10 R_ARM_RELATIVE entries at the head of .rel.dyn (0x3ca8..0x3cf7)
    rel_off, rel_sz = 0x3ca8, 0x328
    if struct.unpack_from("<2I", data, rel_off) == (0x0002a72c, 0x00000017):
        data[rel_off : rel_off + rel_sz - 80] = data[rel_off + 80 : rel_off + rel_sz]
        data[rel_off + rel_sz - 80 : rel_off + rel_sz] = b"\x00" * 80
    dyn_off = 0x2caac
    entries = []
    pos = dyn_off
    while True:
        tag, val = struct.unpack_from("<2I", data, pos)
        pos += 8
        if tag == 0:
            break
        if tag == 18 and val == 808:
            val = 728
        elif tag == 0x6ffffffa and val == 70:
            val = 60
        elif tag == 22:
            continue
        elif tag == 30:
            val &= ~0x4
        entries.append((tag, val))
    entries.extend([(0, 0), (0, 0)])
    for i, (tag, val) in enumerate(entries):
        struct.pack_into("<2I", data, dyn_off + i * 8, tag, val)
    shoff = struct.unpack_from("<I", data, 32)[0]
    shentsize, shnum = struct.unpack_from("<2H", data, 46)
    for i in range(shnum):
        off = shoff + i * shentsize
        sh_offset, sh_size = struct.unpack_from("<2I", data, off + 16)
        if sh_offset == 0x3ca8 and sh_size == 0x328:
            struct.pack_into("<I", data, off + 20, 0x2d8)
    open(path, "wb").write(data)
PYEOF
            ;;
        vendor/lib/libmmcamera_faceproc.so)
            python3 - "${2}" <<'PYEOF'
import struct, sys

path = sys.argv[1]
data = bytearray(open(path, "rb").read())

# Rewrite legacy crtbegin_so __on_dlclose (0x75f4..0x7603) from absolute
# TEXTREL pointer load to pure position-independent ARM instructions so
# libmmcamera_faceproc.so loads under Android 17 Enforcing SELinux (no execmod).
if struct.unpack_from("<4I", data, 0x75f4) == (0xe28f0004, 0xe5900000, 0xeaffffba, 0x0010dc40):
    struct.pack_into("<4I", data, 0x75f4, 0xe59f0004, 0xe08f0000, 0xeaffffba, 0x0010dc40 - 0x7600)
    if struct.unpack_from("<2I", data, 0x5500) == (0x00007600, 0x00000017):
        rel_off, rel_sz = 0x5500, 0x1fd8
        data[rel_off : rel_off + rel_sz - 8] = data[rel_off + 8 : rel_off + rel_sz]
        data[rel_off + rel_sz - 8 : rel_off + rel_sz] = b"\x00" * 8
    dyn_off = 0x10da20
    entries = []
    pos = dyn_off
    while True:
        tag, val = struct.unpack_from("<2I", data, pos)
        pos += 8
        if tag == 0:
            break
        if tag == 18 and val == 8152:
            val = 8144
        elif tag == 0x6ffffffa and val == 1018:
            val = 1017
        elif tag == 22:
            continue
        elif tag == 30:
            val &= ~0x4
        entries.append((tag, val))
    entries.extend([(0, 0), (0, 0)])
    for i, (tag, val) in enumerate(entries):
        struct.pack_into("<2I", data, dyn_off + i * 8, tag, val)
    shoff = struct.unpack_from("<I", data, 32)[0]
    shentsize, shnum = struct.unpack_from("<2H", data, 46)
    for i in range(shnum):
        off = shoff + i * shentsize
        sh_offset, sh_size = struct.unpack_from("<2I", data, off + 16)
        if sh_offset == 0x5500 and sh_size == 0x1fd8:
            struct.pack_into("<I", data, off + 20, 0x1fd0)
    open(path, "wb").write(data)
PYEOF
            ;;
    esac
}

# Default to sanitizing the vendor folder before extraction
CLEAN_VENDOR=true

ONLY_COMMON=
ONLY_TARGET=
KANG=
SECTION=

while [ "${#}" -gt 0 ]; do
    case "${1}" in
        --only-common )
                ONLY_COMMON=true
                ;;
        --only-target )
                ONLY_TARGET=true
                ;;
        -n | --no-cleanup )
                CLEAN_VENDOR=false
                ;;
        -k | --kang )
                KANG="--kang"
                ;;
        -s | --section )
                SECTION="${2}"; shift
                CLEAN_VENDOR=false
                ;;
        * )
                SRC="${1}"
                ;;
    esac
    shift
done

if [ -z "${SRC}" ]; then
    SRC="adb"
fi

if [ -z "${ONLY_TARGET}" ]; then
    # Initialize the helper for common device
    setup_vendor "${DEVICE_COMMON}" "${VENDOR}" "${ANDROID_ROOT}" true "${CLEAN_VENDOR}"

    extract "${MY_DIR}/proprietary-files.txt" "${SRC}" "${KANG}" --section "${SECTION}"
    extract "${MY_DIR}/proprietary-files-twrp.txt" "${SRC}" "${KANG}" --section "${SECTION}"
fi

if [ -z "${ONLY_COMMON}" ] && [ -s "${MY_DIR}/../${DEVICE}/proprietary-files.txt" ]; then
    # Reinitialize the helper for device
    source "${MY_DIR}/../${DEVICE}/extract-files.sh"
    setup_vendor "${DEVICE}" "${VENDOR}" "${ANDROID_ROOT}" false "${CLEAN_VENDOR}"

    extract "${MY_DIR}/../${DEVICE}/proprietary-files.txt" "${SRC}" "${KANG}" --section "${SECTION}"
fi

"${MY_DIR}/setup-makefiles.sh"
