#!/usr/bin/env bash
# Add Mesa (built by gfx/build-mesa.sh) to the vendor partition and make the GL/Vulkan driver
# selectable at boot (androidboot.churro.gfx=native|mesa), instead of the hardcoded
# ro.hardware.egl=angle / ro.hardware.vulkan=intel (Intel Gen12+ only).
# Usage: patch-vendor.sh <extracted vendor tree>       env: CHURRO_MESA=<mesa install dir>
set -euo pipefail
. "$(dirname "$0")/../../lib/note.sh"
V=$1
M=${CHURRO_MESA:?set CHURRO_MESA to the meson DESTDIR of gfx/build-mesa.sh}
# the drivers live under meson's default prefix; the VA install (va-libs-path) creates further
# lib64 dirs, so find-by-name must not be used here (it once picked $M/lib64 and silently
# skipped the whole Mesa install: no EGL/Vulkan in the image, SurfaceFlinger abort loop)
L="$M/usr/local/lib64"
[ -f "$L/libEGL_mesa.so" ] || { echo "gfx-mesa: no Mesa drivers in $L" >&2; exit 1; }
SPHAL=u:object_r:same_process_hal_file:s0
put() { install -D -m 0644 -o root -g root "$1" "$2"; setfattr -n security.selinux -v "$SPHAL" "$2"; }

# 1. drivers: EGL/GLES (loaded by name from lib64/egl), Vulkan HALs (lib64/hw/vulkan.<name>.so)
mkdir -p "$V/lib64/egl"; setfattr -n security.selinux -v u:object_r:vendor_file:s0 "$V/lib64/egl"
for f in "$L"/libEGL_mesa.so "$L"/libGLESv1_CM_mesa.so "$L"/libGLESv2_mesa.so; do
  [ -f "$f" ] && put "$f" "$V/lib64/egl/$(basename "$f")"; done
# Vulkan drivers are big (~20 MB each): NVK (GL on NVIDIA Kepler+ is Zink on top of it), hasvk
# (Intel Gen7-8: Ivy Bridge, Haswell, Broadwell; Google's camera HAL and Chrome need Vulkan),
# RADV (AMD, the amd mode: ANGLE + Skia on it) + any requested ones (CHURRO_MESA_VULKAN)
vks=()
for vk in nouveau intel_hasvk radeon ${CHURRO_MESA_VULKAN:-}; do
  [ -f "$L/libvulkan_$vk.so" ] && put "$L/libvulkan_$vk.so" "$V/lib64/hw/vulkan.$vk.so" && vks+=("$V/lib64/hw/vulkan.$vk.so")
done
# hasvk's GPUs for the boot menu (lib/esp.sh picks ro.hardware.vulkan by device ID): Mesa's own
# PCI ID tables, platforms ivb/byt/hsw (Gen7/7.5) and bdw/chv (Gen8).
. "$(dirname "$0")/../../versions.env"
P=$(dirname "$M")/mesa-$MESA_VER/include/pci_ids
if [ -n "${CHURRO_HASVK_IDS:-}" ]; then
  sed -nE 's/^CHIPSET\(0x0*([0-9a-fA-F]+), *(ivb|byt|hsw|bdw|chv)[_,].*/\1/p' "$P"/crocus_pci_ids.h "$P"/iris_pci_ids.h > "$CHURRO_HASVK_IDS"
  [ -s "$CHURRO_HASVK_IDS" ] || { echo "no hasvk GPU IDs in $P" >&2; exit 1; }
  echo "   vendor: Vulkan hasvk for $(wc -l < "$CHURRO_HASVK_IDS") Intel Gen7-8 GPU IDs"
fi

# 2. their non-platform dependencies (libgallium-*.so, libdrm_amdgpu.so, ...), closure
# VA-API drivers (nouveau, virtio_gpu): Google's camera HAL (VcEffects) initializes libva at
# session open and unwraps a failed init (SIGABRT, docs/02); the image ships only Intel's iHD
# driver. Mesa installs them as symlinks to libgallium_dri.so (one lib, many entry points) -
# the closure below puts libgallium_dri.so in $V/lib64, so the in-image link is relative to it.
vas=()
for f in $(find "$M" -name "*_drv_video.so" | sort -u); do
  n=$(basename "$f")
  ln -sfn libgallium_dri.so "$V/lib64/$n"
  setfattr -h -n security.selinux -v "$SPHAL" "$V/lib64/$n"
  vas+=("$V/lib64/$n")
done
todo=("$V"/lib64/egl/*_mesa.so "${vks[@]}" "${vas[@]}"); added=""

# VA on nouveau: nouveau-zink-from-kepler.patch puts GL on Zink from Kepler on, but Zink has no
# VA-API, so nouveau_drv_video.so failed to init (G20AJ: va_openDriver returns 2; camera MJPEG
# decode, cros-codecs). The VA users take Mesa's classic nouveau pipe instead (getenv wins over
# the mesa.* properties these domains can't read anyway). Rewritten in place, not sed -i: that
# would drop the rc's SELinux label (see edit() below).
for rc in "$V"/etc/init/android.hardware.camera.provider-usb-service.android-desktop.rc \
          "$V"/etc/init/android.hardware.media.c2-cros-codecs-service.rc; do
  [ -f "$rc" ] || continue
  c=$(sed '/^service /a\    setenv NOUVEAU_USE_ZINK false' "$rc"); printf '%s\n' "$c" > "$rc"
done
# MJPEG in software for the camera: radeonsi's VCN JPEG decode took write permission faults on
# the camera's buffers (Radeon 780M: jpeg_dec ring reset, Mesa aborted the camera HAL), so the
# camera HAL doesn't see Mesa's JPEG decode (va-jpeg-opt-out.patch; no Mesa JPEG elsewhere:
# nouveau has none, Intel's native stack uses iHD). Video decode (cros-codecs) keeps VA.
rc=$V/etc/init/android.hardware.camera.provider-usb-service.android-desktop.rc
if [ -f "$rc" ]; then c=$(sed '/^service /a\    setenv CHURRO_VA_NO_JPEG 1' "$rc"); printf '%s\n' "$c" > "$rc"; fi
# Camera effects (portrait relight, background blur, face retouch; VcEffects): Google's config runs
# their models on the NPU, which only Googlebooks have and which is off here (intel_vpu blocked,
# churro.sh); LiteRT's NPU compile then fails, SetEffect stalls and the camera HAL aborts on every
# open while the effect stays switched on (Lenovo LOQ 15AHP9, docs/02). CPU instead: LiteRT's own
# CPU path (XNNPack), the one the face detector already uses. In place: keeps the SELinux label.
cfg=$V/etc/camera/effect_config_usb.json
if [ "${CHURRO_NPU:-false}" != true ] && grep -q '_litert_accelerator": *"Npu"' "$cfg" 2>/dev/null; then
  c=$(sed -E 's/(_litert_accelerator": *)"Npu"/\1"Cpu"/' "$cfg"); printf '%s\n' "$c" > "$cfg"
  echo "   vendor: camera effects on the CPU instead of the NPU ($(grep -c '"Cpu"' "$cfg") models)"
fi
while [ ${#todo[@]} -gt 0 ]; do
  f=${todo[0]}; todo=("${todo[@]:1}"); [ -f "$f" ] || continue
  for n in $(readelf -d "$f" | awk '/NEEDED/ {gsub(/[][]/, "", $NF); print $NF}'); do
    [ -e "$V/lib64/$n" ] && continue
    src=$(find "$M" "${CHURRO_MESA_SYSROOT:-/nonexistent}" -name "$n" -type f 2>/dev/null | head -1)
    [ -n "$src" ] || continue                       # LL-NDK (libc, liblog, libnativewindow, ...)
    put "$src" "$V/lib64/$n"; added="$added $n"; todo+=("$V/lib64/$n")
  done
done

# edit <sed script> <file>: rewrite in place. `sed -i` makes a new file, which drops the SELinux
# xattr on a non-SELinux build host (build.prop ended up without its SELinux label).
edit() { local c; c=$(sed -E "$1" "$2"); printf '%s\n' "$c" > "$2"; }
# 3. graphics props move from build.prop to boot-time selection (see zz-churro-gfx.rc)
grep -qE '^ro\.hardware\.(egl|vulkan)=' "$V/build.prop" || note "gfx-mesa: no ro.hardware.egl / ro.hardware.vulkan in vendor build.prop (set elsewhere? they must not override the boot-time choice)"
edit '/^(ro\.hardware\.egl|ro\.hardware\.vulkan|ro\.hwui\.use_vulkan|debug\.renderengine\.vulkan|debug\.renderengine\.backend)=/d' "$V/build.prop"
# drm_hwcomposer is set to require the KMS COLOR_PIPELINE plane property, which only Panther
# Lake-class display hardware has; elsewhere it rejects every plane. Generic PCs: off.
grep -q '^vendor\.hwc\.drm\.enable_color_pipeline=true$' "$V/build.prop" || note "gfx-mesa: no vendor.hwc.drm.enable_color_pipeline=true in vendor build.prop (renamed? the colour pipeline blanked the screen on other panels)"
edit 's/^vendor\.hwc\.drm\.enable_color_pipeline=true$/vendor.hwc.drm.enable_color_pipeline=false/' "$V/build.prop"
# Google tunes the composer for the Lenovo panel: colour mode 13, persistent HDR, log-gamma LUT.
# On generic panels that gives a colour cast / washed-out picture. Force SDR (as GBRUNCH does):
# colour mode 7, no persistent HDR, no log-gamma LUT. `>>` appends in place (keeps the xattr).
edit '/^vendor\.hwc\.drm\.(force_color_mode|persistent_hdr|use_log_gamma_lut)=/d' "$V/build.prop"
printf '%s\n' vendor.hwc.drm.force_color_mode=7 vendor.hwc.drm.persistent_hdr=false \
  vendor.hwc.drm.use_log_gamma_lut=false >> "$V/build.prop"
echo "   vendor: Mesa installed (+libs:$added)"

# 4. every DRM node is a GPU/display device. The image only labels card0/card1/renderD128/129;
# with simpledrm + vgem in front, the real GPU becomes card2 (labelled plain "device") and
# SurfaceFlinger/composer get SELinux denials -> abort loop. In place: keeps the file's xattr.
grep -q 'card\[0-9\]' "$V/etc/selinux/vendor_file_contexts" || cat >> "$V/etc/selinux/vendor_file_contexts" <<'EOF'
/dev/dri/card[0-9]+          u:object_r:gpu_device:s0
/dev/dri/renderD[0-9]+       u:object_r:gpu_device:s0
EOF

# 5. ueventd runs live uevents on a thread pool (parallel_ueventd_main_loop). When the GPU
# driver takes over from simpledrm, simpledrm's "remove card0" and the GPU's "add card0" belong
# to different devices but name the same node: run out of order, the remove deletes the new
# /dev/dri/card0 -> drm_hwcomposer finds no display, boots headless (~1 boot in 2). Sequential.
grep -q '^parallel_ueventd_main_loop enabled$' "$V/etc/ueventd.rc" || note "gfx-mesa: no 'parallel_ueventd_main_loop enabled' in vendor ueventd.rc (renamed or already off?)"
edit 's/^parallel_ueventd_main_loop enabled$/parallel_ueventd_main_loop disabled/' "$V/etc/ueventd.rc"

# 6. Mesa in the codec services (mediacodec domain: cros-codecs, VA-API on AMD/nouveau) reads
# its mesa.* options (vendor_mesa_prop, Google's label) and probes a few unlabelled names: denied
# hundreds of times per boot (AMD tester's log). Read its own options, keep the rest quiet.
S=$V/etc/selinux; P=$(cat "$S/plat_sepolicy_vers.txt")
if grep -q '(type vendor_mesa_prop)' "$S/vendor_sepolicy.cil"; then
  cat >> "$S/vendor_sepolicy.cil" <<CIL
; Project Churro gfx-mesa: Mesa options readable in the codec services
(allow mediacodec vendor_mesa_prop (file (read open getattr map)))
(dontaudit mediacodec default_prop_$P (file (read open getattr map)))
CIL
  rm -f "$S"/precompiled_sepolicy "$S"/precompiled_sepolicy.*.sha256
else note "gfx-mesa: no vendor_mesa_prop type in the vendor policy (renamed?): mediacodec's Mesa denials stay"; fi

# 7. Mesa's VA driver in the codec service lowers its worker threads' priority (sched_setscheduler),
# which the service's seccomp filter doesn't allow: SIGSYS abort + crash dump, 26-76 times per boot
# (AMD tester). Allowed; appended in place (keeps the file's SELinux label).
P=$V/etc/seccomp_policy/android.hardware.media.c2-cros-codecs-seccomp_policy
if [ -f "$P" ]; then
  grep -q '^sched_setscheduler:' "$P" || printf 'sched_setscheduler: 1\n' >> "$P"
else note "gfx-mesa: no cros-codecs seccomp policy (renamed?): Mesa's VA in the codec service may be killed for sched_setscheduler"; fi
