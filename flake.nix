{
  description = "NixOS configuration";
  inputs = {
    # modules/serverbase/home-manager is a submodule, and without this a git fetch of this flake leaves it empty
    self.submodules = true;
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";
    # Toolchain for the vendor kernels that no cache has: the opi4pro boot chain (kernel, U-Boot, their cross compilers) and
    # pi4's linux-rpi - see the headers of modules/config-physical-opi4pro-common.nix and modules/config-physical-pi4.nix.
    # Deliberately a REV, not a branch: `nix flake update` must not move it. Bump this at a nixpkgs release change, or when
    # touching the kernel config/patches - i.e. when a rebuild is happening anyway, and knowing that bumping it costs one full
    # rebuild of both kernels. There is no security argument for bumping it on its own: nothing here links against the pinned
    # userland, and the kernel sources themselves come from nixos-hardware and the vendor repos, which are not pinned to it.
    nixpkgs-bootchain.url = "github:nixos/nixpkgs/cfd8813015976902996ca473cf3f58e55dd3c2f9"; # nixos-26.11-small, 2026-12-15
    # No home-manager input: the servers use the one home-manager-config pins, see modules/serverbase/home/hm-inputs.nix
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-utils.url = "github:numtide/flake-utils";
    # The dev shell and the git hooks, through its flakes integration; mkDevShells in modules/lib.nix uses it, and so
    # does the superproject, through this flake's `inputs`.
    devenv = {
      url = "github:cachix/devenv";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko/latest";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Secure Boot: signed UKIs instead of systemd-boot's kernel+initrd pair, so the firmware verifies what it
    # loads. Only gmktec1 has Secure Boot at all - the ARM machines have no firmware support - so this input is
    # dead weight for every other machine and is pinned to a REV rather than a branch to keep it that way: a
    # `nix flake update` that moved it would rebuild a boot chain nothing asked to change. Same revision the
    # desktop runs, which is where this module was ported from.
    lanzaboote = {
      url = "github:nix-community/lanzaboote/001e560fffc8f0235e9db20ebeb4ccde0ade1caf";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      flake-utils,
      ...
    }:
    let
      lib = nixpkgs.lib;
      machines = [
        {
          name = "pi4";
          defaultArch = "aarch64";
          hardwareModule = self.nixosModules.hardware.pi4 { };
          modules = [ ./configuration.nix ];
          supportsIso = false;
          supportsImg = true;
        }
        {
          name = "gmktec1";
          defaultArch = "x86_64";
          hardwareModule = self.nixosModules.hardware.gmktec { };
          modules = [ ./configuration.nix ];
          supportsIso = true;
          supportsImg = false;
          vmMemorySize = 16;
          vmDiskSize = 48;
          useEFIBoot = true;
        }
        {
          name = "opi4pro";
          defaultArch = "aarch64";
          hardwareModule = self.nixosModules.hardware.opi4pro { };
          modules = [ ./configuration.nix ];
          supportsIso = false;
          supportsImg = true;
          extraDisks = [
            100
            100
            100
          ];
          # The _img packages for this machine are UNATTENDED INSTALLER images, not full-system images: the SD card boots an
          # installer that wipes /dev/nvme0n1 with disko and installs this machine system onto it, pulling the pre-built
          # closure from the attic cache. The SD card then stays in the board permanently, holding only the boot chain (the
          # SoC boot ROM cannot boot from NVMe). See modules/setup-opi4pro.nix.
          imgIsInstaller = true;
        }
      ];
      nixosConfigurations = self.nixosModules.lib.mkNixosConfigurations machines;
    in
    {
      inherit nixosConfigurations;
      nixosModules = import ./modules/default.nix {
        inherit inputs lib;
        modules = self.nixosConfigurations;
      };
    }
    // flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };
      in
      {
        formatter = pkgs.nixfmt-tree;
        checks = self.nixosModules.lib.mkChecks {
          inherit pkgs machines nixosConfigurations;
          tests = import ./tests;
        };
        packages = {
          list_machines = self.nixosModules.lib.list_machines { inherit pkgs machines; };
        }
        // self.nixosModules.lib.machine_details { inherit pkgs machines; }
        // self.nixosModules.lib.mkInstallerPackages {
          inherit nixosConfigurations machines;
        };
        devShells = self.nixosModules.lib.mkDevShells {
          inherit pkgs system;
          root = "/home/giggio/p/nix/servers/nixos_serverbase";
        };
      }
    );
}
