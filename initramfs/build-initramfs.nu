#!/usr/bin/env -S nu

# Build an armhf initramfs containing:
#   - /bin/busybox (static) + applet symlinks used by your init
#   - /sbin/cryptsetup (+ its libs) for optional LUKS path
#   - /init from initramfs/resources/initramfs-init
#
# Output:
#   build/armhf/initramfs-armhf.cpio.gz
#
# Works in two modes:
#   1) With Docker (containerized, cross-building on macOS/arm64, etc.)
#   2) Natively (on target hardware or any Debian-ish system without Docker)

# ---------------- config (override via env if you like) ----------------
let TARGET_ARCH = "armhf"
let SUITE       = (try { $env.SUITE } catch { "bookworm" })
let MIRROR      = (try { $env.MIRROR } catch { "http://deb.debian.org/debian" })

# ---------------- layout (based on your repo) ----------------
let HERE            = ($env.FILE_PWD | default (pwd))
let RES_DIR         = ($HERE | path join "resources")
let INIT_SCRIPT     = ($RES_DIR | path join "initramfs-init")

let BUILD_DIR       = ($HERE | path join "build" "armhf")
let STAGE_DIR       = ($BUILD_DIR | path join "initramfs-stage")
let OUT_IMAGE       = ($BUILD_DIR | path join "initramfs-armhf.cpio.gz")

# ---------------- helpers ----------------
def log [msg] { print $"[initramfs] ($msg)" }
def have [cmd] { not (which $cmd | is-empty) }
def ensure-dirs [] { [ $BUILD_DIR ] | each {|d| if (not ($d | path exists)) { mkdir $d } } }

# Map a host path under $HERE to the container’s /w mount path
def to-container-path [p: string] {
  let rel = ($p | path relative-to $HERE)
  if ($rel == ".") { "/w" } else { ("/w" | path join $rel) }
}

# Simple docker runner (root in container; we chown the outputs back)
def docker-run-root [cmd: string] {
  (^docker run --rm --privileged
    -e $"HOST_UID=(id -u)"
    -e $"HOST_GID=(id -g)"
    -v $"($HERE):/w"
    -w /w
    $"debian:($SUITE)"
    bash -lc $cmd)
}

# ---------------- docker build (cross) ----------------
def build-initramfs-docker [] {
  if (not (have "docker")) {
    error make { msg: "Docker not found (needed for container build). Use native mode on target, or install Docker." }
  }
  if (not ($INIT_SCRIPT | path exists)) {
    error make { msg: $"Missing init script: ($INIT_SCRIPT)" }
  }

  ensure-dirs
  do -i { rm -rf $STAGE_DIR }
  mkdir $STAGE_DIR

  let stage_c = (to-container-path $STAGE_DIR)
  let init_c  = (to-container-path $INIT_SCRIPT)
  let out_c   = (to-container-path $OUT_IMAGE)

  log $"Building armhf initramfs \(Docker\) → ($OUT_IMAGE)"

  docker-run-root $"
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive

    apt-get update
    apt-get install -y --no-install-recommends ca-certificates gnupg dpkg-dev cpio gzip xz-utils

    dpkg --add-architecture ($TARGET_ARCH)
    printf 'deb ($MIRROR) ($SUITE) main\\n' > /etc/apt/sources.list
    apt-get update

    mkdir -p /tmp/aptcache/archives

    apt-get -o Dir::Cache::archives=/tmp/aptcache/archives \\
            -y --no-install-recommends --download-only install \\
            busybox-static:($TARGET_ARCH) cryptsetup:($TARGET_ARCH)

    mkdir -p '($stage_c)'
    for deb in /tmp/aptcache/archives/*.deb; do
      dpkg-deb -x \"$deb\" '($stage_c)'
    done

    mkdir -p '($stage_c)/bin' '($stage_c)/sbin' '($stage_c)/proc' '($stage_c)/sys' '($stage_c)/dev' '($stage_c)/newroot'

    ln -sf /bin/busybox '($stage_c)/bin/sh'
    ln -sf /bin/busybox '($stage_c)/bin/mount'
    ln -sf /bin/busybox '($stage_c)/bin/cat'
    ln -sf /bin/busybox '($stage_c)/bin/echo'
    ln -sf /bin/busybox '($stage_c)/bin/grep'
    ln -sf /bin/busybox '($stage_c)/bin/sleep'
    ln -sf /bin/busybox '($stage_c)/bin/setsid'
    ln -sf /bin/busybox '($stage_c)/sbin/switch_root'
    ln -sf /bin/busybox '($stage_c)/sbin/blkid'

    install -Dm755 '($init_c)' '($stage_c)/init'

    \(cd '($stage_c)' && find . | cpio -o -H newc | gzip -9 > '($out_c)'\)
    

    chown -R ${HOST_UID}:${HOST_GID} '($out_c)'
  "

  log $"Done: ($OUT_IMAGE)"
}

# ---------------- native build (no Docker) ----------------
def build-initramfs-native [] {
  if (not ($INIT_SCRIPT | path exists)) {
    error make { msg: $"Missing init script: ($INIT_SCRIPT)" }
  }

  # Required host tools
  for t in [ "apt-get" "dpkg-deb" "cpio" "gzip" ] {
    if (not (have $t)) {
      error make { msg: $"Native build requires ($t); please install it (e.g., sudo apt-get install ($t))." }
    }
  }

  ensure-dirs
  do -i { rm -rf $STAGE_DIR }
  mkdir $STAGE_DIR

  let host_arch = (^dpkg --print-architecture | str trim)
  let suffix = (if $host_arch == $TARGET_ARCH { "" } else { $":($TARGET_ARCH)" })

  let tmpcache = ($BUILD_DIR | path join "aptcache")
  if (not ($tmpcache | path exists)) { mkdir $tmpcache }

  log $"Building armhf initramfs (native) → ($OUT_IMAGE)"
  log $"Host arch=($host_arch)  target=($TARGET_ARCH)  suffix=($suffix | str trim)"

  # Build a single bash command that:
  #  - optionally 'sudo -n true' to see if we can update (no password prompt); if not, skip update
  #  - apt-get download busybox-static(:arch) cryptsetup(:arch)
  #  - dpkg-deb -x each .deb into STAGE_DIR
  let stage_q = ($STAGE_DIR | str replace -a "'" "'\"'\"'")
  let init_q  = ($INIT_SCRIPT | str replace -a "'" "'\"'\"'")
  let out_q   = ($OUT_IMAGE | str replace -a "'" "'\"'\"'")
  let cache_q = ($tmpcache | str replace -a "'" "'\"'\"'")

  let pkgspec_busy = (if $suffix == "" { "busybox-static" } else { $"busybox-static($suffix)" })
  let pkgspec_crypt = (if $suffix == "" { "cryptsetup" } else { $"cryptsetup($suffix)" })

  let cmd = $"
    set -euo pipefail

    # Try to refresh indexes non-interactively; ignore if we can't sudo without a tty
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
      sudo apt-get update || true
    else
      apt-get update || true
    fi

    rm -rf '$cache_q'
    mkdir -p '$cache_q'
    cd '$cache_q'

    # Download armhf binaries only; do NOT install on host
    apt-get download ($pkgspec_busy) ($pkgspec_crypt)

    mkdir -p '$stage_q'
    for deb in ./*.deb; do
      dpkg-deb -x \"$deb\" '$stage_q'
    done

    mkdir -p '$stage_q/bin' '$stage_q/sbin' '$stage_q/proc' '$stage_q/sys' '$stage_q/dev' '$stage_q/newroot'

    ln -sf /bin/busybox '$stage_q/bin/sh'
    ln -sf /bin/busybox '$stage_q/bin/mount'
    ln -sf /bin/busybox '$stage_q/bin/cat'
    ln -sf /bin/busybox '$stage_q/bin/echo'
    ln -sf /bin/busybox '$stage_q/bin/grep'
    ln -sf /bin/busybox '$stage_q/bin/sleep'
    ln -sf /bin/busybox '$stage_q/bin/setsid'
    ln -sf /bin/busybox '$stage_q/sbin/switch_root'
    ln -sf /bin/busybox '$stage_q/sbin/blkid'

    install -Dm755 '$init_q' '$stage_q/init'

    \(cd '$stage_q' && find . | cpio -o -H newc | gzip -9 > '$out_q'\)
  "

  ^bash -lc $cmd
  log $"Done: ($OUT_IMAGE)"
}

# ---------------- entrypoint ----------------
def main [] {
  # Prefer Docker if present (for hermetic cross-builds).
  # If absent, fall back to native (works on target hardware or any Debian-ish box).
  if (have "docker") {
    build-initramfs-docker
  } else {
    build-initramfs-native
  }
}

main
