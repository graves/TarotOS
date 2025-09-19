#!/usr/bin/env -S nu

# build-veyron-config.nu — Build prawnos-veyron-config Debian package (arch: all)
# Usage:
#   ./build-veyron-config.nu            # build
#   ./build-veyron-config.nu install --target /path/to/dir
#   ./build-veyron-config.nu clean

# -------- constants --------
let TARGET_ARCH = "armhf"
let PKG_NAME    = "prawnos-veyron-config"

# Always operate from the script's directory (so globs see src/)
let HERE = ($env.FILE_PWD | default (pwd))
cd $HERE

# -------- helpers --------
def get-version [] {
  if (not ("src/debian/changelog" | path exists)) { return "0" }
  (
    open src/debian/changelog
    | lines
    | get 0?
    | default ""
    | parse -r '^[^ ]+ \((?<v>[^)]+)\)'
    | get v
    | get 0?
    | default "0"
    | str trim
  )
}

def find-artifact [] {
  glob ($HERE | path join $"($PKG_NAME)_*_all.deb")
  | sort | reverse | get 0? | default ""
}

# -------- commands --------
def build-cmd [] {
  let version = (get-version)
  if $version == "0" {
    error make { msg: "Version not found in src/debian/changelog" }
  }

  let work = $HERE

  if (which dpkg-buildpackage | is-empty) {
    print "[*] dpkg-buildpackage not found — using Docker (debian:bookworm)…"
    # NOTE: Do not use `set -u` here; debhelper tools sometimes read unset args ($5, etc.)
    let script = $"
      set -eo pipefail
      dpkg --add-architecture armhf
      apt-get update
      apt-get install -y --no-install-recommends \\
        build-essential debhelper dpkg-dev devscripts fakeroot git
      export DEB_BUILD_ARCH=($TARGET_ARCH)
      cd /w/src
      # Build binary package; package itself is Architecture: all
      dpkg-buildpackage -us -uc -b -a($TARGET_ARCH)
      cd /w
      chown -R $(id -u):$(id -g) /w
    "
    (docker run --rm -it
      -v $"($work):/w" -w /w
      debian:bookworm
      bash -lc $"($script)")
  } else {
    print "[*] Building locally with dpkg-buildpackage…"
    (cd src; dpkg-buildpackage -us -uc -b -a $"($TARGET_ARCH)")
  }

  let built = (find-artifact)
  if $built == "" {
    error make { msg: "No .deb produced; check build logs." }
  }

  let outname = $"($PKG_NAME)_((get-version))_all.deb"
  let src_abs = (realpath $built)
  let dst_abs = (realpath $outname | default $outname)
  if $src_abs != $dst_abs { cp $built $outname }
  print $"[*] Wrote: ($outname)"
}

def install-cmd [--target: string] {
  if ($target | default "" | str length) == 0 {
    error make { msg: "install: --target <dir> is required" }
  }
  if (not ($target | path exists)) { mkdir $target }

  mut deb = (find-artifact)
  if $deb == "" {
    print "[*] No .deb found — building now…"
    build-cmd
    $deb = (find-artifact)
    if $deb == "" { error make { msg: "Build succeeded but .deb not found" } }
  }
  cp $deb $target
  print $"[*] Copied ($deb) -> ($target)"
}

def clean-cmd [] {
  do -i { rm -f  *.upload *.deb *.changes *.build *.diff.gz *.debian.tar.* *.buildinfo *.tar.gz *.dsc }
  do -i { rm -rf src/debian/.debhelper/ }
  do -i { rm -rf ($"src/debian/($PKG_NAME)") }
  do -i { rm -f  src/debian/debhelper-build-stamp src/debian/files }
  do -i { rm -f  (glob "src/debian/*.substvars") }
  print "[*] Clean complete."
}

# -------- entrypoint --------
def main [
  command?: string,
  --target: string
] {
  match ($command | default "build") {
    "build"   => { build-cmd }
    "install" => { install-cmd --target $target }
    "clean"   => { clean-cmd }
    _         => { error make { msg: "Usage: build | install --target DIR | clean" } }
  }
}
