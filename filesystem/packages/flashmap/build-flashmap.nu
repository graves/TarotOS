#!/usr/bin/env -S nu

# build-flashmap.nu — build flashmap .deb for armhf from real source
# Works with:
#   - flashmap_0.3-3.dsc
#   - flashmap_0.3.orig.tar.gz
#
# Usage:
#   ./build-flashmap.nu            # build
#   ./build-flashmap.nu install --target /path/to/dir
#   ./build-flashmap.nu clean

let TARGET_ARCH = "armhf"
let PKG_NAME    = "flashmap"

# Always run from script dir
let HERE = ($env.FILE_PWD | default (pwd))
cd $HERE

# ---------------- helpers ----------------

def dsc-file [] {
  glob ($HERE | path join $"($PKG_NAME)_*.dsc") | sort | reverse | get 0? | default ""
}

def orig-file [] {
  glob ($HERE | path join $"($PKG_NAME)_*.orig.tar.*") | sort | reverse | get 0? | default ""
}

# flashmap_0.3-3.dsc -> 0.3-3 (fallback: read src/debian/changelog)
def get-version [] {
  let dsc = (dsc-file)
  if $dsc != "" {
    return (
      $dsc
      | path basename
      | parse -r $"^($PKG_NAME)_\(?<ver>[^_]+\)\\.dsc$"
      | get ver | get 0? | default "0.0.0-0"
    )
  }

  if (not ("src/debian/changelog" | path exists)) {
    return "0.0.0"
  }
  (
    open src/debian/changelog
    | lines | get 0? | default ""
    | parse -r '^[^ ]+ \((?<v>[^)]+)\)'
    | get v | get 0? | default "0.0.0"
  )
}

# flashmap_0.3.orig.tar.gz -> flashmap-0.3
def derive-upstream-dir [] {
  let orig = (orig-file)
  if $orig == "" { return "" }
  let uv = (
    $orig
    | path basename
    | parse -r $"^($PKG_NAME)_\(?<uv>[^.]+\\.[^_]+\)\\.orig\\.tar\\..+$"
    | get uv | get 0? | default ""
  )
  if $uv == "" { "" } else { $"($PKG_NAME)-($uv)" }
}

def unpack-source [] {
  let dsc  = (dsc-file)
  let orig = (orig-file)
  if $orig == "" {
    error make { msg: "Missing source: no .orig.tar.* found in script directory." }
  }

  let up = (derive-upstream-dir)
  if $up == "" {
    error make { msg: "Could not derive upstream directory name from ($orig)." }
  }

  if (which dpkg-source | is-empty) {
    print "[*] dpkg-source not found — using tar + packaging graft…"
    do -i { rm -rf $up }
    ^tar xf $orig
    if (not ($up | path exists)) {
      error make { msg: $"Tar unpack finished but ($up) not found." }
    }
    if (not ($up | path join "debian" | path exists)) {
      if (not ("src/debian" | path exists)) {
        error make { msg: "Packaging (src/debian) not found to graft into upstream." }
      }
      print $"[*] Grafting packaging into: ($up)/debian"
      cp -r "src/debian" ($up | path join "debian")
    }
    $up
  } else {
    if $dsc != "" {
      print $"[*] Unpacking Debian source via: ([$dsc])"
      do -i { rm -rf $up }
      ^dpkg-source -x $dsc | ignore
      if (not ($up | path exists)) {
        let guess = (
          ls -s
          | where type == "dir"
          | get name
          | where { |n| $n | str starts-with $"($PKG_NAME)-" }
          | sort | reverse | get 0? | default ""
        )
        if $guess == "" { error make { msg: "dpkg-source -x finished, but no flashmap-* directory found." } }
        $guess
      } else {
        $up
      }
    } else {
      # No .dsc: tar + graft
      print "[*] No .dsc present — using tar + packaging graft…"
      do -i { rm -rf $up }
      ^tar xf $orig
      if (not ($up | path exists)) { error make { msg: $"Tar unpack finished but ($up) not found." } }
      if (not ($up | path join "debian" | path exists)) {
        if (not ("src/debian" | path exists)) {
          error make { msg: "Packaging (src/debian) not found to graft into upstream." }
        }
        print $"[*] Grafting packaging into: ($up)/debian"
        cp -r "src/debian" ($up | path join "debian")
      }
      $up
    }
  }
}

# Prefer non-dbgsym .deb; search CWD and the parent of srcdir
def find-artifact [version: string, srcdir: string] {
  let patterns = [
    $"flashmap_*_armhf.deb"
    ($srcdir | path dirname | path join "flashmap_*_armhf.deb")
  ]

  let all = ($patterns
    | each { |pat| glob $pat }
    | flatten
    | sort
    | reverse)

  # exact-version first
  let exact = ($all | where { |p| $p | str contains $"_($version)_" })

  # prefer non-dbgsym
  let pick = (
    ($exact | where { |p| not ($p | str contains "-dbgsym_") } | get 0? )
    | default ($exact | get 0? )
    | default ( $all | where { |p| not ($p | str contains "-dbgsym_") } | get 0? )
    | default ( $all | get 0? )
    | default ""
  )

  if $pick == "" { error make { msg: "No .deb produced; check build logs." } }
  $pick
}

# ---------------- commands ----------------

def build-cmd [] {
  print $"[*] Sources at: ($HERE)"
  print $"    DSC:  {(dsc-file)}"
  print $"    ORIG: {(orig-file)}"

  let version = (get-version)
  let srcdir  = (unpack-source)

  let uid = (id -u)
  let gid = (id -g)
  let work = $HERE

  if (which dpkg-buildpackage | is-empty) {
    print "[*] dpkg-buildpackage not found — using Docker (debian:bookworm)…"
    let script = $"
      set -euo pipefail;
      dpkg --add-architecture armhf;
      apt-get update;
      apt-get install -y --no-install-recommends \\
        build-essential debhelper fakeroot dpkg-dev devscripts git \\
        crossbuild-essential-armhf gcc-arm-linux-gnueabihf make lcov;
      apt-get install -y qemu-user qemu-user-static libc6:armhf;
      update-binfmts --enable qemu-arm || true;
      export DEB_BUILD_ARCH=armhf;
      export CC=arm-linux-gnueabihf-gcc;
      export AR=arm-linux-gnueabihf-ar;
      cd ($srcdir);
      dpkg-buildpackage -us -uc -b -a ($TARGET_ARCH) -d;
      cd /w;
      chown -R ($uid):($gid) /w"
    (docker run --rm -it
      -v $"($work):/w" -w /w
      debian:bookworm
      bash -lc $"($script)")
  } else {
    print "[*] Building locally…"
    (cd $srcdir; dpkg-buildpackage -us -uc -b -a $"($TARGET_ARCH)" -d)
  }

  let built = (find-artifact (get-version) $srcdir)
  let outname = $"flashmap_((get-version))_armhf.deb"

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

  # figure out version & best guess for srcdir (newest flashmap-* or CWD)
  let version   = (get-version)
  let src_guess = (
    ls -s
    | where type == "dir"
    | get name
    | where { |n| $n | str starts-with "flashmap-" }
    | sort | reverse | get 0? | default (pwd)
  )

  # try to find an existing .deb first
  mut deb = (find-artifact $version $src_guess)
  if ($deb | default "" | is-empty) {
    print "[*] No .deb found — building now…"
    build-cmd

    # re-evaluate srcdir in case we unpacked during build
    let src_guess2 = (
      ls -s
      | where type == "dir"
      | get name
      | where { |n| $n | str starts-with "flashmap-" }
      | sort | reverse | get 0? | default (pwd)
    )
    $deb = (find-artifact (get-version) $src_guess2)
    if ($deb | default "" | is-empty) {
      error make { msg: "Build succeeded but .deb not found" }
    }
  }

  cp $deb $target
  print $"[*] Copied ($deb) -> ($target)"
}

def clean-cmd [] {
  do -i { rm -rf (ls -s | where type=="dir" | get name | where { |n| $n | str starts-with $"{$PKG_NAME}-" }) }
  do -i { rm -f  *.upload *.deb *.changes *.build *.diff.gz *.debian.tar.* *.buildinfo }
  do -i { rm -rf src/debian/.debhelper/ }
  do -i { rm -f src/debian/debhelper-build-stamp src/debian/files }
  print "[*] Clean complete."
}

# ---------------- entrypoint ----------------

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
