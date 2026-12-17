# NixOS on the Orange Pi 4 Pro (Allwinner A733, SoC family "sun60iw2").
#
# This SoC has NO mainline Linux and NO mainline U-Boot support. The only working software stack is Allwinner's vendor BSP
# (Board Support Package), which Orange Pi ships and Armbian repackages. Everything in this file exists to reproduce, inside Nix,
# the boot chain that Armbian's build system produces — because that chain is the only one known to boot this hardware.
#
# The boot chain, in execution order:
#   1. BROM      - immutable boot ROM inside the silicon. Reads boot0 from raw SD offset 8 KiB.
#   2. boot0     - Allwinner's proprietary 1st-stage loader. Initializes LPDDR5 DRAM (the ~5s "DRAM Training" pause).
#                  Then reads boot_package.fex from raw SD offset 16400 KiB. BINARY BLOB - no public source exists.
#   3. BL31      - ARM Trusted Firmware "secure monitor". Loaded from the boot package to 0x48000000 and stays RESIDENT
#                  there for the life of the system, servicing SMC (Secure Monitor Call) requests from EL3. BINARY BLOB.
#   4. SCP       - firmware for the "arisc" power-management coprocessor, started by BL31 on request. BINARY BLOB.
#   5. U-Boot    - Allwinner's fork of U-Boot 2018.05, built as a 32-bit ARM binary even though the CPU/kernel are 64-bit.
#                  Built from source here. Runs boot.scr, which shows the generation menu; the chosen entry's kernel,
#                  initrd and DTB are loaded, then it hands off.
#   6. Linux     - the vendor 6.6.98 aarch64 kernel with kernel.org's 6.6 stable fixes on top, built from source here.
#
# The 32->64-bit handoff: a 32-bit program cannot enter a 64-bit kernel by itself; only EL3 can switch the CPU's execution
# state. So vendor U-Boot issues an SMC (ARM_SVC_RUNNSOS) to the still-resident BL31, which performs the switch and jumps to
# the kernel. This is why BL31 must survive intact all the way to handoff - see the memory-map notes on boot.scr in
# opi4pro-boot-files.nix.
#
# Three blobs remain irreducible (boot0, BL31/monitor, SCP). Even Armbian ships these as committed binaries; no source exists
# anywhere. Everything else here - U-Boot, kernel, initrd, boot script - is compiled from source.
#
# THIS IS THE COMMON MODULE. It contains the boot chain only, and is imported by BOTH:
#   - config-physical-opi4pro.nix: the final installed system (root on the NVMe SSD via disko), and
#   - the SD installer image built by setup-opi4pro.nix (root on the SD card, installs the final system onto the NVMe).
# It must therefore NOT import sd-image.nix (that module hardcodes fileSystems."/" to the NIXOS_SD label, which would collide
# with the disko-managed NVMe root) and must NOT contain any sdImage.* settings - those live with the installer.
#
# WHERE THINGS LIVE ON DISK (both for the installer and the installed system):
#   SD card, raw sectors : boot0 @ 8 KiB, boot_package (U-Boot+BL31+SCP) @ 16400 KiB. Written by dd; no filesystem.
#   SD card, partition 1 : FAT, label FIRMWARE, starts at 48 MiB, MARKED BOOTABLE. Holds boot.scr and the generation menu
#                          (menu/extlinux.conf, with the kernels, initrds and DTBs under menu/nixos/). 3 GiB on a
#                          card built by <machine>boot_img or opi4pro-boot-card, 256 MiB on the installer's.
#   SD card, partition 2 : ext4, label NIXOS_SD - the INSTALLER's root filesystem. Dead weight after installation.
#   NVMe                 : everything else (/ and the nix store) on the installed system.
# Everything U-Boot reads lives on the FAT partition (not on an ext4 root) so the SD card only has to carry boot artifacts once
# the real system is on the NVMe. U-Boot finds boot.scr there because the FAT partition carries the bootable flag and U-Boot's
# distro-boot scan only looks at bootable partitions, under the prefixes "/" and "/boot/". The layout and its reasons are in
# opi4pro-boot-files.nix.
{
  lib,
  modulesPath,
  pkgs,
  config,
  inputs,
  ...
}:

let
  # ---------------------------------------------------------------------------------------------------------------------------
  # The boot chain builds against a PINNED nixpkgs, not the machine's.
  # ---------------------------------------------------------------------------------------------------------------------------
  # Everything below that takes hours to compile - the vendor kernel, vendor U-Boot, and the three cross toolchains they need -
  # is built from `nixpkgs-bootchain` instead of from `pkgs`. The sources are pinned to vendor git revs with fixed hashes, so a
  # nixpkgs bump can only ever change WHICH compiler builds them, never WHAT gets built; without this, one glibc security
  # backport was enough to invalidate the whole chain and cost 4-6 emulated hours for an identical result.
  # The kernel and U-Boot are pinned to vendor git revs of their own, so nixpkgs can never change
  # what they contain - only which GCC compiles them. Following `nixpkgs` meant that any stdenv-level backport (a glibc CVE
  # patch is enough) produced a byte-for-byte pointless rebuild, which on aarch64 is 4-6 hours under emulation and was the
  # reason updates happened monthly instead of weekly.
  # Everything outside the boot chain still follows `nixpkgs` and gets every patch as before.
  # Instantiated with an empty config and NO overlays on purpose: the boot chain must not be reachable from the machine's
  # overlays, or an unrelated package set change would start invalidating it again through the back door.
  # Deliberately NOT moved here: `installOpi4ProBootloader`, `flashUboot` and everything in opi4pro-boot-files.nix. Those are
  # cheap, and the scripts among them run as root on the live system, so they should keep tracking the patched
  # coreutils/util-linux the rest of the system uses.
  #
  # It is also a CROSS package set: built on x86_64, targeting the board. Everything below used to be compiled by an aarch64
  # toolchain, which on the only builders that exist here means binfmt emulation - 4-6 hours for the chain. Cross-compiling
  # makes every compile in it native x86_64 work, and it is the same win in three places at once: the vendor kernel, the
  # armv7l GCC that builds U-Boot (which was itself being compiled from source under emulation), and the i686/x86_64 package
  # sets the Allwinner pack tools need, which as cross-from-aarch64 sets were in no cache either.
  # `localSystem` is hardcoded rather than read from the evaluating machine on purpose - see the same argument in
  # config-physical-pi4.nix: the board has to evaluate the derivation the builder pushed, not one of its own.
  # NOTE: switching to cross changes the drvPath of everything under the pin, so it costs one full rebuild of the boot chain -
  # deliberately, once - and the pin holds it steady again afterwards. The acceptance test for a nixpkgs bump is unchanged in
  # form: the kernel drvPath must not move when `nixpkgs` does, only when `nixpkgs-bootchain` does.
  bootchainPkgs = import inputs.nixpkgs-bootchain {
    localSystem = "x86_64-linux";
    crossSystem = pkgs.stdenv.hostPlatform.system;
    config = { };
  };

  # ---------------------------------------------------------------------------------------------------------------------------
  # Cross toolchain for the 32-bit ARM vendor U-Boot.
  # ---------------------------------------------------------------------------------------------------------------------------
  # The triple must be arm-linux-gnueabi (Linux/glibc ABI), NOT arm-none-eabi (bare-metal/newlib). They differ in ABI defaults
  # that silently change struct layouts - bare-metal ARM GCC defaults to -fshort-enums (enums sized 1/2/4 bytes) while the Linux
  # triple fixes enums at 4 bytes. This code shares structures with the blob firmware across the SMC boundary, so a mismatch
  # produces garbage. The bare-metal triple also has a different __INT32_TYPE__ (long int vs int), which collides with the
  # vendor tree's own typedefs.
  #
  # This is the same triple Armbian uses (UBOOT_COMPILER="arm-linux-gnueabi-" in config/sources/families/sun60iw2.conf).
  # NOTE: the first build compiles this GCC from source - no cache has it, the triple is too unusual. `buildPlatform.system`
  # is what makes that compile follow bootchainPkgs: it is x86_64 now that the set above is a cross one, so the toolchain is
  # built natively instead of under emulation. It is cached afterwards, and pinned via bootchainPkgs so a nixpkgs bump does
  # not throw that cache away.
  pkgsArmLinuxGnueabi = import bootchainPkgs.path {
    system = bootchainPkgs.stdenv.buildPlatform.system;
    crossSystem = {
      config = "armv7l-unknown-linux-gnueabi";
    };
  };

  bootFiles = import ./opi4pro-boot-files.nix {
    inherit pkgs;
    dtbName = config.hardware.deviceTree.name;
  };

  # ---------------------------------------------------------------------------------------------------------------------------
  # Bootloader install hook: makes `nixos-rebuild switch` actually update what the board boots.
  # ---------------------------------------------------------------------------------------------------------------------------
  # Without this, `nixos-rebuild switch` would activate a new generation in RAM but every reboot would return to the system that
  # was baked into the SD image, because everything U-Boot loads lives on the FAT firmware partition. This hook rewrites the
  # boot menu there on every switch: a U-Boot extlinux menu with the default entry plus the newest generations, behind a static
  # boot.scr that sets the memory map first. What is on the card, and why it has that shape, is in opi4pro-boot-files.nix.
  #
  # It is also what ends the installer: nixos-install runs this hook inside the chroot, the menu's default entry becomes the
  # installed system, and the installer's own files are removed, so the next boot goes straight into the installed system.
  installOpi4ProBootloader = pkgs.writeShellApplication {
    name = "install-opi4pro-bootloader";
    runtimeInputs = with pkgs; [
      coreutils
      util-linux # mountpoint
    ];
    text = ''
      toplevel="$1"
      fw=/boot/firmware

      # Refuse to run if the FAT firmware partition is not mounted - otherwise we would silently write the menu into an empty
      # directory on the root filesystem and the board would keep booting the old system with no visible error.
      if ! mountpoint -q "$fw"; then
        echo "ERROR: $fw is not mounted; refusing to install bootloader files" >&2
        exit 1
      fi

      generations=${toString bootFiles.menuGenerations}
      size_mib="$(df --output=size -BM "$fw" | tail -n 1 | tr -dc '0-9')"
      if [ "$size_mib" -lt ${toString bootFiles.smallCardThresholdMiB} ]; then
        generations=${toString bootFiles.smallCardGenerations}
        echo "opi4pro: NOTE — the FAT partition is only ''${size_mib} MiB, so the menu keeps $generations older generation(s)."
        echo "opi4pro:        A card from <machine>boot_img or opi4pro-boot-card has room for ${toString bootFiles.menuGenerations}."
      fi

      ${bootFiles.populateFirmware}/bin/opi4pro-populate-firmware "$fw" "$toplevel" "$generations"
      sync
      if ! ${flashUboot}/bin/opi4pro-flash-uboot --check; then
        echo "opi4pro: NOTE — the bootloader on the card is out of date. Run: sudo opi4pro-flash-uboot" >&2
      fi
      echo "opi4pro: bootloader install complete"
    '';
  };
  # ---------------------------------------------------------------------------------------------------------------------------
  # Upstream sources.
  # ---------------------------------------------------------------------------------------------------------------------------
  # Armbian's build repo. We use it for four things, all of them things Armbian tested on this exact board:
  #   - the vendor kernel .config           (config/kernel/linux-sun60iw2-vendor.config)
  #   - four device-tree patches            (patch/kernel/archive/sun60iw2-opi-vendor/*)
  #   - the board-specific boot0 blob       (packages/blobs/sunxi/sun60iw2/boot0_sdcard_orangepi4pro.fex)
  #   - the board-specific sys_config blob  (packages/blobs/sunxi/sun60iw2/sys_config_orangepi.fex)
  # The last two are per-board (DRAM timing, pin muxing); Armbian's board file states there is no valid generic default.
  # Moving this tag moves Armbian's kernel config choices with it: diff the reconciled .config before and after (olddefconfig
  # on both), not the two files, since the file only lists what differs from the Kconfig defaults. The blobs and the patches
  # were byte-identical between v26.8.0-trunk.343 and v26.11.0-trunk.102, apart from a corrected hunk header in 0002.
  armbianBuild = bootchainPkgs.fetchFromGitHub {
    owner = "armbian";
    repo = "build";
    rev = "v26.11.0-trunk.102";
    hash = "sha256-KqeBQxfFNiI3bxb7ugM9+P3dwo/qRpbQLBTgAPT64O4=";
  };

  # Orange Pi's own build repo. We use it only for the proprietary x86 packing tools (external/packages/pack-uboot/tools/*) and
  # the shared SoC boot assets: boot_package.cfg, monitor.fex (BL31), scp.fex, and dts/. Pinned to the exact commit Armbian
  # pins, so the monitor/SCP blobs we pack are byte-identical to the ones in a working Armbian image (verified with sha256).
  orangepiBuild = bootchainPkgs.fetchFromGitHub {
    owner = "orangepi-xunlong";
    repo = "orangepi-build";
    rev = "7f776a209b72b92e8c6a06abc83b1e7597eef5af";
    hash = "sha256-T9wyQ01t4aLg/PUz9ssZ9KE1l5r8fDtGVaBQ6R1sdqc=";
  };

  # ---------------------------------------------------------------------------------------------------------------------------
  # The Allwinner packing tools are x86-only ELF binaries with no source. Run them under QEMU when we are not on x86_64.
  # ---------------------------------------------------------------------------------------------------------------------------
  # These are `update_dtb`, `update_uboot`, `script`, and `dragonsecboot`. They assemble the TOC1 container (boot_package.fex)
  # and stamp Allwinner's private header into the U-Boot binary. They are statically linked, so the QEMU wrapper only needs the
  # -L library path as a fallback; it works regardless.
  pkgsi686 = bootchainPkgs.pkgsCross.gnu32;
  pkgsx86_64 = bootchainPkgs.pkgsCross.gnu64;

  # Which branch applies is decided HERE, at evaluation time, rather than by `uname -m` inside the build. The build platform is
  # already known while evaluating, and the difference matters: a `${}` interpolation puts its store path in the derivation's
  # inputs whether or not the shell ever reaches that line, so a runtime `if` would make an x86_64 build depend on qemu and on
  # the i686/x86_64 package sets regardless. That is not free - `buildPackages.qemu` is NOT the same derivation as a plain
  # native qemu (nixpkgs' buildPackages differs subtly from a natively-instantiated set), so nothing has it cached, and it
  # arrives with a GTK/SDL closure attached: ~180 derivations to build, for a branch that would never run.
  #
  # Everything here comes from `buildPackages`, not from `bootchainPkgs` directly: these tools RUN on the builder (they are a
  # nativeBuildInput of the U-Boot build below), so under a cross set they must come from the build platform. Entries in a
  # `nativeBuildInputs` list get spliced to the build platform automatically, but an interpolation does not - it would bake in
  # an aarch64 qemu that cannot execute on an x86_64 builder. On a native build `buildPackages` is the same package set, so
  # this reads identically there.
  packToolsRunNatively = bootchainPkgs.stdenv.buildPlatform.isx86_64;

  sunxiPackTools =
    if packToolsRunNatively then
      bootchainPkgs.buildPackages.runCommand "sunxi-pack-tools" { } ''
        mkdir -p $out/bin
        echo "Building on x86_64, copying binaries natively..."
        for f in ${orangepiBuild}/external/packages/pack-uboot/tools/*; do
          if [ ! -f "$f" ]; then continue; fi
          fname=$(basename "$f")
          cp "$f" $out/bin/$fname
          chmod +x $out/bin/$fname
        done
      ''
    else
      bootchainPkgs.buildPackages.runCommand "sunxi-pack-tools"
        {
          nativeBuildInputs = [ bootchainPkgs.buildPackages.qemu ];
        }
        ''
          mkdir -p $out/bin
          echo "Building on ${bootchainPkgs.stdenv.buildPlatform.system}, using QEMU..."
          X86_LIBS="${pkgsi686.glibc}/lib:${pkgsi686.stdenv.cc.cc.lib}/lib"
          X86_64_LIBS="${pkgsx86_64.glibc}/lib:${pkgsx86_64.stdenv.cc.cc.lib}/lib"
          for f in ${orangepiBuild}/external/packages/pack-uboot/tools/*; do
            if [ ! -f "$f" ]; then continue; fi
            fname=$(basename "$f")

            # Some entries in tools/ are data files, not ELF binaries - copy those through untouched.
            if file "$f" | grep -q "ELF"; then
              if file "$f" | grep -q "x86-64"; then
                QEMU_BIN="${bootchainPkgs.buildPackages.qemu}/bin/qemu-x86_64"
                LIB_PATH="$X86_64_LIBS"
              else
                QEMU_BIN="${bootchainPkgs.buildPackages.qemu}/bin/qemu-i386"
                LIB_PATH="$X86_LIBS"
              fi

              cat <<EOF > $out/bin/$fname
          #!/bin/sh
          exec $QEMU_BIN -L $LIB_PATH "$f" "\$@"
          EOF
              chmod +x $out/bin/$fname
            else
              cp "$f" $out/bin/$fname
              chmod +x $out/bin/$fname
            fi
          done
        '';

  # ---------------------------------------------------------------------------------------------------------------------------
  # Vendor U-Boot (32-bit ARM), built from source and packed into Allwinner's TOC1 container.
  # ---------------------------------------------------------------------------------------------------------------------------
  ubootOrangePi4Pro = bootchainPkgs.buildUBoot {
    version = "6.6-vendor";
    src = bootchainPkgs.fetchFromGitHub {
      owner = "orangepi-xunlong";
      repo = "u-boot-orangepi";
      # The head of the branch v2018.05-sun60iw2, the same commit Armbian pins. A commit, not the branch name: a branch moves
      # and the hash stops matching.
      rev = "b791be842935b27268ae3d00e943a9075495f30a";
      hash = "sha256-mR7u0eXr78lsL5G8JxgKYLNb5iTlfnoMj0aTrT8R01g=";
    };

    # This is the defconfig Orange Pi's own board recipe uses for the 4 Pro (BOOTCONFIG= in orangepi-build's
    # external/config/boards/orangepi4pro.conf), and the one Armbian inherits. Despite the "t736" (a devkit) name, this is the
    # correct, hardware-tested choice. The board's real identity - DRAM timing, pin muxing - does not come from this defconfig;
    # it comes from the board-specific boot0 and sys_config blobs packed in postBuild, and the Linux kernel gets the real board
    # DTB separately via hardware.deviceTree.
    defconfig = "sun60iw2p1_t736_defconfig";

    # Ours, each saying in its header why it is needed.
    extraPatches = [ ./opi4pro-uboot-patches/sunxi-seed-kernel-rng-from-trng.patch ];

    # The build's real outputs are not u-boot.bin but the two Allwinner images produced by postBuild's packing step.
    filesToInstall = [
      "boot0_sdcard.fex"
      "boot_package.fex"
    ];

    # Deliberately empty. nixpkgs whitespace-splits each element of `makeFlags`, so a flag with spaces in its value (like
    # KCFLAGS below) would be shredded into separate make arguments. Flags go through makeFlagsArray in preBuild instead.
    makeFlags = [ ];

    preBuild = ''
      # These are exactly the flags Armbian applies to this tree (post_config_uboot_target__sun60iw2_vendor_quirks).
      #
      # -fomit-frame-pointer is LOAD-BEARING. Do not remove it as a "cleanup".
      #   U-Boot's cleanup_before_linux_select() flushes the D-cache and then disables it. The vendor's own comment in that
      #   function states this is only safe because nothing is pushed onto the stack between the flush and the disable. A
      #   frame-pointer prologue (push {r7}; add r7, sp, #0) violates exactly that: it writes to the stack after the flush,
      #   those cache lines are dirty when the cache is disabled without writeback, and the popped return address comes back as
      #   garbage. The CPU then branches into nowhere and dies with "undefined instruction" at a wild pc, roughly 200 lines into
      #   the boot log, with no hint of the cause.
      #   Ubuntu's arm-linux-gnueabi-gcc (which Armbian uses) omits the frame pointer by default at -O2; every nixpkgs ARM
      #   cross-GCC keeps it. U-Boot itself only passes -fomit-frame-pointer to HOSTCFLAGS, never to the target build, so we
      #   must supply it. KCFLAGS is appended to KBUILD_CFLAGS (Makefile line ~736), which is the supported injection point.
      #
      # -fcommon reverses GCC >= 10's -fno-common default, which this 2018 code predates. The -Wno-* flags silence warnings that
      # this tree turns into errors under modern compilers.
      makeFlagsArray+=("KCFLAGS=-fcommon -fomit-frame-pointer -Wno-error -Wno-attributes -Wno-array-bounds -Wno-maybe-uninitialized -Wno-stringop-overflow")
    '';

    nativeBuildInputs = with bootchainPkgs; [
      bison
      flex
      swig
      python3
      bash
      tinyxxd # provides `xxd`, which the vendor Makefile uses to generate board/sunxi/sunxi_challenge.c
      git # the vendor Makefile calls `git describe` for the version string; postPatch creates a dummy repo for it
      bc
      perl
      findutils
      util-linux
      sunxiPackTools # puts update_dtb / update_uboot / script / dragonsecboot on PATH for postBuild
      pkgsArmLinuxGnueabi.buildPackages.gcc13
      pkgsArmLinuxGnueabi.buildPackages.binutils
      # The vendor Makefile unconditionally probes for a RISC-V toolchain (for other SoCs in the family that have a RISC-V
      # coprocessor). It is not used for this board, but its absence breaks the build, so provide one.
      pkgsCross.riscv64-embedded.buildPackages.gcc
      pkgsCross.riscv64-embedded.buildPackages.binutils
      # NOTE: `dtc` is deliberately NOT here. The build must use the tree's OWN dtc (rebuilt in postConfigure), not nixpkgs'.
    ];

    postConfigure = ''
      # Raise the autoboot countdown from the vendor default (2s) to 5s. This is a recovery/debugging affordance: 2 seconds is
      # very hard to catch on a serial console, and reaching the "=>" prompt is the only way to intervene if a boot script or
      # kernel is broken. Costs 13 seconds per boot; worth it on a board with no other recovery path.
      # (`./scripts/config` is a Linux-kernel helper that does not exist in U-Boot 2018, hence the .config fallback.)
      echo "Setting CONFIG_BOOTDELAY=5..."
      if [ -x ./scripts/config ]; then
        ./scripts/config --set-val BOOTDELAY 5
      else
        sed -i '/CONFIG_BOOTDELAY/d' .config
        echo "CONFIG_BOOTDELAY=5" >> .config
      fi

      # The Crypto Engine driver, for the TRNG that opi4pro-uboot-patches/sunxi-seed-kernel-rng-from-trng.patch seeds the
      # kernel's KASLR and RNG from. The defconfig's SUNXI_CE_30=y sits inside a choice that only exists with the driver on,
      # so olddefconfig would drop it and pick the first version, CE 1.0, which is not this SoC's: both are set, and checked.
      sed -i '/CONFIG_SUNXI_CE_/d' .config
      printf '%s\n' CONFIG_SUNXI_CE_DRIVER=y CONFIG_SUNXI_CE_30=y >> .config
      make olddefconfig
      for option in CONFIG_SUNXI_CE_DRIVER CONFIG_SUNXI_CE_30 CONFIG_OF_BOARD_SETUP; do
        grep -qx "$option=y" .config || { echo "FATAL: $option is not =y after olddefconfig"; exit 1; }
      done

      # The vendor tree COMMITS a prebuilt x86-only binary at scripts/dtc/dtc. On any non-x86 builder it cannot execute, and
      # Kbuild needs a working dtc to compile the control device tree that gets appended to u-boot.bin. Rebuild it from the
      # tree's own dtc source for the build platform - this is exactly what Armbian does in its family config.
      if ! ./scripts/dtc/dtc --version > /dev/null 2>&1; then
        echo "Rebuilding in-tree scripts/dtc for the build platform..."
        rm -f scripts/dtc/dtc
        make -f scripts/Makefile.build obj=scripts/dtc srctree=. objtree="$PWD" HOSTCC=cc HOSTCFLAGS="-O2 -fcommon" LEX=flex YACC=bison
        ./scripts/dtc/dtc --version
      fi
    '';

    postPatch = ''
      echo "Patching hardcoded paths and setting up hermetic toolchains..."
      patchShebangs scripts/
      if [ -f Makefile ]; then sed -i 's|/bin/bash|${bootchainPkgs.buildPackages.bash}/bin/bash|g' Makefile; fi

      # The vendor Makefile tries to untar toolchains it expects to find in ../tools/toolchain/. We supply the toolchains via
      # symlinks below instead, so delete the tar/mkdir lines that would fail in the sandbox.
      find . -name "Makefile" -o -name "*.mk" -o -name "config.mk" | xargs sed -i -E '/tar .*(toolchain|gcc-linaro|riscv64)/d' || true
      find . -name "Makefile" -o -name "*.mk" -o -name "config.mk" | xargs sed -i -E '/mkdir .*(toolchain|gcc-linaro|riscv64)/d' || true

      # The vendor Makefile HARDCODES CROSS_COMPILE to these exact paths (with `:=`, so it overrides anything we pass on the
      # command line). Rather than fight it, we materialize the directories it expects and point them at our Nix toolchains.
      # The ARM directory name mentions gcc-linaro 7.2.1, but the actual compiler behind the symlinks is our GCC 13 - only the
      # path is load-bearing, not the version.
      ARM32_BIN_DIR="../tools/toolchain/gcc-linaro-7.2.1-2017.11-x86_64_arm-linux-gnueabi/bin"
      RISCV_BIN_DIR="../tools/toolchain/riscv64-linux-x86_64-20200528/bin"
      mkdir -p "$ARM32_BIN_DIR" "$RISCV_BIN_DIR"
      for tool in gcc as ld ar nm objcopy objdump ranlib strip size readelf c++ g++ cpp; do
        real_tool=$(type -p armv7l-unknown-linux-gnueabi-$tool)
        if [ -n "$real_tool" ]; then ln -s "$real_tool" "$ARM32_BIN_DIR/arm-linux-gnueabi-$tool"; fi
      done
      # The RISC-V toolchain is probed but unused for this board; several prefix spellings are covered because different parts
      # of the vendor tree spell it differently.
      for tool in gcc as ld ar nm objcopy objdump ranlib strip size readelf; do
        real_tool=$(type -p riscv64-none-elf-$tool)
        if [ -n "$real_tool" ]; then
          for prefix in riscv64-unknown-linux-gnu- riscv64-unknown-elf- riscv64-linux-gnu- riscv64-none-elf-; do
            ln -s "$real_tool" "$RISCV_BIN_DIR/$prefix$tool" || true
          done
        fi
      done

      # scripts/sunxi_ubootools is another committed x86-only binary. The Makefile runs it on u-boot-nodtb.bin to stamp a
      # "dtb_offset" field into Allwinner's private header. Armbian's known-good binary has dtb_offset = 0 (verified by dumping
      # 0x4a0004f0 from a running board), i.e. the field is not needed to boot. Stubbing the tool out matches that reference
      # exactly and avoids emulating another proprietary binary. If you ever DO want it to run, it is dynamically linked (unlike
      # the pack tools), so a QEMU wrapper also needs patchelf to set its interpreter.
      cat << 'EOF' > scripts/sunxi_ubootools
      #!/usr/bin/env bash
      exit 0
      EOF
      chmod +x scripts/sunxi_ubootools
      patchShebangs scripts/sunxi_ubootools

      # Allwinner hardcodes `bootdelay = 1;` as the first statement of __abortboot() (common/autoboot.c), which discards both
      # CONFIG_BOOTDELAY and the `bootdelay` environment variable. That is why `printenv` reports bootdelay=5 while the board
      # still counts down from 1 (printing "1" then "0", so it looks like ~2 seconds). Delete the line so the configured value
      # is actually honoured. Without this there is no way to reach the "=>" prompt except by mashing a key at exactly the right
      # moment — which matters, because that prompt is this board's only recovery mechanism.
      sed -i '/^[[:space:]]*bootdelay = 1;[[:space:]]*$/d' common/autoboot.c
      if grep -qE '^[[:space:]]*bootdelay = 1;' common/autoboot.c; then
        echo "FATAL: the bootdelay hardcode in common/autoboot.c is still present"; exit 1
      fi

      # The vendor Makefile calls `git describe` for the version banner; an empty repo satisfies it inside the Nix sandbox.
      git init -b main && git config user.name "Nix" && git config user.email "nix@local" && git commit --allow-empty -m "init"
    '';

    # Turn the compiled u-boot.bin into the two images boot0 and the BROM actually read from raw SD offsets. This mirrors
    # Armbian's uboot_custom_postprocess() step for step.
    postBuild = ''
      set -e
      echo "=== Packing U-Boot using Allwinner proprietary tools ==="

      # bin/ supplies the shared SoC boot assets: boot_package.cfg (the TOC1 manifest), monitor.fex (BL31), scp.fex, and dts/.
      mkdir -p pack_work
      cp -r ${orangepiBuild}/external/packages/pack-uboot/sun60iw2/bin/. ./pack_work/
      cd pack_work

      # Some revisions of the pack-uboot directory ship these as .bin; boot_package.cfg refers to them as .fex.
      if [ -f monitor.bin ] && [ ! -f monitor.fex ]; then cp monitor.bin monitor.fex; fi
      if [ -f scp.bin ] && [ ! -f scp.fex ]; then cp scp.bin scp.fex; fi

      # Our freshly compiled U-Boot becomes the "u-boot" item of the package.
      cp ../u-boot.bin u-boot.fex

      # Compile the SoC device tree with the tree's OWN dtc (rebuilt in postConfigure), then let update_dtb pad/fix it up.
      # This DTB is separate from the kernel's DTB; it configures U-Boot itself.
      ../scripts/dtc/dtc -p 2048 -W no-unit_address_vs_reg -@ -O dtb -o uboot.dtb -b 0 dts/u-boot-current.dts
      cp uboot.dtb sunxi.fex
      update_dtb sunxi.fex 4096

      # sys_config is Allwinner's board description (DRAM parameters, pin muxing, PMIC). It must be the OrangePi 4 Pro one -
      # Armbian's board file mandates a per-board blob and states there is no valid generic default. The proprietary `script`
      # tool compiles it to sys_config.bin, which update_uboot then stamps into U-Boot's header. That stamp is what sets the
      # `monitor_exist` byte U-Boot reads at runtime to decide whether to do the SMC handoff to BL31 (rather than an invalid
      # direct 32-bit jump into the 64-bit kernel). The tools require CRLF line endings.
      cp ${armbianBuild}/packages/blobs/sunxi/sun60iw2/sys_config_orangepi.fex sys_config.fex
      perl -pi -e 's/\r?\n/\r\n/' sys_config.fex
      export LC_ALL=C
      ${sunxiPackTools}/bin/script sys_config.fex

      update_uboot -no_merge u-boot.fex sys_config.bin

      # dragonsecboot assembles the final TOC1 container from boot_package.cfg: the u-boot, monitor, and scp items.
      sed -i 's/$/\r/' boot_package.cfg
      dragonsecboot -pack boot_package.cfg

      # boot0 is the DRAM-init blob the BROM loads. Board-specific: it carries this board's DRAM timings.
      cp ${armbianBuild}/packages/blobs/sunxi/sun60iw2/boot0_sdcard_orangepi4pro.fex ../boot0_sdcard.fex
      cp boot_package.fex ../boot_package.fex

      echo "--- Final Bootloader Sizes ---"
      ls -l ../boot0_sdcard.fex ../boot_package.fex
      cd ..
      echo "=== Packing complete! ==="
    '';
  };

  # ---------------------------------------------------------------------------------------------------------------------------
  # Vendor kernel .config, with software-RAID (MD) and the NFS server (NFSD) re-enabled.
  # ---------------------------------------------------------------------------------------------------------------------------
  # The Armbian vendor config ships with two whole subsystems OFF that the NAS needs:
  #   * MD (`# CONFIG_MD is not set`) — leaves the running kernel with no /proc/mdstat and no md_mod, so mdadm/boot.swraid
  #     cannot assemble the NAS array no matter how they are configured. MD_RAID456 is the raid5/6 driver; RAID6_PQ (which it
  #     needs) is already =y in the vendor config, and the async_tx helpers it selects are pulled in by `make oldconfig`.
  #   * NFSD (`# CONFIG_NFSD is not set`) — the vendor config enables only the NFS *client* (CONFIG_NFS_FS=m). With NFSD off the
  #     kernel never registers the `nfsd` pseudo-filesystem, so `proc-fs-nfsd.mount` fails ("unknown filesystem type 'nfsd'")
  #     and nfs-server.service cannot start. NFSD_V4 gives the NFSv4-only server this NAS exports; oldconfig pulls in the
  #     SUNRPC/GSS deps it selects.
  # We re-enable both built-in, matching this kernel's monolithic style (the array lives in stage 2 on the NVMe-rooted system,
  # not in the initrd).
  #
  # This has to be done by rewriting the configfile: linuxManualConfig only applies the `.patch` field of kernelPatches and
  # ignores their `extraConfig`. We drop each symbol's "is not set" line and append it as =y; `make oldconfig` in the kernel
  # build then reconciles and pulls in whatever each symbol selects. Sub-options that do not appear in the vendor config at all
  # (e.g. NFSD_V4, hidden while NFSD is off) simply have nothing to drop and are appended as =y.
  #
  # dm-crypt was added for the same reason: this kernel has NO device-mapper at all, so the NAS cannot hold an encrypted
  # volume of any kind. `BLK_DEV_DM` and `DM_CRYPT` live under the same MD menu, so enabling MD above is what makes them
  # reachable in the first place - before that they did not appear in the vendor .config even as "is not set" lines, which is
  # precisely the shape of symbol `make oldconfig` will silently default back to `n`. Hence kernelConfigAssertions below.
  # `BLK_DEV_LOOP` is already =y in the vendor config, so a LUKS container file needs nothing extra.
  #
  #   CRYPTO_XTS                the mode LUKS2 uses by default (aes-xts-plain64)
  #   CRYPTO_AES_ARM64_CE_BLK   the A733's ARMv8 crypto-extension AES. Without it the generic C implementation is used and
  #                             throughput on 1.4 TB of data is not acceptable; the CPU advertises `aes pmull sha2`.
  #   CRYPTO_USER_API_SKCIPHER  the AF_ALG socket interface cryptsetup uses to benchmark and to check availability
  kernelExtraEnabledSymbols = [
    "MD"
    "BLK_DEV_MD"
    "MD_AUTODETECT"
    "MD_RAID0"
    "MD_RAID1"
    "MD_RAID10"
    "MD_RAID456"
    "NFSD"
    "NFSD_V4"
    "BLK_DEV_DM"
    "DM_CRYPT"
    "CRYPTO_XTS"
    "CRYPTO_AES_ARM64_CE_BLK"
    "CRYPTO_USER_API_SKCIPHER"
    # Authenticated encryption for the state container: dm-integrity under dm-crypt, so a corrupt sector returns
    # EIO at its own offset instead of plausible garbage. The array underneath detects nothing by itself - md RAID5
    # has no checksums, and its ext4 was created in 2017 without metadata_csum - so without this a silently wrong
    # sector is read, backed up faithfully, and found years later. See PLAN_ENCRYPTION.md step 6.
    #
    # DM_INTEGRITY selects BLK_DEV_INTEGRITY, DM_BUFIO, CRYPTO_SKCIPHER and ASYNC_XOR on its own; the three below
    # are the hmac-sha256 profile and are not implied by anything.
    "DM_INTEGRITY"
    "CRYPTO_HMAC"
    "CRYPTO_SHA256"
    # The ARMv8 Crypto Extensions SHA-2 path. The A733 advertises `sha2`, and integrity hashes every sector on
    # every read - the generic C implementation would make the tag check the bottleneck rather than the disk.
    "CRYPTO_SHA2_ARM64_CE"
    # Pressure stall information: /proc/pressure/*, which systemd-oomd's unit is conditioned on (ConditionPathExists=
    # /proc/pressure/memory). The vendor config has it off, so oomd was skipped at every boot. PSI_DEFAULT_DISABLED is hidden
    # while PSI is off, so it defaults to n and the accounting is on without a psi=1 on the command line.
    "PSI"
    # Tracing, for perf and bpftrace: function and syscall tracers, kprobe/uprobe events and BPF programs attached to them.
    # Armbian's config turns these on too; they are listed so the assertion keeps them if Armbian ever drops one. Dynamic ftrace
    # patches the call sites only while a tracer is attached, so the cost when idle is a larger kernel, not CPU. BTF gives
    # bpftrace the kernel's types without kernel headers; it needs pahole at build time, which nixpkgs' kernel build has.
    "FTRACE"
    "FUNCTION_TRACER"
    "FUNCTION_GRAPH_TRACER"
    "DYNAMIC_FTRACE"
    "FTRACE_SYSCALLS"
    "KPROBES"
    "KPROBE_EVENTS"
    "UPROBE_EVENTS"
    "BPF_EVENTS"
    "DEBUG_INFO_BTF"
    # Hardening. Yama and Landlock are named in the lsm= the kernel command line already carries, and in CONFIG_LSM, but
    # were not built, so only capability and bpf were active. RANDOMIZE_KSTACK_OFFSET is built and off by default; this turns
    # it on without a randomize_kstack_offset=on parameter. RANDOMIZE_BASE (KASLR) needs a seed from the bootloader in
    # /chosen/kaslr-seed; whether the vendor U-Boot provides one shows in dmesg ("KASLR disabled due to lack of seed").
    "SECURITY_YAMA"
    "SECURITY_LANDLOCK"
    "RANDOMIZE_KSTACK_OFFSET_DEFAULT"
    "RANDOMIZE_BASE"
    # The NVMe root is behind the PCIe controller. As modules they would not be in the initrd and stage 1 would never find the
    # root; listed so the assertion catches it, as almost happened when Armbian's config became a defconfig.
    "AW_PCIE_RC"
    "BLK_DEV_NVME"
    # zram is the only swap on this board, and Armbian's config builds it as a module. Built in, the swap does not depend on
    # the module being loaded before zram-generator and the udev rule that sets its mem_limit.
    "ZRAM"
  ];
  # Symbols set to a value rather than =y.
  #   RTC_*_DEVICE: the only RTC on this board is the HYM8563 on I2C, registered as rtc0; there is no rtc1, which the vendor
  #     config used to name, and then nothing set the clock at boot. rtc0 is also the Kconfig default Armbian's config now
  #     relies on; listed so the assertion holds it.
  #   NFT_FIB_*: the nftables firewall's reverse path filter is a `fib` rule in an inet table, so it needs nft_fib_inet,
  #     which depends on the IPv4 and IPv6 ones. On a kernel without them `nft -f` refuses the whole ruleset, and the board
  #     boots with no firewall at all. Modules, as Armbian builds them: NF_TABLES is a module here, so they cannot be =y
  #     without building nf_tables in, and nft loads them on demand. Armbian's config had them off until 2026-10-20.
  kernelConfigValues = [
    ''RTC_HCTOSYS_DEVICE="rtc0"''
    ''RTC_SYSTOHC_DEVICE="rtc0"''
    "NFT_FIB_INET=m"
    "NFT_FIB_IPV4=m"
    "NFT_FIB_IPV6=m"
  ];
  # Symbols turned off. IPsec ESP: Armbian forces these off for this vendor kernel ("Dirty Frag / Fragnesia: this vendor
  # kernel has no fix", custom_kernel_config__sun60iw2_dirty_frag in config/sources/families/sun60iw2.conf). That is a hook of
  # Armbian's build, not a line of the config file, so it has to be repeated here. Nothing here uses IPsec. XFRM_ESP goes
  # with them, since only they select it.
  # The Goodix touchscreen: the board's device tree declares one at i2c-5 0x14 for Orange Pi's LCD kit, which the NAS does not
  # have, so the module was loaded at every boot to fail its probe and log I2C bus errors.
  # RT_GROUP_SCHED: with it, cgroup v2 refuses to enable the cpu controller in a cgroup holding a realtime process, so
  # systemd's CPUWeight/CPUQuota would silently stop applying to that unit. systemd recommends it off; Armbian's config has it
  # on.
  kernelDisabledSymbols = [
    "INET_ESP"
    "INET6_ESP"
    "TOUCHSCREEN_GOODIX"
    "RT_GROUP_SCHED"
  ];
  # Where the kernel's own outputs put the modules tree. Named once because kernelConfigAssertions has to find the
  # post-oldconfig .config under exactly this path.
  kernelModDirVersion = kernelStableVersion;

  # The vendor tree is kernel.org's 6.6.98 plus Allwinner's additions (bsp/, the A733 device trees, Motorcomm's PHY driver,
  # build plumbing), and nobody publishes the 6.6 stable fixes for it. So they are applied here: the diff between two
  # kernel.org releases, taken from the tarballs kernel.org signs (sha256sums.asc, by the checksum autosigner
  # B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1). It is an explicit pin, not nixpkgs' linux_6_6, for the same reason the boot
  # chain is pinned: a flake update must never rebuild this kernel, and every new one is a reboot only the board can test.
  # To move on, set kernelStableVersion and its hash from https://cdn.kernel.org/pub/linux/kernel/v6.x/sha256sums.asc
  # (`nix hash convert --hash-algo sha256 --to sri <hex>`). kernelStableBase only moves with the vendor tree's SUBLEVEL.
  kernelStableBase = "6.6.98";
  kernelStableVersion = "6.6.165";
  kernelOrgTarball =
    version: hash:
    bootchainPkgs.fetchurl {
      url = "mirror://kernel/linux/kernel/v6.x/linux-${version}.tar.xz";
      inherit hash;
    };

  # What the diff leaves out: tools/ and Documentation/ are not built; drivers/net/phy/motorcomm.c is the vendor's own driver
  # (the one the board's YT8531 PHY binds to), a replacement of upstream's, so stable's hunks for it cannot apply - and the
  # stable change to that file up to 6.6.161 is a conversion from of_property_* to device_property_*, not a fix.
  # --no-dereference keeps diff from following the symlinks under scripts/dtc/include-prefixes, which would put every
  # device-tree hunk in twice. Anything diff cannot express as a hunk (a binary file, a symlink that changed, a file that
  # became a directory) fails the build here, instead of being dropped in silence.
  kernelStablePatch =
    bootchainPkgs.buildPackages.runCommand "linux-${kernelStableBase}-to-${kernelStableVersion}.patch"
      {
        base = kernelOrgTarball kernelStableBase "sha256-KWo0xQCrwixDS5Z9Rx11VoiR8GqY8R/DHF55sDf0XeU=";
        target = kernelOrgTarball kernelStableVersion "sha256-2EPnv4PdqVL9NjDz7KkBMImMlnJ6+IAerxK1sn1rTQg=";
        nativeBuildInputs = [ bootchainPkgs.buildPackages.patchutils ];
      }
      ''
        tar xf "$base"
        tar xf "$target"
        status=0
        diff -ruN --no-dereference linux-${kernelStableBase} linux-${kernelStableVersion} > full.patch || status=$?
        # diff exits 1 when the trees differ, which is the point; 2 is trouble.
        [ "$status" -le 1 ] || exit "$status"
        excluded='^(tools|Documentation)/|^drivers/net/phy/motorcomm\.c$'
        if grep -E '^(Binary files|Symbolic links|File) ' full.patch \
            | sed -E 's|^[A-Za-z ]+ linux-${kernelStableBase}/([^ ]+) .*|\1|' \
            | grep -Ev "$excluded"; then
          echo "FATAL: the paths above changed in a way a patch cannot carry" >&2
          exit 1
        fi
        filterdiff -p1 -x 'tools/*' -x 'Documentation/*' -x 'drivers/net/phy/motorcomm.c' full.patch > "$out"
      '';

  # The vendor source with the stable fixes in, which both the config expansion and the kernel build use, so Kconfig sees the
  # same tree in both. The base check is what keeps a vendor bump that rebases from applying a diff meant for another
  # release: the diff would mostly apply, and the result would be neither release.
  kernelSrc = bootchainPkgs.applyPatches {
    name = "linux-${kernelStableVersion}-sun60iw2-source";
    src = vendorKernelSrc;
    patches = [ kernelStablePatch ];
    # A file stable deletes comes out of `diff -N` as one that is emptied, and patch keeps it at 0 bytes unless told to
    # remove it. The vendor's changes to the top Makefile shift the stable hunks there, and patch would keep a .orig of it.
    patchFlags = [
      "-p1"
      "--remove-empty-files"
      "--no-backup-if-mismatch"
    ];
    prePatch = ''
      base="$(sed -nE 's/^(VERSION|PATCHLEVEL|SUBLEVEL) = //p' Makefile | paste -sd.)"
      if [ "$base" != "${kernelStableBase}" ]; then
        echo "FATAL: the vendor tree is $base, the stable diff starts at ${kernelStableBase}" >&2
        exit 1
      fi
    '';
    postPatch = ''
      version="$(sed -nE 's/^(VERSION|PATCHLEVEL|SUBLEVEL) = //p' Makefile | paste -sd.)"
      if [ "$version" != "${kernelStableVersion}" ]; then
        echo "FATAL: the patched tree is $version, expected ${kernelStableVersion}" >&2
        exit 1
      fi
    '';
  };

  # Pinned to a commit of the vendor branch orange-pi-6.6-sun60iw2, which carries the A733/sun60iw2 support. This used to be
  # the branch name itself, and when upstream pushed new commits to it the hash stopped matching and the build failed.
  # 2ac08e8 (2026-09-17) is the branch head after the aiot-linux v1.4.9 and v1.5.0 syncs. To move on, take the branch head, set
  # rev to its full SHA and update hash (nix-prefetch-url --unpack on its github archive), then check the PCIe root complex
  # compatible in sun60iw2p1.dtsi still matches the driver this config builds (CONFIG_AW_PCIE_RC=y,
  # "allwinner,sunxi-pcie-v300-rc"). The syncs alone (e5f2886, 1ecd47b) switched it to the dw-sunxi driver, which this config
  # does not build, so the NVMe root would not appear; 2ac08e8 switched it back. A head that rebases onto another 6.6 release
  # also moves kernelStableBase, and the stable diff has to be checked against the vendor's changes again (kernelSrc fails
  # the build when the two disagree, but not when a new vendor change collides with a stable one).
  vendorKernelSrc = bootchainPkgs.fetchFromGitHub {
    owner = "orangepi-xunlong";
    repo = "linux-orangepi";
    rev = "2ac08e8c7cdc28abbdc5c9a9dd812f887ae9c79f";
    hash = "sha256-oPsxtTdGO80KevjX+YOrLrOtJy/CBIrTWRQ7KtSc0KY=";
  };

  # Armbian's file with our lists applied, expanded into a complete .config by this tree's own Kconfig.
  #
  # Armbian keeps the file in savedefconfig form, which lists only what differs from the Kconfig defaults, and nixpkgs runs
  # `make oldconfig` on it with stdin at EOF. Those two do not mix: a choice counts as answered only when every one of its
  # visible members has a line in the file, so a defconfig that says CONFIG_AW_PCIE_RC=y and omits the other members leaves
  # the choice NEW, oldconfig asks "[M/y/?]", reads EOF and takes M - the PCIe controller the NVMe root is behind becomes a
  # module that is not in the initrd. olddefconfig resolves the same file to y. So it runs here, with the cross compiler,
  # pahole and make the kernel build uses (Kconfig asks the toolchain what it supports, and DEBUG_INFO_BTF depends on the
  # pahole version), and the kernel's postConfigure below checks that nixpkgs' oldconfig then changes nothing.
  # A complete file is also what nixpkgs' sysctl module expects: it greps CONFIG_ARCH_MMAP_RND_BITS_MAX from this configfile.
  vendorKernelConfig =
    bootchainPkgs.runCommandCC "linux-sun60iw2-vendor-md-nfsd.config"
      {
        base = "${armbianBuild}/config/kernel/linux-sun60iw2-vendor.config";
        symbols = kernelExtraEnabledSymbols;
        disabledSymbols = kernelDisabledSymbols;
        configValues = kernelConfigValues;
        depsBuildBuild = [ bootchainPkgs.buildPackages.stdenv.cc ];
        nativeBuildInputs = with bootchainPkgs; [
          gnumake42
          flex
          bison
          bc
          perl
          pahole
        ];
      }
      ''
        cat "$base" > defconfig
        for kv in $configValues; do
          name="''${kv%%=*}"
          sed -i "/^CONFIG_$name=/d; /^# CONFIG_$name is not set\$/d" defconfig
          echo "CONFIG_$kv" >> defconfig
        done
        for s in $symbols; do
          sed -i "/^# CONFIG_$s is not set\$/d" defconfig
          echo "CONFIG_$s=y" >> defconfig
        done
        for s in $disabledSymbols; do
          sed -i "/^CONFIG_$s=[ym]\$/d" defconfig
          echo "# CONFIG_$s is not set" >> defconfig
        done

        # The kernel derivation's own make flags (O=$(buildRoot), the unwrapped CC and LD, HOSTCC, ARCH, CROSS_COMPILE), so
        # Kconfig probes exactly the toolchain the build will. With the cc wrapper instead, CC_CAN_LINK came out y here and n
        # in the build, and the postConfigure check failed on it.
        export buildRoot="$PWD/build"
        mkdir "$buildRoot"
        cp defconfig "$buildRoot/.config"
        make -C ${kernelSrc} ${lib.escapeShellArgs orangepiVendorKernel.makeFlags} olddefconfig
        cp "$buildRoot/.config" "$out"
      '';

  # ---------------------------------------------------------------------------------------------------------------------------
  # Vendor Linux kernel (aarch64, 6.6 with the stable fixes above).
  # ---------------------------------------------------------------------------------------------------------------------------
  orangepiVendorKernel =
    (bootchainPkgs.linuxManualConfig {
      inherit (bootchainPkgs) stdenv;

      version = "${kernelStableVersion}-sun60iw2";
      modDirVersion = kernelModDirVersion;

      src = kernelSrc;

      # Armbian's kernel config for this board, which started as a copy of Orange Pi's own, expanded above. The in-tree
      # defconfig make targets do not match the board, which is why this file is used and not one of them.
      configfile = vendorKernelConfig;

      # Declared rather than parsed out of the .config, which is what `allowImportFromDerivation = true` used to do here.
      # That flag makes nixpkgs `readFile` the BUILT config file, so merely EVALUATING this machine first has to BUILD
      # `vendorKernelConfig` - import-from-derivation. Since the boot chain became a cross set that derivation is
      # x86_64-linux, so the board could no longer evaluate its own configuration: `nixos-rebuild` on the Orange Pi died
      # with "platform mismatch" before building anything, and only a cache hit on that one output could rescue it.
      # nixpkgs' own kernels never have this problem because generic.nix supplies these same three symbols directly.
      #
      # Only two of them are actually read (`isModular` and `withRust` in pkgs/os-specific/linux/kernel/build.nix); nothing
      # consults the rest of the config, and DTB installation comes from `stdenv.hostPlatform.linux-kernel.DTB`, not from
      # here. The values match what the vendor config really contains (`CONFIG_MODULES=y`, no `CONFIG_RUST`), which is why
      # this leaves the kernel's drvPath byte-identical - it is not a rebuild, only a cheaper way to learn the same facts.
      # If a future symbol here ever has to reflect the vendor config, read it from `kernelExtraEnabledSymbols`/the Armbian
      # file at eval time; do NOT reach for the IFD flag again.
      config = {
        CONFIG_MODULES = "y";
        CONFIG_FW_LOADER = "y";
        CONFIG_RUST = "n";
      };

      # The four device-tree fixups Armbian carries on top of the vendor tree for this specific board: correct model string,
      # disable the unpopulated UFS controller, disable the absent AXP515 battery-management chip, and disable the unpopulated
      # AC101 audio codec. Without these the kernel probes hardware that is not on the board.
      #
      # Then ours, in opi4pro-kernel-patches/: what the vendor's bsp/ needs to build against the 6.6 stable fixes, and what
      # the vendor tree needs to build with the boot chain's compiler, each one saying in its header which change it
      # follows and when it can go. A fix to bsp/ covers every occurrence of the symbol there (`grep -rn`), not only the
      # files this config builds: the build errors list only what today's kernelConfig compiles.
      kernelPatches =
        map
          (n: {
            name = n;
            patch = "${armbianBuild}/patch/kernel/archive/sun60iw2-opi-vendor/${n}";
          })
          [
            "0001-orangepi4pro-set-model-string.patch"
            "0002-orangepi4pro-disable-unused-ufs.patch"
            "0003-orangepi4pro-disable-axp515-bmu.patch"
            "0004-orangepi4pro-disable-unpopulated-ac101-audio.patch"
          ]
        ++ [
          {
            name = "bsp-pinctrl-gpio-direction-api-6.6.148";
            patch = ./opi4pro-kernel-patches/bsp-pinctrl-gpio-direction-api-6.6.148.patch;
          }
          {
            name = "bsp-dwc3-xhci-debug-port-registers-6.6.158";
            patch = ./opi4pro-kernel-patches/bsp-dwc3-xhci-debug-port-registers-6.6.158.patch;
          }
          {
            name = "bsp-cpufreq-exit-returns-void-6.6.160";
            patch = ./opi4pro-kernel-patches/bsp-cpufreq-exit-returns-void-6.6.160.patch;
          }
          {
            name = "bsp-power-supply-dev-of-node-6.6.163";
            patch = ./opi4pro-kernel-patches/bsp-power-supply-dev-of-node-6.6.163.patch;
          }
          {
            name = "libbpf-discarded-qualifiers-gcc16";
            patch = ./opi4pro-kernel-patches/libbpf-discarded-qualifiers-gcc16.patch;
          }
        ];
      extraMeta.branch = "6.6";
    }).overrideAttrs
      (old: {
        enableParallelBuilding = true;

        # nixpkgs' oldconfig answers every question with the default, from stdin at EOF. With the complete file
        # vendorKernelConfig writes there should be none, so any difference here is a question nobody saw being answered.
        postConfigure = (old.postConfigure or "") + /* bash */ ''
          if ! diff <(grep -E '^(# )?CONFIG_' ${vendorKernelConfig} | sort) <(grep -E '^(# )?CONFIG_' "$buildRoot/.config" | sort); then
            echo "FATAL: make oldconfig changed the complete config vendorKernelConfig produced (the lines above)." >&2
            exit 1
          fi
        '';

        # nixpkgs copies the reconciled .config only into $dev, which no system closure carries, so the cache never has it.
        # In $out it ships with the kernel: readable on the board next to the Image, and kernelConfigAssertions can check it
        # from the cached system kernel instead of cross-compiling the whole kernel again just to produce $dev.
        postInstall = (old.postInstall or "") + /* bash */ ''
          install -Dm444 "$buildRoot/.config" "$out/config"
        '';
        # tells the servers' firewall-kernel check to read $out/config instead of $dev
        passthru = (old.passthru or { }) // {
          configInOut = true;
        };

        postPatch = (old.postPatch or "") + /* bash */ ''
          # The vendor's out-of-tree bsp/ directory uses `include $(src)/...`, which only resolves when building in-tree.
          # Rewrite to $(srctree)/$(src)/ so it also works from a separate build directory (which Nix always uses).
          find bsp/ -name Makefile -exec sed -i 's|include[[:space:]]\+\$(src)/|include \$(srctree)/\$(src)/|g' {} +

          # The vendor DTS declares memory@40000000 with a 32-bit-style reg property that understates RAM. Rewrite it to the
          # 64-bit cell format describing the real 4 GiB (base 0x40000000, size 0x1_00000000). Without this the kernel sees the
          # wrong amount of memory.
          find arch/arm64/boot/dts/allwinner/ -name "*.dts" -o -name "*.dtsi" | xargs perl -0777 -pi -e 's/(memory\@40000000\s*\{[^}]*?reg\s*=\s*)<[^>]+>;/\1<0x0 0x40000000 0x1 0x00000000>;/gs'

          # USB-2 host on the single USB-A port. The sunxi OTG manager (usbc0) is configured as an OTG port
          # (usb_port_type=0x2) that relies on ID-pin detection (usb_detect_type=0x1). This board has no ID GPIO, so detection
          # fails at boot ("get id is fail" / "usb detect mode isn't supported") and the USB-2 host controllers ehci0/ohci0
          # never come up - a USB-2 device on the port is invisible, and only the USB-3 xhci path works. The controllers
          # themselves are already fully enabled in the board .dts (&ehci0/&ohci0 status="okay" with phy_range + drvvbus); the
          # ONLY thing missing is the manager committing to host mode.
          #
          # Force a fixed host role by rewriting the two live properties in the board's &usbc0 override:
          #   usb_port_type   0x2 (OTG)    -> 0x1 (host)
          #   usb_detect_type 0x1 (detect) -> 0x0 (no detection; use the fixed port type)
          # This is the device-tree equivalent of the verified runtime `echo 1 > .../10.usbc0/otg_role`, which brought up buses
          # 5 (ehci0) and 6 (ohci0) and let a USB-2 device enumerate. Scoped to the board .dts, so the zero3w board and the
          # shared .dtsi are untouched. NOTE: there is also a COMMENTED usb_detect_type inside a `#ifdef TYPEC_DP` block just
          # above the live one - the perl below only rewrites lines that are NOT commented out.
          board_dts=arch/arm64/boot/dts/allwinner/sun60i-a733-orangepi-4-pro.dts
          perl -0777 -pi -e '
            s{(&usbc0\s*\{.*?)^\s*usb_port_type\s*=\s*<0x2>;}{''${1}\tusb_port_type = <0x1>;}sm;
            s{(&usbc0\s*\{.*?)^(?!\s*//)(\s*)usb_detect_type\s*=\s*<0x1>;}{''${1}''${2}usb_detect_type = <0x0>;}sm;
          ' "$board_dts"

          # Verify both edits landed (and that we did not accidentally leave the OTG value), so a future vendor-tree refactor
          # that renames or reformats the node fails the build instead of silently regressing USB-2 host support.
          if ! grep -qE '^\s*usb_port_type\s*=\s*<0x1>;' "$board_dts" \
             || ! grep -qE '^\s*usb_detect_type\s*=\s*<0x0>;' "$board_dts"; then
            echo "FATAL: failed to set usbc0 host mode (usb_port_type=0x1, usb_detect_type=0x0) in $board_dts" >&2
            exit 1
          fi
        '';

        nativeBuildInputs =
          with bootchainPkgs;
          [
            # GNU Make 4.4 changed how it handles some constructs this 2023-era vendor tree relies on; 4.2 builds it cleanly.
            # It must come first in PATH, hence prepending rather than appending.
            gnumake42
            ubootTools
            lz4
            zstd
            perl
            findutils
          ]
          ++ (old.nativeBuildInputs or [ ]);
      });

  # ---------------------------------------------------------------------------------------------------------------------------
  # Assert that every symbol we asked for actually survived `make oldconfig`.
  # ---------------------------------------------------------------------------------------------------------------------------
  # vendorKernelConfig above only *appends* `CONFIG_X=y` to a flat file. The kernel build then runs `make oldconfig`, which
  # re-derives a self-consistent configuration from the Kconfig dependency graph - and a symbol whose dependencies are not met
  # is silently turned back off. No error, no warning, the build succeeds, and the first symptom is a running NAS with no
  # dm-crypt. Asking for a symbol is not the same as getting it.
  #
  # This cannot be caught by booting a VM: qemu cannot emulate an Allwinner A733 with its vendor DTB and boot chain, so there
  # is no way to run this kernel outside the board. The check has to happen at build time, which is what this is.
  #
  # `make oldconfig` writes the reconciled configuration, and nixpkgs' build.nix copies it into the `dev` output. Reading it
  # back and grepping is therefore checking what the kernel was really built with, not what we hoped.
  #
  # buildPackages.runCommand, not runCommand: bootchainPkgs is a cross set, so a plain runCommand here would produce an
  # aarch64 derivation and need emulation to run a grep. The build platform is x86_64 and that is where this should run.
  kernelConfigAssertions =
    bootchainPkgs.buildPackages.runCommand "opi4pro-kernel-config-assertions"
      {
        kernel = orangepiVendorKernel;
        symbols = kernelExtraEnabledSymbols;
        disabledSymbols = kernelDisabledSymbols;
        configValues = kernelConfigValues;
      }
      ''
        cfg="$kernel/config"
        [ -f "$cfg" ] || { echo "FATAL: no reconciled .config at $cfg" >&2; exit 1; }

        missing=""
        for s in $symbols; do
          grep -q "^CONFIG_$s=y\$" "$cfg" || missing="$missing $s"
        done

        if [ -n "$missing" ]; then
          echo "FATAL: make oldconfig dropped these symbols from the vendor kernel config:" >&2
          for s in $missing; do
            echo "  CONFIG_$s -> $(grep -E "^(# )?CONFIG_$s( is not set|=)" "$cfg" || echo 'absent entirely')" >&2
          done
          echo "Their Kconfig dependencies are not met. Enabling a symbol requires enabling what it depends on." >&2
          exit 1
        fi

        # PSI is only useful here if it is on at boot. PSI_DEFAULT_DISABLED is hidden while PSI is off in the vendor config, so
        # oldconfig is expected to leave it at its default (n); if it ever comes out =y, /proc/pressure stays absent without psi=1.
        if grep -q "^CONFIG_PSI_DEFAULT_DISABLED=y\$" "$cfg"; then
          echo "FATAL: CONFIG_PSI_DEFAULT_DISABLED=y in the built kernel: PSI would need psi=1 on the command line." >&2
          exit 1
        fi

        for kv in $configValues; do
          if ! grep -qFx "CONFIG_$kv" "$cfg"; then
            echo "FATAL: CONFIG_$kv was asked for, the built kernel has: $(grep -E "^(# )?CONFIG_''${kv%%=*}( is not set|=)" "$cfg" || echo 'absent entirely')" >&2
            exit 1
          fi
        done

        # A symbol something else selects comes back on in oldconfig, whatever the configfile says.
        for s in $disabledSymbols; do
          if grep -qE "^CONFIG_$s=[ym]\$" "$cfg"; then
            echo "FATAL: CONFIG_$s is on in the built kernel, though kernelDisabledSymbols turns it off: something selects it." >&2
            exit 1
          fi
        done

        echo "all $(echo $symbols | wc -w) requested symbols are =y in the built kernel"
        touch $out
      '';

  # Flashes the raw Allwinner bootloader region of the SD card the board is currently running from.
  #
  # Why this exists: U-Boot is NOT on a filesystem. It lives in raw sectors (boot0 at 8 KiB, boot_package at 16400 KiB), which
  # `nixos-rebuild switch` deliberately never touches — the install hook only rewrites the FAT partition. So any change
  # to the U-Boot derivation (defconfig, KCFLAGS, patches, CONFIG_BOOTDELAY, ...) has no effect until this is run.
  #
  # Writing these sectors on a live, mounted card is safe: the region ends around 17.8 MiB and partition 1 starts at 48 MiB, so
  # no filesystem overlaps it. The board keeps running normally; the new bootloader takes effect on the next reboot.
  flashUboot = pkgs.writeShellApplication {
    name = "opi4pro-flash-uboot";
    runtimeInputs = with pkgs; [
      coreutils
      util-linux
      diffutils
    ];
    text = ''
      BOOT0="${ubootOrangePi4Pro}/boot0_sdcard.fex"
      PKG="${ubootOrangePi4Pro}/boot_package.fex"
      BOOT0_OFF_KIB=8      # fixed by the BROM: it reads boot0 from exactly this offset
      PKG_OFF_KIB=16400    # fixed by boot0: it reads the boot package from exactly this offset

      CHECK_ONLY=0
      [ "''${1:-}" = "--check" ] && CHECK_ONLY=1

      # --check too: reading the raw card needs root, and an unreadable card must not pass for an out-of-date one.
      if [ "$(id -u)" != 0 ]; then
        echo "ERROR: opi4pro-flash-uboot reads and writes the card's raw sectors, run it as root: sudo opi4pro-flash-uboot''${1:+ $1}" >&2
        exit 1
      fi

      ON_CARD="$(mktemp)"
      trap 'rm -f "$ON_CARD"' EXIT

      # Find the disk that holds our FAT firmware partition. This is the card we booted from, whatever it is called
      # (/dev/mmcblk1 on this board, but do not hardcode it).
      FWPART="$(readlink -f /dev/disk/by-label/FIRMWARE)"
      DISK="/dev/$(lsblk -no pkname "$FWPART")"
      echo "opi4pro: firmware partition $FWPART -> disk $DISK"

      [ -b "$DISK" ] || { echo "ERROR: $DISK is not a block device" >&2; exit 1; }
      [ -f "$BOOT0" ] && [ -f "$PKG" ] || { echo "ERROR: bootloader artifacts missing from the store" >&2; exit 1; }

      # Returns 0 if the on-card bytes differ from the file (i.e. a write is needed). A read that fails exits instead of
      # counting as a difference, so a card that cannot be read is never reported out of date or written blind.
      differs() {
        local file="$1" off_kib="$2" size count
        size="$(stat -c %s "$file")"
        count=$(( (size + 1023) / 1024 ))
        if ! dd if="$DISK" of="$ON_CARD" bs=1k skip="$off_kib" count="$count" status=none; then
          echo "ERROR: cannot read $DISK at ''${off_kib}KiB" >&2
          exit 1
        fi
        ! cmp -s -n "$size" "$ON_CARD" "$file"
      }

      write_region() {
        local file="$1" off_kib="$2" name="$3"
        if ! differs "$file" "$off_kib"; then
          echo "opi4pro: $name already up to date at ''${off_kib}KiB — skipping"
          return 0
        fi
        if [ "$CHECK_ONLY" = 1 ]; then
          echo "opi4pro: $name at ''${off_kib}KiB is OUT OF DATE"
          return 10
        fi
        echo "opi4pro: writing $name ($(stat -c %s "$file") bytes) to $DISK at ''${off_kib}KiB"
        # conv=notrunc is essential: without it dd would truncate the whole card.
        dd if="$file" of="$DISK" bs=1k seek="$off_kib" conv=notrunc,fsync status=none
        # Read the region back and compare, so we never leave a half-written bootloader behind unnoticed.
        if differs "$file" "$off_kib"; then
          echo "ERROR: verification FAILED for $name — the card may be unbootable. See docs/opi4pro/DISASTER-RECOVERY.md" >&2
          exit 1
        fi
        echo "opi4pro: $name written and verified"
      }

      rc=0
      write_region "$BOOT0" "$BOOT0_OFF_KIB" "boot0_sdcard.fex" || rc=$?
      write_region "$PKG"   "$PKG_OFF_KIB"   "boot_package.fex" || rc=$?

      if [ "$CHECK_ONLY" = 1 ]; then
        [ "$rc" = 0 ] && echo "opi4pro: bootloader on card is up to date"
        exit "$rc"
      fi

      sync
      echo "opi4pro: done — reboot to run the new bootloader"
    '';
  };
in
{
  imports = [
    "${modulesPath}/profiles/base.nix"
    # NOTE: sd-image.nix is deliberately NOT imported here - see the header comment. The installer image imports it; the final
    # system uses disko for its NVMe root instead.
  ];

  hardware = {
    wirelessRegulatoryDatabase = true;
    deviceTree = {
      enable = true;
      name = "allwinner/sun60i-a733-orangepi-4-pro.dtb";
    };
    enableRedistributableFirmware = true;
  };

  boot = {
    kernelPackages = bootchainPkgs.linuxPackagesFor orangepiVendorKernel;

    # Nothing on this board is on ZFS (root and the array are ext4, see config-physical-opi4pro.nix and the NAS disko layout),
    # but the base profile still pulls the out-of-tree module in. Against this vendor tree that means compiling zfs-kernel for
    # an aarch64 kernel nixpkgs has no binary for, and it recompiles on every toolchain bump - hours under emulation, for a
    # module that is never loaded.
    supportedFilesystems.zfs = lib.mkForce false;

    kernelParams = [
      # NOTE ON CONSOLE ORDER: the LAST console= wins and becomes /dev/console, where userspace (systemd's [ OK ] lines, getty)
      # writes. Kernel messages go to ALL consoles regardless. ttyS0 is last here, so SERIAL is primary; HDMI still shows kernel
      # output, and systemd is additionally mirrored to serial via systemd.extraConfig below (redundant but harmless).
      "console=tty0"
      "console=ttyS0,115200n8"
      # earlyprintk (not earlycon) is what Armbian uses with this exact vendor kernel; it produces output from the very first
      # kernel instructions, before the real serial driver is up.
      "earlyprintk=sunxi-uart,0x02500000"
      "panic=10"
      # The vendor kernel's clock driver disables "unused" clocks that some of its own drivers still depend on.
      "clk_ignore_unused"
    ];
    initrd = {
      # gzip is what every initrd this board has booted used, back when U-Boot needed it wrapped and tagged as a uInitrd. The
      # menu hands U-Boot the raw file now, so only the kernel reads the compression, but nobody has checked which other
      # decompressors the vendor config builds in.
      compressor = "gzip";
      # The vendor kernel is monolithic for the drivers we need at stage 1; forcing an empty module list avoids the initrd trying
      # to load modules that do not exist in this tree.
      kernelModules = lib.mkForce [ ];
      availableKernelModules = lib.mkForce [
        "mmc_block"
        "ext4"
        "ext2"
        "vfat"
        "nls_cp437"
        "nls_iso8859-1"
        "uas"
        "usb_storage"
        "nvme"
        "fuse"
      ];
    };
    consoleLogLevel = 7; # verbose kernel output on the serial console; this board has no other diagnostic channel

    loader = {
      # The menu IS generic-extlinux-compatible's builder, but run by the hook below: the module would install it to /boot on
      # the NVMe, which U-Boot cannot read here, and its conf would be booted without the memory map boot.scr sets.
      generic-extlinux-compatible.enable = lib.mkForce false;
      grub.enable = false;

      # Makes `nixos-rebuild switch` rewrite the boot menu on the FAT partition.
      external = {
        enable = true;
        installHook = "${installOpi4ProBootloader}/bin/install-opi4pro-bootloader";
      };
    };
    zfs.forceImportRoot = false;
  };

  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";

  # The ONLY thing mounted from the SD card on the installed system. The install hook rewrites the boot menu here on
  # every `nixos-rebuild switch` (and during `nixos-install`, which runs the hook inside the chroot). nofail keeps a missing or
  # damaged FAT partition from blocking multi-user boot (you would still get a shell to fix it from).
  fileSystems."/boot/firmware" = {
    device = "/dev/disk/by-label/FIRMWARE";
    fsType = "vfat";
    options = lib.mkForce [
      # mkForce because sd-image.nix sets "noauto" in the installer evaluation (which imports this module alongside sd-image);
      # harmless in the final system, where nothing else defines this mount.
      "nofail"
      "auto"
      "umask=0077"
    ];
  };

  system.build = {
    # Exposes the bootloader on its own so it can be built and flashed without regenerating the whole SD image:
    #   nix build .#nixosConfigurations.opi4pro.config.system.build.opi4proUboot --print-build-logs
    #   sudo dd if=result/boot_package.fex of=/dev/sdX bs=1k seek=16400 conv=notrunc,fsync
    opi4proUboot = ubootOrangePi4Pro;
    opi4proFlashUboot = flashUboot;
    # The card's files and the tools that write them, built for the board. The installer image populates its own FAT
    # partition with these; the card images build their own instance for the PC.
    opi4proBootFiles = bootFiles;
    # Exposed so tests/opi4pro-kernel-config.nix can pull it into `make checks`. It reads only the kernel's $out, which the
    # system closure carries, so once the system is in the cache it costs a substitution, not a kernel build.
    opi4proKernelConfigAssertions = kernelConfigAssertions;
  };

  environment.systemPackages = [ flashUboot ];
}
