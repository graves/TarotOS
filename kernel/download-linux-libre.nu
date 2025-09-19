#!/usr/bin/env nu
# =============================================================================
# fetch-libre.nu — Download latest linux-libre 6.x, verify signature, apply patches (recursively)
# =============================================================================
# External tools required: gpg, lzip, tar, patch
# Nushell built-ins used for networking & path ops. Skips downloads/extract if present.
#
# Usage:
#   nu fetch-libre.nu --out-dir /tmp/build
# =============================================================================

def main [
  --out-dir: path,                         # build/output directory
  --base-url: string = "https://www.linux-libre.fsfla.org/pub/linux-libre/releases/LATEST-6.N/",
  --signing-key-url: string = "https://linux-libre.fsfla.org/pub/linux-libre/SIGNING-KEY.linux-libre",
] {
  # -----------------------------
  # 0) Resolve paths & preflight
  # -----------------------------
  let OUT      = $out_dir
  mkdir $OUT

  # -----------------------------
  # 1) Get listing & detect latest KVER
  # -----------------------------
  print $"[1/5] Fetching listing from ($base_url)…"
  let listing_path = ([$OUT ".latest-6N.html"] | path join)

  if (not ($listing_path | path exists)) {
    http get $base_url | save -f $listing_path
  } else {
    print "     Using cached listing."
  }

  let listing = (open --raw $listing_path | into string)

  let candidates = (
    $listing
    | parse -r '<a[^>]+href="(?P<href>linux-libre-(?P<kver>[0-9]+(?:\.[0-9]+){0,2})-gnu\.tar\.lz)"'
    | upsert major {|it| ($it.kver | split row '.' | get 0 | into int) }
    | upsert minor {|it| ($it.kver | split row '.' | get 1? | default 0 | into int) }
    | upsert patch {|it| ($it.kver | split row '.' | get 2? | default 0 | into int) }
    | sort-by major minor patch
  )

  if ($candidates | is-empty) {
    error make { msg: "Could not find any linux-libre-*-gnu.tar.lz in listing." }
  }

  let latest   = ($candidates | last)
  let tar_name = $latest.href
  let KVER     = $latest.kver

  print $"     Detected latest KVER: ($KVER)"
  let sig_name = $"($tar_name).sign"

  # Paths for artifacts
  let path_tar = ([$OUT $tar_name] | path join)
  let path_sig = ([$OUT $sig_name] | path join)

  # -----------------------------
  # 2) Download tar.lz and .sign (skip if present)
  # -----------------------------
  print $"[2/5] Ensuring artifacts exist in ($OUT)…"

  if (not ($path_tar | path exists)) {
    let tar_url = ([$base_url $tar_name] | str join)
    print $"     Downloading: ($tar_url)"
    http get $tar_url | save -f $path_tar
  } else {
    print $"     Tarball already present: ($path_tar)"
  }

  if (not ($path_sig | path exists)) {
    let sig_url = ([$base_url $sig_name] | str join)
    print $"     Downloading: ($sig_url)"
    http get $sig_url | save -f $path_sig
  } else {
    print $"     Signature already present: ($path_sig)"
  }

  if (not ($path_tar | path exists)) or (not ($path_sig | path exists)) {
    error make { msg: "Download failed (tar or sign missing)." }
  }

  # -----------------------------
  # 3) Verify signature (auto-fetch key if missing)
  # -----------------------------
  print "[3/5] Verifying signature…"
  try {
    # First attempt; quiet output. If this fails, control jumps to catch.
    ^gpg --verify $path_sig $path_tar out+err> /dev/null
    print "     Signature verification: OK"
  } catch {
    print "     Verification failed; importing FSFLA signing key and retrying…"
    http get $signing_key_url | ^gpg --import out+err> /dev/null
    # Retry. If this fails, let it raise and stop the script (no manual exit-code logic).
    ^gpg --verify $path_sig $path_tar
    print "     Signature verification: OK"
  }

  # -----------------------------
  # 4) Extract source tree (skip if already extracted)
  # -----------------------------
  print "[4/5] Extracting source…"
  let kernel_root = ([$OUT $"linux-($KVER)"] | path join)

  if ($kernel_root | path exists) {
    print $"     Already extracted at: ($kernel_root) — skipping."
  } else {
    # Extract with lzip → tar stream (portable)
    ^lzip -dc $path_tar | ^tar -x -C $OUT

    # Resolve final directory name safely (prefer linux-$KVER, fall back if needed)
    if (not ($kernel_root | path exists)) {
      let fallback1 = ([$OUT "linux"] | path join)
      let fallback2 = ([$OUT $"linux-libre-($KVER)-gnu"] | path join)
      if ($fallback1 | path exists) {
        mv $fallback1 $kernel_root
      } else if ($fallback2 | path exists) {
        mv $fallback2 $kernel_root
      } else {
        let tops = (
          ls $OUT
          | where {|it| $it.type == "dir" and ($it.name | str starts-with "linux")}
          | get name
        )
        if (($tops | length) == 1) {
          mv ($tops | first) $kernel_root
        } else {
          error make { msg: $"Expected extracted dir not found: ($kernel_root)" }
        }
      }
    }
    print $"     Extracted to: ($kernel_root)"
  }

  # -----------------------------
  # 6) Summary
  # -----------------------------
  print ""
  print "[5/5] Done."
  print $"Kernel version:      ($KVER)"
  print $"Source directory:    ($kernel_root)"
  print ""
}
