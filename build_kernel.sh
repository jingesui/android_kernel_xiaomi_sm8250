#!/bin/bash

# Exit on any error
set -e

# ==========================================
# Argument Parsing
# ==========================================
if [ -z "$1" ]; then
    echo "[!] Error: No device specified."
    echo "Usage: $0 <device_name> [ksu] [miui|aosp]"
    echo "Example: $0 lmi"
    echo "         $0 lmi ksu"
    echo "         $0 lmi ksu miui"
    echo "         $0 lmi aosp"
    exit 1
fi

DEVICE_NAME="$1"
DEFCONFIG="${DEVICE_NAME}_defconfig"
DEFCONFIG_PATH="arch/arm64/configs/${DEFCONFIG}"

if [ ! -f "$DEFCONFIG_PATH" ]; then
    echo "[!] Error: Defconfig not found at $DEFCONFIG_PATH"
    echo "[!] Please verify the device name and try again."
    exit 1
fi

ENABLE_KSU=0
TARGET_OS="both"

shift
# Parse remaining arguments loosely
for arg in "$@"; do
    case "$arg" in
        ksu) ENABLE_KSU=1 ;;
        miui) TARGET_OS="miui" ;;
        aosp) TARGET_OS="aosp" ;;
    esac
done

# ==========================================
# Configuration & Environment
# ==========================================
KERNEL_DIR="$(pwd)"
TOOLCHAIN_BIN="$HOME/zyc-clang/bin"

export PATH="${TOOLCHAIN_BIN}:${PATH}"
export ARCH="arm64"
export SUBARCH="arm64"

# ccache Setup
export CCACHE_DIR="$HOME/.cache/ccache_mikernel"
export CCACHE_EXEC=$(command -v ccache)

if [ -z "$CCACHE_EXEC" ]; then
    echo "[!] ccache not found! Please install ccache first."
    exit 1
fi

export USE_CCACHE=1
export CROSS_COMPILE="aarch64-linux-gnu-"
export CROSS_COMPILE_ARM32="arm-linux-gnueabi-"

echo "[*] Checking Clang version..."
clang --version || { echo "[!] Clang not found at ${TOOLCHAIN_BIN}. Please check the path."; exit 1; }

echo "[*] Setting up ccache in $CCACHE_DIR..."
mkdir -p "$CCACHE_DIR"

# ==========================================
# KernelSU Setup
# ==========================================
if [ "$ENABLE_KSU" -eq 1 ]; then
    echo "==========================================="
    echo " [*] Initializing KernelSU (ReSukiSU) Setup"
    echo "==========================================="
    echo "[*] Pinning ReSukiSU to main HEAD 8b98ae9133db451b18069e162fd888742f7d2dd3 (post-v4.2.0-rc3, latest dev snapshot; sucompat.c/.h guard verified unchanged vs rc3)..."
    curl -LSs "https://raw.githubusercontent.com/ReSukiSU/ReSukiSU/8b98ae9133db451b18069e162fd888742f7d2dd3/kernel/setup.sh" | bash -s 8b98ae9133db451b18069e162fd888742f7d2dd3

    echo "[*] Patching ReSukiSU sucompat.c: ksu_handle_faccessat/ksu_handle_stat must use raw user-pointer signature on kernels < 6.1.0 (CONFIG_KSU_SUSFS incorrectly selected the 6.1+ struct-filename overload, causing a kernel-vs-userspace pointer type mismatch and panic in ksu_handle_stat on this 4.19 tree)"
    SUCOMPAT_C=$(find . -path '*/feature/sucompat.c' -print -quit)
    if [ -z "$SUCOMPAT_C" ]; then
        echo "[!] ERROR: could not locate sucompat.c after ReSukiSU setup, aborting" >&2
        exit 1
    fi
    # Only patch the #ifdef CONFIG_KSU_SUSFS line that immediately precedes the
    # struct-filename overload of ksu_handle_faccessat / ksu_handle_stat -- do NOT
    # touch other CONFIG_KSU_SUSFS blocks in this file (e.g. execveat_sucompat),
    # which gate unrelated SUSFS-specific behavior, not pointer-signature choice.
    sed -i -E '/^#ifdef CONFIG_KSU_SUSFS$/{N;s/^#ifdef CONFIG_KSU_SUSFS\nint ksu_handle_faccessat\(int \*dfd, struct filename/#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\nint ksu_handle_faccessat(int *dfd, struct filename/}' "$SUCOMPAT_C"
    sed -i -E '/^#ifdef CONFIG_KSU_SUSFS$/{N;s/^#ifdef CONFIG_KSU_SUSFS\nint ksu_handle_stat\(int \*dfd, struct filename/#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\nint ksu_handle_stat(int *dfd, struct filename/}' "$SUCOMPAT_C"
    if ! grep -q 'int ksu_handle_faccessat(int \*dfd, const char __user \*\*filename_user' "$SUCOMPAT_C" || ! grep -q 'int ksu_handle_stat(int \*dfd, const char __user \*\*filename_user' "$SUCOMPAT_C"; then
        echo "[!] ERROR: sucompat.c patch verification failed (expected raw-pointer overloads not found), aborting" >&2
        exit 1
    fi
    echo "[*] sucompat.c patched OK: $SUCOMPAT_C"
    SUCOMPAT_H=$(find . -path '*/feature/sucompat.h' -print -quit)
    if [ -z "$SUCOMPAT_H" ]; then
        echo "[!] ERROR: could not locate sucompat.h after ReSukiSU setup, aborting" >&2
        exit 1
    fi
    echo "[*] Patching ReSukiSU sucompat.h: must declare matching raw user-pointer prototypes for ksu_handle_faccessat/ksu_handle_stat on kernels < 6.1.0 (header guard was #ifdef CONFIG_KSU_SUSFS, out of sync with the version-based guard just applied in sucompat.c)"
    # Ensure LINUX_VERSION_CODE / KERNEL_VERSION are always available to this header,
    # regardless of include order in whichever .c file pulls it in.
    sed -i '/#include "compat\/kernel_compat.h"/a #include <linux/version.h>' "$SUCOMPAT_H"
    # Only touch the single #ifdef CONFIG_KSU_SUSFS guard that precedes the
    # struct-filename overload of ksu_handle_faccessat -- same scoping rule as
    # the sucompat.c patch above.
    sed -i -E '/^#ifdef CONFIG_KSU_SUSFS$/{N;s/^#ifdef CONFIG_KSU_SUSFS\nint ksu_handle_faccessat\(int \*dfd, struct filename/#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\nint ksu_handle_faccessat(int *dfd, struct filename/}' "$SUCOMPAT_H"
    if ! grep -q '#include <linux/version.h>' "$SUCOMPAT_H" || ! grep -q '^#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)$' "$SUCOMPAT_H"; then
        echo "[!] ERROR: sucompat.h patch verification failed (expected version include or version guard not found), aborting" >&2
        exit 1
    fi
    echo "[*] sucompat.h patched OK: $SUCOMPAT_H"
    echo "[+] KernelSU setup finished."
fi

# ==========================================
# Baseband-guard Setup
# ==========================================
echo "==========================================="
echo " [*] Initializing Baseband-guard Setup"
echo "==========================================="
echo "[*] Downloading and running Baseband-guard remote setup script..."
wget -O- https://github.com/vc-teahouse/Baseband-guard/raw/main/setup.sh | bash

echo "[*] Patching security/Kconfig for baseband_guard..."
sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' security/Kconfig
echo "[+] Baseband-guard setup finished."
echo "==========================================="

# ==========================================
# Artifact Output Setup (no AnyKernel3)
# ==========================================
echo "==========================================="
echo " [*] Preparing Artifact Output Directory"
echo "==========================================="
ARTIFACT_DIR="${KERNEL_DIR}/artifacts"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}"
echo "[+] Artifact directory ready: ${ARTIFACT_DIR}"
echo "==========================================="

# ==========================================
# Modular Build Function
# ==========================================
build_target() {
    local OS_TYPE=$1
    echo "==========================================="
    echo " Starting Kernel Compilation for ${DEVICE_NAME} (Target: $OS_TYPE)"
    echo "==========================================="
    
    local OUT_DIR="${KERNEL_DIR}/out_${OS_TYPE}"
    
    local MAKE_OPTS=(
        -j"$(nproc)"
        O="${OUT_DIR}"
        ARCH="${ARCH}"
        SUBARCH="${SUBARCH}"
        LLVM=1
        LLVM_IAS=1
        CC="ccache clang"
        HOSTCC="ccache clang"
        CROSS_COMPILE="${CROSS_COMPILE}"
        CROSS_COMPILE_ARM32="${CROSS_COMPILE_ARM32}"
    )

    echo "[*] Cleaning ${OUT_DIR}..."
    rm -rf "${OUT_DIR}"
    mkdir -p "${OUT_DIR}"

    local DTS_SOURCE="arch/arm64/boot/dts/vendor/qcom"
    local DTS_BACKUP=".dts.bak.${OS_TYPE}"

    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Applying MIUI DTS patches..."
        cp -a "${DTS_SOURCE}" "${DTS_BACKUP}"
        
        # Apply MIUI specific sed patches to dts
        sed -i 's/<154>/<1537>/g' ${DTS_SOURCE}/dsi-panel-j1s* || true
        sed -i 's/<154>/<1537>/g' ${DTS_SOURCE}/dsi-panel-j2* || true
        sed -i 's/<155>/<1544>/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true
        sed -i 's/<155>/<1545>/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/<155>/<1546>/g' ${DTS_SOURCE}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<155>/<1546>/g' ${DTS_SOURCE}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<71>/<710>/g' ${DTS_SOURCE}/dsi-panel-j1s* || true
        sed -i 's/<71>/<710>/g' ${DTS_SOURCE}/dsi-panel-j2* || true

        sed -i 's/\/\/ mi,mdss-dsi-pan-enable-smart-fps/mi,mdss-dsi-pan-enable-smart-fps/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/\/\/ mi,mdss-dsi-smart-fps-max_framerate/mi,mdss-dsi-smart-fps-max_framerate/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/\/\/ qcom,mdss-dsi-pan-enable-smart-fps/qcom,mdss-dsi-pan-enable-smart-fps/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/qcom,mdss-dsi-qsync-min-refresh-rate/\/\/qcom,mdss-dsi-qsync-min-refresh-rate/g' ${DTS_SOURCE}/dsi-panel* || true

        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-36-02-0c-dsc-video.dtsi || true
        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-37-02-0a-dsc-video.dtsi || true
        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-37-02-0b-dsc-video.dtsi || true
        sed -i 's/144 120 90 60/144 120 90 60 50 48 30/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true

        sed -i 's/\/\/39 00 00 00 00 00 03 51 03 FF/39 00 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 03 51 0D FF/39 00 00 00 00 00 03 51 0D FF/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 00 00/39 01 00 00 00 00 03 51 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-38-0c-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 01 00 03 51 03 FF/39 01 00 00 01 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 11 00 03 51 03 FF/39 01 00 00 11 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi || true
    fi

    echo "[*] Making defconfig: ${DEFCONFIG}..."
    make "${MAKE_OPTS[@]}" "${DEFCONFIG}"

    # ----------------------------------------------------
    # Configuration tweaks
    # ----------------------------------------------------
    
    # 1. Baseband-guard configuration (Always applied)
    echo "[*] Injecting Baseband-guard configuration..."
    scripts/config --file "${OUT_DIR}/.config" -e BBG

    # 2. KernelSU configurations
    if [ "$ENABLE_KSU" -eq 1 ]; then
        echo "[*] Injecting KernelSU & SUSFS configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e KSU \
            -e THREAD_INFO_IN_TASK \
            -e KSU_SUSFS
    fi

    # 3. MIUI configurations
    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Injecting MIUI specific configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            --set-str STATIC_USERMODEHELPER_PATH /system/bin/micd \
            -e PERF_CRITICAL_RT_TASK \
            -e SF_BINDER \
            -e OVERLAY_FS \
            -e MIGT \
            -e MIGT_ENERGY_MODEL \
            -e MIHW \
            -e PACKAGE_RUNTIME_INFO \
            -e BINDER_OPT \
            -e KPERFEVENTS \
            -e PERF_HUMANTASK \
            -d LTO_CLANG \
            -e LTO_NONE \
            -d SHADOW_CALL_STACK \
            -e XIAOMI_MIUI \
            -d MI_MEMORY_SYSFS \
            -e TASK_DELAY_ACCT \
            -e MIUI_ZRAM_MEMORY_TRACKING \
            -e PERF_HELPER \
            -e BOOTUP_RECLAIM \
            -e MI_RECLAIM \
            -e RTMM \
            -e MILLET_CGROUP \
            -e MILLET_SIG \
            -e MILLET_BINDER \
            -e MILLET_PKG \
            -e MILLET_BINDER_GKI \
            -e MILLET_CORE \
            -e MILLET_HS \
            -e BINDER_PRIO \
            -d REKERNEL \
            -d REKERNEL_NETWORK
    fi

    # 4. AOSP configurations
    if [ "$OS_TYPE" == "aosp" ]; then
        echo "[*] Injecting AOSP specific configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e REKERNEL \
            -e REKERNEL_NETWORK
    fi

    # 5. DroidSpaces configurations (alioth only)
    if [ "$DEVICE_NAME" == "alioth" ]; then
        echo "[*] Injecting DroidSpaces namespace and container configs for ${DEVICE_NAME}..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e SYSCTL \
            -e SYSVIPC \
            -e POSIX_MQUEUE \
            -e NAMESPACES \
            -e PID_NS \
            -e UTS_NS \
            -e IPC_NS \
            -e SECCOMP \
            -e SECCOMP_FILTER \
            -e CGROUPS \
            -e CGROUP_DEVICE \
            -e CGROUP_SCHED \
            -e FAIR_GROUP_SCHED \
            -e CGROUP_FREEZER \
            -e CGROUP_NET_PRIO \
            -e MEMCG \
            -e MEMCG_SWAP \
            -e CFS_BANDWIDTH \
            -e CGROUP_PIDS \
            -e CGROUP_CPUACCT \
            -e DEVTMPFS \
            -d DEVTMPFS_MOUNT \
            -e OVERLAY_FS \
            -e TMPFS_POSIX_ACL \
            -e TMPFS_XATTR \
            -e FW_LOADER \
            -e FW_LOADER_USER_HELPER \
            -e FW_LOADER_COMPRESS \
            -e NET_NS \
            -e VETH \
            -e BRIDGE \
            -e NETFILTER \
            -e BRIDGE_NETFILTER \
            -e NETFILTER_ADVANCED \
            -e NF_CONNTRACK \
            -e IP_NF_IPTABLES \
            -e IP_NF_FILTER \
            -e NF_NAT \
            -e NF_TABLES \
            -e IP_NF_TARGET_MASQUERADE \
            -e NETFILTER_XT_TARGET_MASQUERADE \
            -e NETFILTER_XT_TARGET_TCPMSS \
            -e NETFILTER_XT_MATCH_ADDRTYPE \
            -e NF_CONNTRACK_NETLINK \
            -e NF_NAT_REDIRECT \
            -e IP_ADVANCED_ROUTER \
            -e IP_MULTIPLE_TABLES \
            -e IPV6 \
            -e IPV6_MULTIPLE_TABLES \
            -e IP6_NF_IPTABLES \
            -e IP6_NF_FILTER \
            -e IP6_NF_MANGLE \
            -e IP6_NF_NAT \
            -e IP6_NF_TARGET_MASQUERADE \
            -d ANDROID_PARANOID_NETWORK \
            -e USER_NS
    fi

    # We always need to re-evaluate dependencies because BBG is injected unconditionally
    echo "[*] Updating config (make olddefconfig)..."
    make "${MAKE_OPTS[@]}" olddefconfig

    # Verify DroidSpaces configs survived olddefconfig (alioth only)
    if [ "$DEVICE_NAME" == "alioth" ]; then
        echo "[*] Verifying critical configs in ${OUT_DIR}/.config..."
        local NS_FAIL=0
        for cfg in CONFIG_NAMESPACES CONFIG_SYSVIPC CONFIG_PID_NS CONFIG_IPC_NS CONFIG_UTS_NS CONFIG_USER_NS CONFIG_NET_NS CONFIG_DEVTMPFS CONFIG_OVERLAY_FS CONFIG_CGROUPS; do
            if grep -qx "${cfg}=y" "${OUT_DIR}/.config"; then
                echo "    [+] ${cfg}=y"
            else
                echo "    [!] ${cfg} is NOT set in final .config"
                NS_FAIL=1
            fi
        done
        
        # ANDROID_PARANOID_NETWORK must be disabled
        if grep -qx "CONFIG_ANDROID_PARANOID_NETWORK=y" "${OUT_DIR}/.config"; then
            echo "    [!] CONFIG_ANDROID_PARANOID_NETWORK is still y"
            NS_FAIL=1
        else
            echo "    [+] CONFIG_ANDROID_PARANOID_NETWORK is not set"
        fi

        if [ "$NS_FAIL" -ne 0 ]; then
            echo "[!] Error: required configs missing or incorrect for ${DEVICE_NAME} (${OS_TYPE}). Aborting build."
            exit 1
        fi
    fi

    # ----------------------------------------------------
    # Compilation
    # ----------------------------------------------------
    echo "[*] Building kernel..."
    make "${MAKE_OPTS[@]}" 

    # Restore DTS backup for MIUI
    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Restoring DTS backups..."
        rm -rf "${DTS_SOURCE}"
        mv "${DTS_BACKUP}" "${DTS_SOURCE}"
    fi

    echo "==========================================="
    if [ -f "${OUT_DIR}/arch/arm64/boot/Image" ]; then
        echo "[+] $OS_TYPE Build Successful!"
        echo "[+] Kernel Image path: ${OUT_DIR}/arch/arm64/boot/Image"

        local DEST_DIR="${ARTIFACT_DIR}/${OS_TYPE}"
        mkdir -p "${DEST_DIR}"

        echo "[*] Collecting artifacts for ${OS_TYPE}..."
        cp "${OUT_DIR}/arch/arm64/boot/Image" "${DEST_DIR}/Image"
        cp "${OUT_DIR}/arch/arm64/boot/dtb" "${DEST_DIR}/dtb"

        if [ -f "${OUT_DIR}/arch/arm64/boot/dtbo.img" ]; then
            cp "${OUT_DIR}/arch/arm64/boot/dtbo.img" "${DEST_DIR}/dtbo.img"
        else
            echo "[!] dtbo.img not found for ${OS_TYPE} (skipped)"
        fi

        echo "[+] ${OS_TYPE} artifacts collected in: ${DEST_DIR}"
        ls -lh "${DEST_DIR}"

        local KSU_TAG="NoKSU"
        if [ "$ENABLE_KSU" -eq 1 ]; then
            KSU_TAG="KSU"
        fi
        local ZIP_NAME="APTKernel_${DEVICE_NAME}_${OS_TYPE}_${KSU_TAG}.zip"
        echo "[*] Packaging ${ZIP_NAME}..."
        rm -f "${KERNEL_DIR}/${ZIP_NAME}"
        (cd "${DEST_DIR}" && zip -r "${KERNEL_DIR}/${ZIP_NAME}" .)
        echo "[+] Packaged: ${KERNEL_DIR}/${ZIP_NAME}"
    else
        echo "[-] $OS_TYPE Build Failed. Kernel Image not found."
        exit 1
    fi
}

# ==========================================
# Execute builds based on target OS
# ==========================================
if [ "$TARGET_OS" == "aosp" ] || [ "$TARGET_OS" == "both" ]; then
    build_target "aosp"
fi

if [ "$TARGET_OS" == "miui" ] || [ "$TARGET_OS" == "both" ]; then
    build_target "miui"
fi

echo "==========================================="
echo "[*] ccache stats:"
ccache -s
echo "[+] All requested builds completed!"
