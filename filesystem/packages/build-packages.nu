#!/usr/bin/env -S nu

# build-packages.nu — replace pbuild/pbuilder_* with Nushell-based builders
#
# Commands:
#   ./fs-packages.nu build                 # build all packages (flashmap first, then others in parallel)
#   ./fs-packages.nu clean                 # clean all package dirs
#   ./fs-packages.nu install --target DIR  # copy built .debs into DIR
#   ./fs-packages.nu login                 # (optional) dev shell in debian:bookworm with cross toolchain
#   ./fs-packages.nu update                # (optional) preload toolchain layers to speed the first build
#
# Notes:
# - armhf only
# - uses each package's own Nushell build script:
#     flashmap/build-flashmap.nu
#     mosys/build-mosys.nu
#     prawnos-general-config/build-prawnos-general-config.nu
#     prawnos-veyron-config/build-veyron-config.nu
# - `mosys` depends on `flashmap` — we build flashmap first, then parallelize the rest.

# ---------------- constants ----------------
let TARGET_ARCH = "armhf"
let HERE = ($env.FILE_PWD | default (pwd))

# package table
let PKGS = [
  { name: "flashmap",                 dir: "flashmap",                 script: "build-flashmap.nu" }
  { name: "mosys",                    dir: "mosys",                    script: "build-mosys.nu" }
  { name: "prawnos-general-config",   dir: "prawnos-general-config",   script: "build-prawnos-general-config.nu" }
  { name: "prawnos-veyron-config",    dir: "prawnos-veyron-config",    script: "build-veyron-config.nu" }
]

# quick lookup
def pkg-row [name: string] {
  $PKGS | where name == $name | get 0?
}

# ---------------- helpers ----------------

def check-script [row: record] {
  let path = ($HERE | path join $row.dir $row.script)
  if (not ($path | path exists)) {
    error make { msg: $"Missing build script: ($path)" }
  }
  $path
}

def label [name msg] { print $"[($name)] ($msg)" }

def build-one [row: record] {
  let path = (check-script $row)
  label $row.name "build start…"
  # stream stdout/stderr as-is:
  do -i {
    ^nu -c $"cd ($row.dir); ./($row.script)"
  }
  if $env.LAST_EXIT_CODE != 0 {
    label $row.name "build FAILED"
    error make { msg: $"($row.name): External command had a non-zero exit code" }
  }
  label $row.name "build OK"
}

def clean-one [row: record] {
  let path = (check-script $row)
  label $row.name "clean…"
  do -i { ^nu -c $"cd ($row.dir); ./($row.script) clean" }
  label $row.name "clean OK"
}

def install-one [row: record, --target: string] {
  let path = (check-script $row)
  label $row.name $"install -> ($target)…"
  do -i { ^nu -c $"cd ($row.dir); ./($row.script) install --target '($target)'" }
  label $row.name "install OK"
}

def ensure-dir [p: string] {
  if (not ($p | path exists)) { mkdir $p }
}

# ---------------- commands ----------------

# Build all packages in dependency-safe order:
#   1) flashmap (serial)
#   2) mosys, prawnos-general-config, prawnos-veyron-config (parallel)
def cmd-build [] {
  # Stage 1
  build-one (pkg-row flashmap)

  # Stage 2 (parallel)
  let stage2 = [
    (pkg-row mosys)
    (pkg-row prawnos-general-config)
    (pkg-row prawnos-veyron-config)
  ] | where $it != null

  let results = ($stage2
    | par-each --keep-order { |r|
        try {
          build-one $r
          { name: $r.name, ok: true, err: "" }
        } catch { |e|
          { name: $r.name, ok: false, err: ($e.msg | default "failed") }
        }
      })

  let failed = ($results | where ok == false)
  if ($failed | length) > 0 {
    print ""
    print "[!] Summary of failures:"
    $failed | each { |f| print $"  - ($f.name): ($f.err)" }
    exit 1
  }

  print ""
  print "[*] All packages built."
}

def cmd-clean [] {
  $PKGS | each { |r| clean-one $r }
  print "[*] Clean complete."
}

def cmd-install [--target: string] {
  if ($target | default "" | str length) == 0 {
    error make { msg: "install: --target <dir> is required" }
  }
  ensure-dir $target

  # Install in the same order we built (flashmap first, then the rest)
  install-one (pkg-row flashmap) --target $target

  let stage2 = [
    (pkg-row mosys)
    (pkg-row prawnos-general-config)
    (pkg-row prawnos-veyron-config)
  ] | where $it != null

  # parallel install is fine
  let results = ($stage2
    | par-each --keep-order { |r|
        try {
          install-one $r --target $target
          { name: $r.name, ok: true, err: "" }
        } catch { |e|
          { name: $r.name, ok: false, err: ($e.msg | default "failed") }
        }
      })

  let failed = ($results | where ok == false)
  if ($failed | length) > 0 {
    print ""
    print "[!] Summary of install failures:"
    $failed | each { |f| print $"  - ($f.name): ($f.err)" }
    exit 1
  }

  print $"[*] Installed artifacts into: ($target)"
}

# (Optional) “pbuilder login” replacement: open an interactive toolchain shell
def cmd-login [] {
  let uid = (id -u)
  let gid = (id -g)
  let work = $HERE
  print "[*] opening debian:bookworm shell with armhf cross toolchain…"
  ^docker run --rm -it -u $"($uid):($gid)" -v $"($work):/w" -w /w debian:bookworm bash -lc 
    "set -e; dpkg --add-architecture armhf; apt-get update;
     apt-get install -y --no-install-recommends \\
       build-essential devscripts dpkg-dev debhelper fakeroot git \\
       crossbuild-essential-armhf gcc-arm-linux-gnueabihf \\
       pkgconf pkgconf-bin meson ninja-build cmake \\
       clang cargo make lcov \\
       libpci-dev:armhf libpciaccess-dev:armhf libftdi1-dev:armhf \\
       libusb-1.0-0-dev:armhf zlib1g-dev:armhf uuid-dev:armhf;
     echo 'Ready. You are in /w'; exec bash -i"
}

# (Optional) “pbuilder update” replacement: pull base image & warm caches
def cmd-update [] {
  print "[*] pulling debian:bookworm and warming APT cache layers…"
  ^docker pull debian:bookworm
  ^docker run --rm debian:bookworm bash -lc 
    "dpkg --add-architecture armhf && apt-get update && apt-get install -y --no-install-recommends \\
     build-essential crossbuild-essential-armhf gcc-arm-linux-gnueabihf pkgconf"
  print "[*] done."
}

# ---------------- entrypoint ----------------

def main [
  command?: string
  --target: string
] {
  match ($command | default "build") {
    "build"   => { cmd-build }
    "clean"   => { cmd-clean }
    "install" => { cmd-install --target $target }
    "login"   => { cmd-login }
    "update"  => { cmd-update }
    _         => { error make { msg: "Usage: build | clean | install --target DIR | login | update" } }
  }
}

