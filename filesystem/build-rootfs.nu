#!/usr/bin/env -S nu
# make-rootfs.nu — build all packages, then create an armhf Debian rootfs with pbuilder
#
# Usage:
#   ./make-rootfs.nu                 # always rebuild packages, then rootfs
#   ./make-rootfs.nu --skip-built    # skip building packages that already have .deb
#   ./make-rootfs.nu clean

# ------------- config -------------
let TARGET_ARCH = "armhf"
let SUITE       = (try { $env.SUITE } catch { "bookworm" })
let MIRROR      = (try { $env.MIRROR } catch { "http://deb.debian.org/debian" })

# ------------- layout -------------
let HERE          = ($env.FILE_PWD | default (pwd))
let PKG_ROOT      = ($HERE | path join "packages")
let RES_DIR       = ($HERE | path join "resources")

let RC_FILE       = ($RES_DIR | path join "pbuilder" "prawnos-pbuilder-armhf.rc")
let HOOK_DIR      = ($RES_DIR | path join "pbuilder" "hooks")

let BUILD_DIR     = ($HERE | path join "build" "armhf")
let LOGS_DIR      = ($BUILD_DIR | path join "logs")
let REPO_DIR      = ($BUILD_DIR | path join "local-apt")
let CHROOT_TGZ    = ($BUILD_DIR | path join $"prawnos-pbuilder-($TARGET_ARCH)-base.tgz")
let OUT_DIR       = ($HERE | path join "build" "armhf-rootfs")
let ROOTFS_DIR    = ($OUT_DIR | path join $"rootfs-($SUITE)-($TARGET_ARCH)")
let ROOTFS_TAR    = ($OUT_DIR | path join $"rootfs-($SUITE)-($TARGET_ARCH).tar.xz")

let ROOT_PKGS = [
  "ca-certificates" "curl" "wget" "less" "procps" "net-tools" "ifupdown" "systemd-sysv" "sudo"
  "flashmap" "mosys" "prawnos-general-config" "prawnos-veyron-config"
]

# ------------- helpers -------------
def log [msg] { print $"[rootfs] ($msg)" }
def have [cmd] { not (which $cmd | is-empty) }
def ensure-dirs [] { [ $BUILD_DIR $LOGS_DIR $REPO_DIR $OUT_DIR ] | each {|d| if (not ($d | path exists)) { mkdir $d } } }

# map a host path under $HERE to the container’s /w mount path
def to-container-path [p: string] {
  let rel = ($p | path relative-to $HERE)
  if ($rel == ".") { "/w" } else { ("/w" | path join $rel) }
}

# ------------- package table -------------
def package-table [] {
  [
    { dir: "flashmap",               script: "build-flashmap.nu",                deb_glob: "*_armhf.deb" }
    { dir: "mosys",                  script: "build-mosys.nu",                   deb_glob: "*_armhf.deb" }
    { dir: "prawnos-general-config", script: "build-prawnos-general-config.nu",  deb_glob: "*_all.deb"   }
    { dir: "prawnos-veyron-config",  script: "build-veyron-config.nu",           deb_glob: "*_all.deb"   }
  ]
}

def pkg-built? [row] {
  let patt = ($PKG_ROOT | path join $row.dir $row.deb_glob)
  (glob $patt | length) > 0
}

# ------------- build packages -------------
def build-all-packages [--skip-built = false] {
  let fs_build = ($HERE | path join "build-filesystem.nu")

  if ($fs_build | path exists) and (not $skip_built) {
    log "Building packages via ./build-filesystem.nu…"
    ^nu -c "./build-filesystem.nu build"
    log "Packages built."
    return
  }

  let pkgs = (package-table)

  if $skip_built {
    let missing = ($pkgs | where {|p| not (pkg-built? $p) })
    if (($missing | length) == 0) {
      log "All package .deb files already exist — skipping package builds."
      return
    }
    let first = ($pkgs | get 0)
    if (not (pkg-built? $first)) {
      let p0 = ($PKG_ROOT | path join $first.dir $first.script)
      if ($p0 | path exists) {
        log $"Building missing package: ($first.dir)…"
        ^nu -c $"cd ($PKG_ROOT | path join $first.dir); ./($first.script)"
      }
    }
    let rest = ($pkgs | skip 1 | where {|p| not (pkg-built? $p) })
    if (($rest | length) > 0) {
      let results = ($rest | par-each --keep-order {|r|
        let p = ($PKG_ROOT | path join $r.dir $r.script)
        try {
          if ($p | path exists) {
            log $"Building missing package: ($r.dir)…"
            ^nu -c $"cd ($PKG_ROOT | path join $r.dir); ./($r.script)"
          }
          { name: $r.dir, ok: true, err: "" }
        } catch {|e| { name: $r.dir, ok: false, err: ($e.msg | default "failed") } }
      })
      let failed = ($results | where ok == false)
      if (($failed | length) > 0) {
        print "\n[!] Package build failures:"
        $failed | each {|f| print $"  - ($f.name): ($f.err)" }
        exit 1
      }
    }
    log "Missing packages built."
    return
  }

  log "Building packages directly…"
  let first = ($pkgs | get 0)
  let rest  = ($pkgs | skip 1)

  if (($PKG_ROOT | path join $first.dir $first.script) | path exists) {
    ^nu -c $"cd ($PKG_ROOT | path join $first.dir); ./($first.script)"
  }
  let results = ($rest | par-each --keep-order {|r|
    let p = ($PKG_ROOT | path join $r.dir $r.script)
    try {
      if ($p | path exists) { ^nu -c $"cd ($PKG_ROOT | path join $r.dir); ./($r.script)" }
      { name: $r.dir, ok: true, err: "" }
    } catch {|e| { name: $r.dir, ok: false, err: ($e.msg | default "failed") } }
  })
  let failed = ($results | where ok == false)
  if (($failed | length) > 0) {
    print "\n[!] Package build failures:"
    $failed | each {|f| print $"  - ($f.name): ($f.err)" }
    exit 1
  }

  log "Packages built."
}

# ------------- local apt repo -------------
def make-local-repo [] {
  ensure-dirs
  log $"Collecting debs into: ($REPO_DIR)"

  ls -s $PKG_ROOT
  | where type == "dir"
  | get name
  | each {|d|
      let debs = (
        (glob ($PKG_ROOT | path join $d "*_armhf.deb")) ++ (glob ($PKG_ROOT | path join $d "*_all.deb"))
      ) | sort | reverse
      if (($debs | length) > 0) { $debs | each {|f| cp -f $f $REPO_DIR } }
    }

  if (have "dpkg-scanpackages") {
    log "Generating Packages.gz… (native)"
    ^bash -lc $"cd '($REPO_DIR)'; dpkg-scanpackages . | tee Packages | gzip -9 > Packages.gz"
  } else {
    if (not (have "docker")) {
      error make { msg: "Neither dpkg-scanpackages nor docker found; cannot index local repo." }
    }
    let uid = (id -u); let gid = (id -g)
    log "[docker] Generating Packages.gz…"
    (^docker run --rm
      -e $"HOST_UID=($uid)"
      -e $"HOST_GID=($gid)"
      -v $"($REPO_DIR):/repo"
      -w /repo
      debian:bookworm
      bash -lc $"
        set -euo pipefail;
        mkdir -p /var/lib/apt/lists/partial;
        apt-get update;
        apt-get install -y --no-install-recommends dpkg-dev gzip;
        dpkg-scanpackages . | tee Packages | gzip -9 > Packages.gz;
        chown -R ($uid):($gid) /repo;
      ")
  }

  log "Local repo ready."

  # Sanity check: ensure at least one index exists and is non-empty
  if not (($REPO_DIR | path join "Packages") | path exists) and not (($REPO_DIR | path join "Packages.gz") | path exists) {
    error make { msg: $"Local repo indexing failed — missing Packages/Packages.gz in ($REPO_DIR)" }
  }
  if (($REPO_DIR | path join "Packages") | path exists) and ((ls -s $"($REPO_DIR)/Packages").size? | default 0) == 0 {
    error make { msg: $"Local repo Packages is empty: ($REPO_DIR)/Packages" }
  }
}

def assert-localrepo-visible-in-docker [] {
  docker-run-root "set -eu; echo '== /localrepo :' ; ls -lA /localrepo || true; test -s /localrepo/Packages -o -s /localrepo/Packages.gz || { echo 'ERROR: /localrepo/Packages* not found INSIDE container.' 1>&2; exit 12; }"
}

# ------------- pbuilder (native) -------------
def pbuilder-create-native [] {
  if (not ($RC_FILE | path exists)) { error make { msg: $"Missing rc file: ($RC_FILE)" } }
  if (not ($HOOK_DIR | path exists)) { log "[warn] hook dir not found; continuing…" }
  log "Creating pbuilder base (native)…"
  (^sudo env DEBIAN_FRONTEND=noninteractive pbuilder create
    --basetgz $CHROOT_TGZ
    --configfile $RC_FILE
    --distribution $SUITE
    --mirror $MIRROR
    --othermirror $"deb [trusted=yes arch=($TARGET_ARCH)] file:/localrepo ./"
    --bindmounts $REPO_DIR
    --hookdir $HOOK_DIR)
}

def pbuilder-update-native [] {
  log "Updating pbuilder base (native)…"
  (^sudo env DEBIAN_FRONTEND=noninteractive pbuilder update
    --basetgz $CHROOT_TGZ
    --configfile $RC_FILE
    --othermirror $"deb [trusted=yes arch=($TARGET_ARCH)] file:/localrepo ./"
    --bindmounts $REPO_DIR
    --hookdir $HOOK_DIR)
}

def pbuilder-install-native [] {
  let exec_sh = ($BUILD_DIR | path join "install-in-chroot.sh")
  (["#!/bin/sh -e"
    "export DEBIAN_FRONTEND=noninteractive"
    "apt-get update"
    $"apt-get install -y --no-install-recommends {($ROOT_PKGS | str join ' ')}"
    "apt-get clean"
  ] | str join "\n" | save --force $exec_sh)
  ^chmod +x $exec_sh

  log "Installing packages inside chroot (native)…"
  (^sudo env DEBIAN_FRONTEND=noninteractive pbuilder execute
    --basetgz $CHROOT_TGZ
    --configfile $RC_FILE
    --othermirror $"deb [trusted=yes arch=($TARGET_ARCH)] file:/localrepo ./"
    --bindmounts $REPO_DIR
    --hookdir $HOOK_DIR
    -- $exec_sh)

  (^sudo pbuilder update --basetgz $CHROOT_TGZ --configfile $RC_FILE)
}

# ------------- docker helpers & pbuilder -------------
def docker-run-root [cmd: string] {
  (^docker run --rm --privileged
    -v $"($HERE):/w"
    -v $"($REPO_DIR):/localrepo"
    -w /w
    $"debian:($SUITE)"
    /bin/bash -lc $cmd)
}

def pbuilder-create-docker [] {
  if (not ($RC_FILE | path exists)) { error make { msg: $"Missing rc file: ($RC_FILE)" } }
  log "[docker] Creating pbuilder base…"

  let rc_c      = (to-container-path $RC_FILE)
  let hook_c    = (to-container-path $HOOK_DIR)
  let tgz_c     = (to-container-path $CHROOT_TGZ)
  let tgz_dir_c = ($tgz_c | path dirname)

  docker-run-root $"
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends debconf-utils
    printf 'pbuilder\\tdefault_mirror\\tstring\\t($MIRROR)\\n' | debconf-set-selections
    printf 'pbuilder\\tmirrorsite\\tstring\\t($MIRROR)\\n'     | debconf-set-selections
    apt-get install -y --no-install-recommends pbuilder debootstrap dpkg-dev gnupg qemu-user-static ca-certificates
    mkdir -p '($tgz_dir_c)'
    pbuilder create \\
      --basetgz '($tgz_c)' \\
      --configfile '($rc_c)' \\
      --distribution '($SUITE)' \\
      --mirror '($MIRROR)' \\
      --othermirror 'deb [trusted=yes arch=($TARGET_ARCH)] file:/localrepo ./' \\
      --bindmounts '/localrepo' \\
      --hookdir '($hook_c)'
  "
  assert-localrepo-visible-in-docker
}

def pbuilder-update-docker [] {
  log "[docker] Updating pbuilder base…"

  let rc_c  = (to-container-path $RC_FILE)
  let tgz_c = (to-container-path $CHROOT_TGZ)

  docker-run-root $"
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends debconf-utils
    printf 'pbuilder\\tdefault_mirror\\tstring\\t($MIRROR)\\n' | debconf-set-selections
    printf 'pbuilder\\tmirrorsite\\tstring\\t($MIRROR)\\n'     | debconf-set-selections
    apt-get install -y --no-install-recommends pbuilder qemu-user-static
    pbuilder update \\
      --basetgz '($tgz_c)' \\
      --configfile '($rc_c)' \\
      --othermirror 'deb [trusted=yes arch=($TARGET_ARCH)] file:/localrepo ./' \\
      --bindmounts '/localrepo'
  "
  assert-localrepo-visible-in-docker
}

def pbuilder-install-docker [] {
  let exec_sh   = ($BUILD_DIR | path join "install-in-chroot.sh")
  let exec_sh_c = (to-container-path $exec_sh)
  let tgz_c     = (to-container-path $CHROOT_TGZ)
  let rc_c      = (to-container-path $RC_FILE)
  let hook_c    = (to-container-path $HOOK_DIR)

  (["#!/bin/sh -e"
    "export DEBIAN_FRONTEND=noninteractive"
    "apt-get update"
    $"apt-get install -y --no-install-recommends ($ROOT_PKGS | str join ' ')"
    "apt-get clean"
  ] | str join "\n" | save --force $exec_sh)
  ^chmod +x $exec_sh

  log "[docker] Installing packages in chroot…"
  docker-run-root $"
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends debconf-utils
    printf 'pbuilder\\tdefault_mirror\\tstring\\t($MIRROR)\\n' | debconf-set-selections
    printf 'pbuilder\\tmirrorsite\\tstring\\t($MIRROR)\\n'     | debconf-set-selections
    apt-get install -y --no-install-recommends pbuilder qemu-user-static
    chmod +x '($exec_sh_c)'
    pbuilder execute \\
      --basetgz '($tgz_c)' \\
      --configfile '($rc_c)' \\
      --othermirror 'deb [trusted=yes arch=($TARGET_ARCH)] file:/localrepo ./' \\
      --bindmounts '/localrepo' \\
      --hookdir '($hook_c)' \\
      -- '($exec_sh_c)'
    pbuilder update \\
    --basetgz '($tgz_c)' \\
    --configfile '($rc_c)' \\
    --othermirror 'deb [trusted=yes arch=($TARGET_ARCH)] file:/localrepo ./' \\
    --bindmounts '/localrepo' \\
    --hookdir '($hook_c)'
  "
  
  assert-localrepo-visible-in-docker
}

# ------------- export rootfs -------------
def export-rootfs [] {
  if (not ($CHROOT_TGZ | path exists)) {
    error make { msg: $"Base chroot not found: ($CHROOT_TGZ)" }
  }
  if (not (have "docker")) {
    error make { msg: "Cannot export rootfs on macOS without Docker (device nodes). Install Docker or run on Linux." }
  }
  if (not ($OUT_DIR | path exists)) { mkdir $OUT_DIR }

  let uid   = (id -u)
  let gid   = (id -g)
  let tgz_c = (to-container-path $CHROOT_TGZ)
  let tar_c = (to-container-path $ROOTFS_TAR)

  log $"Packing rootfs tar.xz inside container → ($ROOTFS_TAR)"
  (^docker run --rm --privileged
    -e $"HOST_UID=($uid)"
    -e $"HOST_GID=($gid)"
    -v $"($HERE):/w"
    -w /w
    $"debian:($SUITE)"
    bash -lc $"
      set -euo pipefail
      apt-get update
      apt-get install -y --no-install-recommends xz-utils
      mkdir -p /tmp/rootfs
      tar -C /tmp/rootfs -xzf '($tgz_c)'
      tar -C /tmp/rootfs -cJf '($tar_c)' .
      chown \${HOST_UID}:\${HOST_GID} '($tar_c)'
      rm -rf /tmp/rootfs
    ")
  log $"Rootfs archive ready: ($ROOTFS_TAR)"
}

# ------------- top-level -------------
def clean [] {
  do -i { rm -rf $BUILD_DIR $OUT_DIR }
  log "clean complete."
}

def build-rootfs [--skip-built = false] {
  ensure-dirs
  log $"Using resources:  rc=($RC_FILE)  hooks=($HOOK_DIR)"
  build-all-packages --skip-built=$skip_built
  make-local-repo

  if (have "pbuilder") and (have "debootstrap") {
    pbuilder-create-native
    pbuilder-update-native
    pbuilder-install-native
  } else {
    log "pbuilder not present natively — using Docker fallback…"
    pbuilder-create-docker
    pbuilder-update-docker
    pbuilder-install-docker
  }

  export-rootfs
  log "All done."
}

def main [command?: string, --skip-built = false] {
  match ($command | default "build-rootfs") {
    "build-rootfs" => { build-rootfs --skip-built=$skip_built }
    "clean"        => { clean }
    _              => { error make { msg: "Usage: build-rootfs [--skip-built] | clean" } }
  }
}
