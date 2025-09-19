#!/usr/bin/env -S nu

# build-mosys.nu — Build mosys .deb for armhf using:
#   - mosys_69.10895-3.dsc
#   - mosys_69.10895.orig.tar.gz (flashmap upstream tarball, needed to build fmap)
#
# Usage:
#   ./build-mosys.nu            # build
#   ./build-mosys.nu install --target /path/to/dir
#   ./build-mosys.nu clean

let TARGET_ARCH = "armhf"
let PKG_NAME    = "mosys"

# Always operate from the script's directory (so globs see the files listed above)
let HERE = ($env.FILE_PWD | default (pwd))
cd $HERE

# ---------------- helpers ----------------

def dsc-file [] {
  glob ($HERE | path join $"($PKG_NAME)_*.dsc") | sort | reverse | get 0? | default ""
}

def orig-file [] {
  glob ($HERE | path join $"($PKG_NAME)_*.orig.tar.*") | sort | reverse | get 0? | default ""
}

def get-version [] {
  # mosys_69.10895-3.dsc -> 69.10895-3
  let dsc = (dsc-file)
  if $dsc == "" { return "0.0.0-0" }
  ($dsc | path basename
        | parse -r $"^($PKG_NAME)_\(?<ver>[^_]+\)\\.dsc$"
        | get ver | get 0? | default "0.0.0-0")
}

def derive-upstream-dir [] {
  # mosys_69.10895.orig.tar.gz -> mosys-69.10895
  let orig = (orig-file)
  if $orig == "" { return "" }
  let uv = ($orig
            | path basename
            | parse -r $"^($PKG_NAME)_\(?<uv>[^.]+\\.[^_]+\)\\.orig\\.tar\\..+$"
            | get uv | get 0? | default "")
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
    return $up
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
          | where { |n| $n | str starts-with "mosys-" }
          | sort | reverse | get 0? | default ""
        )
        if $guess == "" { error make { msg: "dpkg-source -x finished, but no mosys-* directory found." } }
        return $guess
      }
      return $up
    } else {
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
      return $up
    }
  }
}

def has-build-files [dir: string] {
  [ "configure" "meson.build" "CMakeLists.txt" "Makefile" ]
  | any { |f| ($dir | path join $f) | path exists }
}

# Finds the latest non-dbgsym deb by name+arch in common output dirs.
def find-artifact [] {
  let roots = [
    $HERE
    ($HERE | path join ".." | path expand)
    "/w"  # docker workdir
  ]
  let matches = ($roots
    | par-each { |r|
        if (not ($r | path exists)) { return [] }
        glob ($r | path join $"($PKG_NAME)_*_($TARGET_ARCH).deb")
      }
    | flatten
    | where { |p| not ($p | str contains "dbgsym") }
    | sort
    | reverse)

  $matches | get 0? | default ""
}

# ---------------- commands ----------------

def build-cmd [] {
  print $"[*] Looking for sources in: ($HERE)"
  print $"    DSC:  {(dsc-file)}"
  print $"    ORIG: {(orig-file)}"

  let version = (get-version)
  let srcdir  = (unpack-source)
  let src_base = ($srcdir | path basename)

  if (not (has-build-files $srcdir)) {
    error make { msg: $"No build scripts in ($srcdir) (missing configure/meson.build/CMakeLists.txt/Makefile)" }
  }

  let uid  = (id -u)
  let gid  = (id -g)
  let work = $HERE

  # Locate the flashmap tarball on host (prefer ../flashmap/, else ./)
  let fmap_host = (
    [ ($HERE | path join "../flashmap/flashmap_0.3.orig.tar.gz")
      ($HERE | path join "flashmap_0.3.orig.tar.gz") ]
    | where { |p| (realpath $p | default $p) | path exists }
    | get 0? | default ""
  )
  if $fmap_host == "" {
    error make { msg: "flashmap_0.3.orig.tar.gz not found (looked in ../flashmap/ and current dir)." }
  }
  let fmap_host_abs = (realpath $fmap_host)

  if (which dpkg-buildpackage | is-empty) {
    print "[*] dpkg-buildpackage not found — using Docker (debian:bookworm)…"

    let script = $"
      set -eo pipefail

      dpkg --add-architecture armhf
      apt-get update

      # Native tools + cross toolchain
      apt-get install -y --no-install-recommends \\
        build-essential devscripts dpkg-dev debhelper fakeroot git \\
        crossbuild-essential-armhf gcc-arm-linux-gnueabihf \\
        pkgconf pkgconf-bin meson ninja-build cmake \\
        clang cargo make

      # Armhf libs we link against
      apt-get install -y --no-install-recommends \\
        libpci-dev:armhf libpciaccess-dev:armhf libftdi1-dev:armhf \\
        libusb-1.0-0-dev:armhf zlib1g-dev:armhf uuid-dev:armhf

      # Cross env for the build
      export DEB_BUILD_ARCH=armhf
      export DEB_BUILD_PROFILES='cross nocheck'
      export CC=arm-linux-gnueabihf-gcc
      export AR=arm-linux-gnueabihf-ar
      export PKG_CONFIG=pkg-config
      export PKG_CONFIG_SYSROOT_DIR=/
      export PKG_CONFIG_LIBDIR=/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/pkgconfig:/usr/share/pkgconfig

      # --- Build flashmap \(fmap\) for armhf from mounted tarball ---
      echo '[*] Building flashmap \(fmap\) for armhf from /opt/flashmap.tar.gz'
      cd /tmp
      tar xf /opt/flashmap.tar.gz
      cd flashmap-0.3
      make CC=$CC AR=$AR
      install -d /usr/include
      install -m 0644 lib/fmap.h lib/valstr.h lib/kv_pair.h lib/input.h /usr/include/
      install -d /usr/lib/arm-linux-gnueabihf
      install -m 0644 lib/libfmap.a /usr/lib/arm-linux-gnueabihf/
      install -d /usr/lib/arm-linux-gnueabihf/pkgconfig
      printf '%s\\n' \\
'prefix=/' \\
'exec_prefix=${prefix}' \\
'libdir=/usr/lib/arm-linux-gnueabihf' \\
'includedir=/usr/include' \\
'' \\
'Name: fmap' \\
'Description: Flashmap library' \\
'Version: 0.3' \\
'Libs: -L${libdir} -lfmap' \\
'Cflags: -I${includedir}' \\
      > /usr/lib/arm-linux-gnueabihf/pkgconfig/fmap.pc

      # --- Build mosys ---
      cd '/w/($src_base)'
      dpkg-buildpackage -us -uc -b -a armhf -d

      cd /w
      for f in /w/*.deb /w/*.changes /w/*.buildinfo; do
        [ -e "$f" ] && chown (id -u):(id -g) \"$f\" || true
      done
    "

    (docker run --rm -it
      -v $"($work):/w" -w /w
      -v $"($fmap_host_abs):/opt/flashmap.tar.gz:ro"
      debian:bookworm
      bash -lc $"($script)")
  } else {
    print "[*] Building locally…"
    (cd $srcdir; dpkg-buildpackage -us -uc -b -a $"($TARGET_ARCH)" -d)
  }

  let built = (find-artifact)
  if $built == "" { error make { msg: "No .deb produced; check build logs." } }

  let outname = $"($PKG_NAME)_(get-version)_($TARGET_ARCH).deb"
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

  let deb = (find-artifact)
  if $deb == "" {
    print "[*] No .deb found — building now…"
    build-cmd
    let deb2 = (find-artifact)
    if $deb2 == "" { error make { msg: "Build succeeded but .deb not found" } }
    cp $deb2 $target
    print $"[*] Copied ($deb2) -> ($target)"
  } else {
    cp $deb $target
    print $"[*] Copied ($deb) -> ($target)"
  }
}

def clean-cmd [] {
  # Remove unpacked mosys-* source trees and build artifacts in this folder
  do -i { rm -rf (ls -s | where type=="dir" | get name | where { |n| $n | str starts-with $"{$PKG_NAME}-" }) }
  do -i { rm -f  *.upload *.deb *.changes *.build *.diff.gz *.debian.tar.* *.buildinfo }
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
