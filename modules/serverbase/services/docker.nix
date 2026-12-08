{
  pkgs,
  lib,
  config,
  ...
}:

{
  options = {
    setup.docker = with lib; {
      mainDaemon.enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether to run the stock docker daemon (docker.service and docker.socket on /run/docker.sock). Off, the
          docker module stays enabled, since the extra daemons are built from it: its package, daemon.settings and
          extraOptions, the `docker` group their sockets default to, and the forwarding sysctls and kernel modules their
          bridges need. Only the default daemon's units go.
        '';
      };
      extra-daemons = mkOption {
        type = types.attrsOf (
          types.submodule (
            { name, ... }:
            {
              options = {
                kata-runtime = {
                  enable = mkEnableOption "Use kata runtime in this daemon";
                  memory = mkOption {
                    type = types.int;
                    default = 4096;
                    description = "Memory available to the VM in MiB";
                  };
                  cpus = mkOption {
                    type = types.int;
                    default = -1;
                    description = "Number of cpus available to the VM (<0 == number of hosts CPU)";
                  };
                };
                name = mkOption {
                  type = types.str;
                  readOnly = true;
                };
                socket = {
                  user = mkOption {
                    type = types.str;
                    default = "root";
                  };
                  group = mkOption {
                    type = types.str;
                    default = "docker";
                  };
                };
                network = {
                  disableICC = {
                    enable = mkEnableOption "Disable inter container communication in this daemon";
                    portExceptions = mkOption {
                      type = types.listOf types.int;
                      description = "Ports to allow";
                      default = [ ];
                      example = literalExpression "[ 1234 5678 ]";
                    };
                  };
                  subnetOctet = mkOption {
                    type = types.ints.between 32 254;
                    example = 41;
                    description = ''
                      Second octet N of this daemon's bridge network 172.N.0.0/16; the
                      bridge gets 172.N.0.1 as its gateway. Must be unique across all
                      daemons (enforced by assertion) and must stay stable: dockerd
                      persists the subnet it first derived from the bridge, so changing
                      this value forces a libnetwork store reset for the daemon (done
                      automatically at start), which drops that daemon's docker networks.
                      Values 16..31 are disallowed as they fall inside 172.16.0.0/12,
                      which the firewall treats as LAN.
                    '';
                  };
                  interfaceName = mkOption {
                    type = types.str;
                    readOnly = true;
                  };
                };
                configuration = mkOption {
                  type = types.attrs;
                  default = { };
                  example = literalExpression "{ tls = true; }";
                  description = "Extra configuration for the daemon. See the dockerd documentation at https://docs.docker.com/reference/cli/dockerd/.";
                };
              };
              config = {
                inherit name;
                network.interfaceName =
                  let
                    largerName = "container-${name}";
                    smallerName = builtins.substring 0 15 "ctn-${name}";
                  in
                  if (builtins.stringLength largerName) < 16 then largerName else smallerName;
              };
            }
          )
        );
        default = { };
        description = "Extra docker daemons to run.";
      };
    };
  };

  config =
    let
      cfg = config.virtualisation.docker;
      settingsFormatToml = pkgs.formats.toml { };
      settingsFormatJson = pkgs.formats.json { };
      daemons = lib.attrsets.attrValues config.setup.docker.extra-daemons;
      kataDaemons = builtins.filter (daemon: daemon.kata-runtime.enable) daemons;
      isolated = builtins.filter (daemon: daemon.network.disableICC.enable) daemons;
      # With virtio-fs, kata backs the whole guest RAM with a deleted file in /dev/shm. A 4G guest in gmktec1's /dev/shm,
      # 3.8G when that box had 8G of RAM, filled it as the guest touched its memory, and every Postgres query that needed
      # dynamic shared memory failed until the job ended. This tmpfs is the kata containerds' /dev/shm instead (their
      # BindPaths below), and is sized so every kata guest fits whole at once: it only caps, the memory is spent as the
      # guests touch it. Kata 3.32 removed `file_mem_backend`, which used to point kata at it, and hardcodes /dev/shm.
      kataMemoryDir = "/run/kata-memory";
      kataMemorySize = lib.lists.foldl' (sum: daemon: sum + daemon.kata-runtime.memory) 0 kataDaemons;
    in
    {
      # Stays on even where no stock daemon runs (setup.docker.mainDaemon.enable = false): the extra daemons below are made of
      # this module - its package, daemon.settings and extraOptions, the `docker` group their sockets default to, the
      # forwarding sysctls and kernel modules their bridges need. Turning it off takes all of that away from them; to
      # stop only the default daemon, turn mainDaemon off instead, which removes docker.service and docker.socket.
      virtualisation.docker.enable = lib.mkDefault true;
      # A mount unit rather than `fileSystems`, which the test VMs replace wholesale. The kata containerds require it.
      systemd.mounts = lib.lists.optional (kataDaemons != [ ]) {
        what = "tmpfs";
        where = kataMemoryDir;
        type = "tmpfs";
        options = "size=${toString kataMemorySize}M,mode=0700,nosuid,nodev";
      };
      assertions = [
        {
          assertion =
            let
              octets = builtins.map (daemon: daemon.network.subnetOctet) daemons;
            in
            (builtins.length (lib.lists.unique octets)) == (builtins.length octets);
          message = "setup.docker.extra-daemons: each daemon's network.subnetOctet must be unique, otherwise the dockerd bridges would share a subnet and collide.";
        }
        {
          assertion = config.setup.docker.mainDaemon.enable || !(cfg.enable && cfg.autoPrune.enable);
          message = "setup.docker.mainDaemon.enable is off but virtualisation.docker.autoPrune is on: docker-prune prunes only the default daemon, which is not there to answer.";
        }
      ];
      environment.etc = lib.foldr (a: b: a // b) { } (
        builtins.map (
          daemon:
          let
            suffix = "-${daemon.name}";
            # kata ships a complete configuration.toml and only a few values in it are ours, so patch the shipped file
            # rather than regenerate one from a parsed copy: its comments survive, and a kata upgrade's new defaults
            # arrive on their own instead of being flattened into whatever fromTOML/generate round-tripped.
            #
            # A derivation, and NOT `builtins.readFile "${pkgs.kata-runtime}/..."`. That path is a build output, so
            # reading it during evaluation is import from derivation, and every machine with a kata daemon would then
            # need kata-runtime - and the multi-gigabyte qemu closure it carries - substituted before it could be
            # EVALUATED at all. Reading it as this derivation builds needs it exactly when it is needed anyway:
            # kata-runtime is already a runtime dependency through `runtimeType` below.
            #
            # The count is checked rather than assumed because the sed expressions are anchored to a bare line and the
            # shipped file happens to have exactly one `[hypervisor.qemu]` section. A kata release that adds a second
            # hypervisor section would otherwise silently patch whichever came first.
            configuration = pkgs.runCommand "kata-configuration${suffix}.toml" { } ''
              install -m 644 ${pkgs.kata-runtime}/share/defaults/kata-containers/configuration.toml configuration.toml
              patch_key() {
                found=$(grep -c "^$1 = " configuration.toml || true)
                if [ "$found" != 1 ]; then
                  echo "kata's configuration.toml has $found lines setting '$1', expected exactly 1" >&2
                  exit 1
                fi
                sed -i "s|^$1 = .*|$1 = $2|" configuration.toml
              }
              patch_key default_vcpus ${toString daemon.kata-runtime.cpus}
              patch_key default_memory ${toString daemon.kata-runtime.memory}
              # The shipped list lets a container's annotations set virtio_fs_extra_args, the arguments of the virtiofsd
              # that runs as root on the host, and kernel_params. Nothing here needs either, and a container is whoever
              # wrote the job.
              patch_key enable_annotations '[]'
              # The shipped io_uring fails on every host here, which refuses io_uring_setup (serverbase's sysctls).
              # Containers get no block devices (disable_block_device_use), so this only matters if that changes.
              patch_key block_device_aio '"threads"'
              mv configuration.toml $out
            '';
          in
          lib.attrsets.optionalAttrs daemon.kata-runtime.enable {
            "docker-kata${suffix}/configuration.toml".source = configuration;
          }
        ) daemons
      );
      # Said only when the daemon is off: `docker.enable = true` would define a unit of its own where virtualisation.docker is off.
      systemd.services =
        lib.optionalAttrs (!config.setup.docker.mainDaemon.enable) {
          docker.enable = false;
        }
        // lib.foldr (a: b: a // b) { } (
          builtins.map (
            daemon:
            let
              suffix = "-${daemon.name}";
              dockerService = "docker${suffix}";
              containerdService = "containerd${suffix}";
              containerdSocket = "${exec-root}/containerd/containerd.sock";
              data-root = "/var/lib/${dockerService}";
              exec-root = "/var/run/${dockerService}";
              daemonSettingsFile = settingsFormatJson.generate "daemon${suffix}.json" (
                cfg.daemon.settings
                // {
                  # see: https://docs.docker.com/reference/cli/dockerd/#run-multiple-daemons
                  inherit data-root exec-root;
                  bridge = daemon.network.interfaceName;
                  pidfile = "${exec-root}.pid";
                  containerd = containerdSocket;
                  iptables = false;
                  ip6tables = false;
                  ip-masq = false;
                  default-runtime = if daemon.kata-runtime.enable then "kata" else "runc";
                  features.time-namespaces = false; # todo: remove when kata-runtime releases this (greater than 3.31.0): https://github.com/kata-containers/kata-containers/issues/13080#issuecomment-4501602114
                  runtimes = lib.attrsets.optionalAttrs daemon.kata-runtime.enable {
                    kata = {
                      runtimeType = "${pkgs.kata-runtime}/bin/containerd-shim-kata-v2";
                      options.ConfigPath = "/etc/docker-kata${suffix}/configuration.toml";
                    };
                  };
                }
                // daemon.configuration
              );
              subnet = "172.${toString daemon.network.subnetOctet}.0.0/16";
              # dockerd derives (and then persists) the default bridge subnet from the
              # bridge interface's IP. If the configured subnet changes, the persisted
              # value would keep winning across restarts and reboots, so wipe the
              # libnetwork store when it no longer matches and let dockerd re-derive it.
              resetLibnetworkStore = pkgs.writeShellApplication {
                name = "docker${suffix}-reset-libnetwork-store";
                runtimeInputs = [ pkgs.coreutils ];
                text = ''
                  stamp="${data-root}/.nixos-bridge-subnet"
                  want="${subnet}"
                  db="${data-root}/network/files/local-kv.db"
                  if [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$want" ]; then
                    echo "docker${suffix}: bridge subnet is now $want; resetting libnetwork store so dockerd re-derives it" >&2
                    rm -f "$db"
                    mkdir -p "$(dirname "$stamp")"
                    printf '%s' "$want" > "$stamp"
                  fi
                '';
              };
            in
            {
              "${dockerService}" = {
                # this is an adaptation of the original docker servide at https://github.com/NixOS/nixpkgs/blob/1267bb4/nixos/modules/virtualisation/docker.nix#L265
                wantedBy = [ "multi-user.target" ];
                after = [
                  "network.target"
                  "${dockerService}.socket"
                  "${containerdService}.service"
                ];
                requires = [
                  "${dockerService}.socket"
                  "${containerdService}.service"
                ];
                serviceConfig = {
                  Type = "notify";
                  ExecStartPre = [ (lib.getExe resetLibnetworkStore) ];
                  ExecStart = [
                    "${cfg.package}/bin/dockerd --config-file=${daemonSettingsFile} ${cfg.extraOptions}"
                  ];
                  ExecReload = [ "${pkgs.procps}/bin/kill -s HUP $MAINPID" ];
                };
                environment = config.networking.proxy.envVars;
                path = [ pkgs.kmod ];
              };

              "${containerdService}" = {
                # this is an adaptation of the containerd service https://github.com/NixOS/nixpkgs/blob/1267bb4/nixos/modules/virtualisation/containerd.nix
                # The default docker daemon starts its own containerd, extra daemons need to create their own containerd service
                description = "containerd - container runtime (${daemon.name})";
                wantedBy = [ "multi-user.target" ];
                after = [
                  "network.target"
                  "local-fs.target"
                  "dbus.service"
                ];
                path = with pkgs; [
                  containerd
                  runc
                  iptables
                ];
                unitConfig = {
                  StartLimitBurst = "16";
                  StartLimitIntervalSec = "120s";
                }
                // lib.attrsets.optionalAttrs daemon.kata-runtime.enable {
                  # The kata shims it starts put their guests' memory there.
                  RequiresMountsFor = kataMemoryDir;
                };
                serviceConfig =
                  let
                    configFile = settingsFormatToml.generate "containerd.toml" {
                      disabled_plugins = [ "io.containerd.grpc.v1.cri" ];
                      imports = [ ];
                      oom_score = 0;
                      required_plugins = [ ];
                      root = "${data-root}/containerd/daemon";
                      state = "${exec-root}/containerd/daemon";
                      temp = "";
                      version = 2;
                      cgroup = {
                        path = "";
                      };
                      debug = {
                        address = "${exec-root}/containerd/containerd-debug.sock";
                        format = "text";
                        gid = 0;
                        level = "";
                        uid = 0;
                      };
                      grpc = {
                        address = containerdSocket;
                        gid = 0;
                        max_recv_message_size = 16777216;
                        max_send_message_size = 16777216;
                      };
                    };
                  in
                  {
                    ExecStart = "${pkgs.containerd}/bin/containerd --config ${configFile}";
                    Delegate = "yes";
                    KillMode = "process";
                    Type = "notify";
                    Restart = "always";
                    RestartSec = "10";
                    LimitNPROC = "infinity";
                    LimitCORE = "infinity";
                    TasksMax = "infinity";
                    OOMScoreAdjust = "-999";
                    StateDirectory = "containerd";
                    RuntimeDirectory = "containerd";
                    RuntimeDirectoryPreserve = "yes";
                  }
                  // lib.attrsets.optionalAttrs daemon.kata-runtime.enable {
                    # The shims, qemu and virtiofsd it starts live in this mount namespace, so this is the /dev/shm kata
                    # puts the guests' memory in (kataMemoryDir above).
                    BindPaths = [ "${kataMemoryDir}:/dev/shm" ];
                  };
              };

            }
          ) daemons
        );

      # Said only when the daemon is off: `docker.enable = true` would define a unit of its own where virtualisation.docker is off.
      systemd.sockets =
        lib.optionalAttrs (!config.setup.docker.mainDaemon.enable) {
          docker.enable = false;
        }
        // lib.foldr (a: b: a // b) { } (
          builtins.map (
            daemon:
            let
              suffix = "-${daemon.name}";
              dockerSocket = "docker${suffix}";
              containerdSocket = "containerd${suffix}";
              exec-root = "/var/run/${dockerSocket}";
            in
            {
              "${dockerSocket}" = {
                description = "Docker Socket for the API (${suffix})";
                wantedBy = [ "sockets.target" ];
                socketConfig = {
                  ListenStream = [ "/run/${dockerSocket}.sock" ];
                  SocketMode = "0660";
                  SocketUser = daemon.socket.user;
                  SocketGroup = daemon.socket.group;
                };
              };
              "${containerdSocket}" = {
                description = "Containerd Socket for the Docker (${suffix})";
                wantedBy = [ "sockets.target" ];
                socketConfig = {
                  ListenStream = [ "${exec-root}/containerd/containerd.sock" ];
                  SocketMode = "0660";
                  SocketUser = "root";
                  SocketGroup = "root";
                };
              };
            }
          ) daemons
        );

      # New interface and bridge are required, with NAT, so network works as expected
      systemd.network.networks = lib.foldr (a: b: a // b) { } (
        builtins.map (daemon: {
          "40-${daemon.network.interfaceName}" = {
            networkConfig.ConfigureWithoutCarrier = "yes";
            linkConfig.RequiredForOnline = "no";
          };
        }) daemons
      );

      networking = {
        bridges = lib.foldr (a: b: a // b) { } (
          builtins.map (daemon: {
            "${daemon.network.interfaceName}" = {
              interfaces = [ ];
            };
          }) daemons
        );
        interfaces = lib.foldr (a: b: a // b) { } (
          builtins.map (daemon: {
            "${daemon.network.interfaceName}" = {
              ipv4.addresses = [
                {
                  address = "172.${toString daemon.network.subnetOctet}.0.1";
                  prefixLength = 16;
                }
              ];
              useDHCP = false;
            };
          }) daemons
        );
        nat = {
          enable = true;
          externalInterface = "eth0";
          internalInterfaces = builtins.map (daemon: daemon.network.interfaceName) daemons;
        };
        # A daemon with ICC off: its containers reach the host only on the port exceptions, through the firewall's own
        # input chain, and never each other. The daemons run with `iptables = false`, so these rules are the only ones on
        # their bridges. Traffic between two ports of one bridge reaches the forward hook through br_netfilter, which
        # dockerd loads.
        firewall.extraInputRules = lib.concatMapStrings (
          daemon:
          lib.optionalString (daemon.network.disableICC.portExceptions != [ ]) ''
            iifname "${daemon.network.interfaceName}" tcp dport { ${
              lib.concatMapStringsSep ", " toString daemon.network.disableICC.portExceptions
            } } accept comment "port exceptions of docker daemon ${daemon.name}"
          ''
        ) isolated;
        nftables.tables.docker-icc = lib.mkIf (isolated != [ ]) {
          family = "inet";
          content = ''
            chain forward {
              type filter hook forward priority filter; policy accept;
              ${lib.concatMapStrings (daemon: ''
                iifname "${daemon.network.interfaceName}" oifname "${daemon.network.interfaceName}" drop comment "no inter-container traffic on docker daemon ${daemon.name}"
              '') isolated}
            }
          '';
        };
      };
    };
}
