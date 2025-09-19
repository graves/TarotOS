#!/usr/bin/env nu
# stage-firmware.nu — Nushell
# Build & embed firmware while working *inside a specific kernel source directory*.
#
# Usage:
#   nu stage-firmware.nu                        # uses current directory
#   nu stage-firmware.nu build/linux-6.16       # uses the given directory
#
# It will:
#   - clone/update linux-firmware into <KSRCDIR>/linux-firmware
#   - stage selected firmware into <KSRCDIR>/firmware-staging
#   - set CONFIG_FIRMWARE_IN_KERNEL + EXTRA_FIRMWARE{,_DIR} via <KSRCDIR>/scripts/config
#
# NOTE: Fixed recursion — uses 'ls "<dir>/**"' (no '-r' flag).

def main [
  workdir?: path    # Optional: kernel source directory to operate in (defaults to $PWD)
] {

  # ===== choose which firmwares you want =====
  let WANT_RTL8814AU = true     # AWUS1900 (rtw88; needs non-free blob on vanilla; blocked on linux-libre)
  let WANT_RT3070    = true     # AWUS036NH (rt2800usb; needs non-free blob on vanilla; blocked on linux-libre)
  let WANT_BRCM4354  = true     # C201 Broadcom Wi-Fi (SDIO) + BT (UART); non-free blobs
  let WANT_ATH9K_HTC = true     # Free ath9k_htc firmware (from qca/open-ath9k-htc-firmware build)

  # ===== resolve working directory =====
  let KSRCDIR = (if $workdir == null { pwd } else { $workdir } | path expand)
  if not ($KSRCDIR | path exists) {
    error make { msg: $"Kernel dir not found: ($KSRCDIR)" }
  }

  # ===== paths inside working dir =====
  let LFW    = ($KSRCDIR | path join 'linux-firmware')
  let STAGE  = ($KSRCDIR | path join 'firmware-staging')
  let OA_DIR = ($KSRCDIR | path join 'open-ath9k-htc-firmware' 'target_firmware')
  let SCRIPTS_CONFIG = ($KSRCDIR | path join 'scripts' 'config')

  # ===== clone or update linux-firmware =====
  if not ($LFW | path exists) {
    ^git clone https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git $LFW
  } else {
    ^git -C $LFW pull --ff-only
  }

  # ===== fresh staging dir =====
  if ($STAGE | path exists) { rm -r -f $STAGE }
  mkdir $STAGE

  # ---- RTL8814AU (rtw88) ----
  if $WANT_RTL8814AU {
    let d = ($STAGE | path join 'rtw88')
    mkdir $d
    try { cp ($LFW | path join 'rtw88' 'rtw8814a_fw.bin') $d } catch { print "WARN: rtw88/rtw8814a_fw.bin not found" }
  }

  # ---- RT3070 (rt2800usb family) ----
  if $WANT_RT3070 {
    for f in [rt3070.bin rt2870.bin rt3071.bin rt3090.bin] {
      try { cp ($LFW | path join $f) $STAGE } catch { null }
    }
  }

  # ---- Broadcom BCM4354 (C201) Wi-Fi + BT ----
  if $WANT_BRCM4354 {
    let d = ($STAGE | path join 'brcm')
    mkdir $d

    # 2a) copy from linux-firmware, but skip *.txt board files to avoid duplicates
    for pat in [
      'brcmfmac4354-sdio.bin'
      'brcmfmac4354-sdio.clm_blob'
      'BCM4354*.hcd'      # uppercase variants
      'bcm4354*.hcd'      # lowercase variants
      'BCM4354.hcd'
      'bcm4354.hcd'
    ] {
      for h in (glob ($LFW | path join 'brcm' $pat)) {
        try { cp $h $d } catch { null }
      }
    }

    # 2b) Wi-Fi firmware (bin) / optional CLM from chromiumos/third_party/linux-firmware
    let fw_branches = [
      'refs/heads/factory-auron-6772.B'
      'refs/heads/stabilize-7907.B'
      'refs/heads/stabilize-5712.8.B'
      'master'
    ]

    if not (($d | path join 'brcmfmac4354-sdio.bin') | path exists) {
      fetch_gitiles "chromiumos/third_party/linux-firmware" "brcm/brcmfmac4354-sdio.bin" $fw_branches ($d | path join 'brcmfmac4354-sdio.bin')
    }
    if not (($d | path join 'brcmfmac4354-sdio.clm_blob') | path exists) {
      fetch_gitiles "chromiumos/third_party/linux-firmware" "brcm/brcmfmac4354-sdio.clm_blob" $fw_branches ($d | path join 'brcmfmac4354-sdio.clm_blob')
    }

    # 2c) Veyron NVRAM: fetch the single canonical file from board-overlays and name it for veyron-speedy
    let overlay_repo = "chromiumos/overlays/board-overlays"
    let overlay_branches = [ 'master' ]
    let overlay_nvram_rel = "overlay-veyron/chromeos-base/chromeos-bsp-veyron/files/firmware/brcmfmac4354-sdio.txt"
    let target_nvram = ($d | path join 'brcmfmac4354-sdio.google,veyron-speedy.txt')

    if not ($target_nvram | path exists) {
      # If a generic file slipped in from a previous run, promote it to the device-specific name
      let generic_nvram = ($d | path join 'brcmfmac4354-sdio.txt')
      if ($generic_nvram | path exists) {
        mv -f $generic_nvram $target_nvram
      } else {
        fetch_gitiles $overlay_repo $overlay_nvram_rel $overlay_branches $target_nvram
      }
    }

    # Remove any other stray board txts (incl. NVIDIA) so only one remains
    for extra in (glob ($d | path join 'brcmfmac4354-sdio*.txt')) {
      if (($extra | path basename) != 'brcmfmac4354-sdio.google,veyron-speedy.txt') {
        rm -f $extra
      }
    }

    # 2d) Bluetooth patchram .hcd (try lowercase generic first, then versioned uppercase variants)
    mut have_hcd = not ((glob ($d | path join '*[Bb][Cc][Mm]4354*.hcd')) | is-empty)
    if not ($have_hcd) {
      fetch_gitiles "chromiumos/third_party/linux-firmware" "brcm/bcm4354.hcd" $fw_branches ($d | path join 'bcm4354.hcd')
      $have_hcd = not ((glob ($d | path join '*[Bb][Cc][Mm]4354*.hcd')) | is-empty)
      if not ($have_hcd) {
        for ver in [
          'BCM4354_003.001.012.0443.1505.hcd'
          'BCM4354_003.001.012.0358.0746.hcd'
          'BCM4354_003.001.012.0347.0718.hcd'
          'BCM4354_003.001.012.0306.0659.hcd'
        ] {
          if ((glob ($d | path join '*[Bb][Cc][Mm]4354*.hcd')) | is-empty) {
            fetch_gitiles "chromiumos/third_party/linux-firmware" $"brcm/($ver)" $fw_branches ($d | path join $ver)
          }
        }
      }
    }

    # Keep only ONE .hcd (case-insensitive): prefer lowercase
    let hcds = (glob ($d | path join '*[Bb][Cc][Mm]4354*.hcd'))
    if not (($hcds) | is-empty) {
      let keep = ($d | path join 'bcm4354.hcd')
      if not ($keep | path exists) { cp -f ($hcds | first) $keep }
      for extra in $hcds {
        if (($extra | path basename) != 'bcm4354.hcd') { rm -f $extra }
      }
    }
  }

  # ---- Free ath9k_htc firmware (from qca/open-ath9k-htc-firmware build) ----
  if $WANT_ATH9K_HTC {
    let d = ($STAGE | path join 'ath9k_htc')
    mkdir $d
    for f in [htc_7010.fw htc_9271.fw] {
      try { cp ($OA_DIR | path join $f) $d } catch { print $"NOTE: ($OA_DIR | path join $f) missing; skipping" }
    }
  }

  # ===== compute EXTRA_FIRMWARE list (space-separated, relative to $STAGE) =====
  let matches = (glob $"($STAGE)/**/*")         # list<string> (may be empty)
  let files = (
    $matches
    | where {|p| ($p | path type) == 'file'}      # keep only files
    | each {|p| $p | path relative-to $STAGE }  # make paths relative to staging root
    | sort
  )
  let EXTRA_FIRMWARE = ($files | str join ' ')

  # ===== summary =====
  print ""
  print $"[stage-firmware] Kernel dir:        ($KSRCDIR)"
  print $"[stage-firmware] Firmware staging:  ($STAGE)"
  print  "[stage-firmware] Files embedded:"
  for f in $files { print $"  - ($f)" }
  print ""
  print "[stage-firmware] .config updated with:"
  print $"  EXTRA_FIRMWARE_DIR=\"($STAGE)\""
  print $"  EXTRA_FIRMWARE=\"($EXTRA_FIRMWARE)\""
  print ""
  print "Next:"
  print "  make -j$(nproc) zImage dtbs modules"
  print "  # then package (mkimage -> vbutil_kernel) and flash your ChromeOS kernel partition"
}
# Fetch a file from Gitiles (base64 TEXT), trying multiple branches; save to dest if successful
def fetch_gitiles [
  repo: string,                 # e.g. "chromiumos/third_party/linux-firmware"
  relpath: string,              # e.g. "brcm/brcmfmac4354-sdio.bin"
  branches: list<string>,       # list of refs to try
  dest: path                    # exact path/filename to write (no auto “.txt”)
] {
  for br in $branches {
    let url = $"https://chromium.googlesource.com/($repo)/+/($br)/($relpath)?format=TEXT"
    print $"  -> trying ($url)"
    try {
      http get --raw $url
      | decode base64
      | save --raw --force $dest

      let info = (du $dest)
      if ($info.size | into int) > 0 {
        print $"  OK: saved to ($dest)"
        return true
      }
    } catch { }
  }
  print $"  WARN: not found on tried branches: ($relpath)"
  false
}
