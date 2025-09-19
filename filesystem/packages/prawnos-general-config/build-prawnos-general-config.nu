#!/usr/bin/env -S nu

# build-prawnos-general-config.nu — Debian-native, armhf-targeted build
# Usage: ./build-prawnos-general-config.nu
#        ./build-prawnos-general-config.nu install --target /some/dir
#        ./build-prawnos-general-config.nu clean

let TARGET_ARCH = "armhf"
let HERE = ($env.FILE_PWD | default (pwd))
cd $HERE

def get-version [] {
  if (not ("src/debian/changelog" | path exists)) { return "0.0" }
  open src/debian/changelog
  | lines | get 0? | default ""
  | parse -r '^[^ ]+ \((?<v>[^)]+)\)'
  | get v | get 0? | default "0.0"
}

def find-deb [] {
  glob ($HERE | path join "prawnos-general-config_*_all.deb")
  | sort | reverse | get 0? | default ""
}

def build-local [] {
  print "[*] Building locally with dpkg-buildpackage…"
  (cd src; dpkg-buildpackage -us -uc -b -a $"($TARGET_ARCH)")
}

def build-docker [] {
  print "[*] dpkg-buildpackage not found — using Docker (debian:bookworm)…"
  let work = $HERE
  let script = $"
    set -eo pipefail
    dpkg --add-architecture armhf
    apt-get update
    apt-get install -y --no-install-recommends \\
      build-essential debhelper dpkg-dev devscripts fakeroot git
    cd /w/src
    # Build binary packages only; set host arch explicitly to armhf
    dpkg-buildpackage -us -uc -b -aarmhf
    cd /w
    chown -R $(id -u):$(id -g) /w
  "
  (docker run --rm -it 
    -v $"($work):/w" -w /w 
    debian:bookworm 
    bash -lc $"($script)")
}

def build-cmd [] {
  if (which dpkg-buildpackage | is-empty) { build-docker } else { build-local }

  let deb = (find-deb)
  if $deb == "" { error make { msg: "Build finished but no *_all.deb found." } }

  let version = (get-version)
  let normalized = $"prawnos-general-config_($version)_all.deb"
  if $deb != $normalized { cp $deb $normalized }
  print $"[*] Wrote: ($normalized)"
}

def install-cmd [--target: string] {
  if ($target | default "" | str length) == 0 {
    error make { msg: "install: --target <dir> is required" }
  }
  if (not ($target | path exists)) { mkdir $target }

  mut deb = (find-deb)
  if $deb == "" {
    print "[*] No .deb found — building now…"
    build-cmd
    $deb = (find-deb)
    if $deb == "" { error make { msg: "Build succeeded but .deb not found" } }
  }
  cp $deb $target
  print $"[*] Copied ($deb) -> ($target)"
}

def clean-cmd [] {
  do -i { rm -f *.upload *.deb *.changes *.build *.diff.gz *.debian.tar.* *.buildinfo *.tar.gz *.dsc }
  do -i { rm -rf src/debian/.debhelper/ }
  do -i { rm -rf src/debian/prawnos-general-config }
  do -i { rm -f src/debian/debhelper-build-stamp src/debian/files src/debian/*.substvars }
  print "[*] Clean complete."
}

def main [command?: string, --target: string] {
  match ($command | default "build") {
    "build"   => { build-cmd }
    "install" => { install-cmd --target $target }
    "clean"   => { clean-cmd }
    _         => { error make { msg: "Usage: build | install --target DIR | clean" } }
  }
}
