# refind — declarative rEFInd bootloader module for NixOS.
{
  self,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.boot.refind;
  efi = config.boot.loader.efi;
  systemdBootLimit = config.boot.loader.systemd-boot.configurationLimit;

  sbctlConfigFile = (pkgs.formats.yaml { }).generate "refind-sbctl.conf" {
    keydir = "${cfg.secureBoot.pkiBundle}/keys";
    guid = "${cfg.secureBoot.pkiBundle}/GUID";
  };

  refindInstallConfig = pkgs.writeText "refind-install.json" (
    builtins.toJSON {
      nixPath = config.nix.package;
      efiBootMgrPath = pkgs.efibootmgr;
      refindPath = cfg.package;
      efiMountPoint = efi.efiSysMountPoint;
      inherit (efi) canTouchEfiVariables;
      efiRemovable = cfg.efiInstallAsRemovable;
      inherit (cfg) manageNvram;
      inherit (cfg) generateNixosEntries;
      inherit (cfg) shareSystemdBootKernels;
      inherit (builtins) storeDir;
      sign =
        if cfg.secureBoot.enable then
          {
            sbctlPath = cfg.secureBoot.sbctlPackage;
            configFile = sbctlConfigFile;
            inherit (cfg.secureBoot) pkiBundle;
          }
        else
          null;
      maxGenerations = if cfg.maxGenerations == null then 0 else cfg.maxGenerations;
      hostArchitecture = pkgs.stdenv.hostPlatform.parsed.cpu;
      inherit (cfg) timeout;
      inherit (cfg) extraConfig;
      extraEntries = map (e: {
        inherit (e)
          name
          loader
          initrd
          options
          volume
          ostype
          graphics
          disabled
          ;
        icon = if e.icon != null then "${e.icon}" else null;
        subEntries = map (s: {
          inherit (s)
            name
            loader
            initrd
            options
            volume
            graphics
            disabled
            ;
        }) e.subEntries;
      }) cfg.extraEntries;
      inherit (cfg) additionalFiles;
      inherit (cfg) defaultSelection;
      inherit (cfg) hideUI;
      inherit (cfg) showTools;
      inherit (cfg) bannerScale;
      inherit (cfg) textOnly;
      theme = if cfg.theme != null then toString cfg.theme else null;
      inherit (cfg) resolution;
      inherit (cfg) scanfor;
      inherit (cfg) fileSystemDrivers;
      inherit (cfg) dontScanDirs;
      inherit (cfg) extraDontScanDirs;
      inherit (cfg) useGraphicsFor;
      inherit (cfg) enableMouse;
      inherit (cfg) enableTouch;
      inherit (cfg) graceful;
    }
  );

  refindInstaller = pkgs.replaceVarsWith {
    src = ./installer/refind-install.py;
    isExecutable = true;
    replacements = {
      python3 = pkgs.python3.withPackages (ps: [ ps.psutil ]);
      configPath = refindInstallConfig;
    };
  };
in
{
  disabledModules = [ "system/boot/loader/refind/refind.nix" ];

  options.boot.refind = {
    enable = lib.mkEnableOption "rEFInd boot manager";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./refind/package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./refind/package.nix { }";
      description = ''
        The rEFInd package to install.

        The default is the rEFInd this flake carries, built from the
        system's own nixpkgs, so it needs neither the overlay nor a
        `refind` attribute in nixpkgs.
      '';
    };

    timeout = lib.mkOption {
      type = lib.types.int;
      default = if config.boot.loader.timeout != null then config.boot.loader.timeout else 10;
      defaultText = lib.literalExpression "config.boot.loader.timeout, or 10 when that is null";
      description = ''
        Seconds the rEFInd menu waits before booting its default entry.

        Follows the system-wide `boot.loader.timeout` unless set here, so a
        chainloaded second menu can carry its own timeout.
      '';
    };

    maxGenerations = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 50;
      description = "Maximum generations in boot menu. null = unlimited. Ignored when generateNixosEntries is false.";
    };

    generateNixosEntries = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Generate a menuentry per NixOS generation, copying each kernel and
        initrd to the ESP.

        Set false for UKI-native setups (lanzaboote, systemd-ukify): the
        signed unified kernel images already on the ESP are found by
        rEFInd's own directory scan, so copied kernels would be redundant
        and — under Secure Boot — unsigned and unbootable. rEFInd then
        installs only its binary, config and theme; existing copied kernels
        are removed on the next install.
      '';
    };

    shareSystemdBootKernels = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Point the generated menu entries at the kernels systemd-boot already
        copied to `/EFI/nixos`, instead of keeping a second copy of every
        kernel and initrd under rEFInd's own directory.

        Halves ESP use when both boot loaders are installed. Requires
        `allowCoexistWithSystemdBoot`, because rEFInd's installer runs after
        systemd-boot's and reads what it wrote. The install fails if a path
        does not resolve, so a change to the naming scheme upstream surfaces
        at `nixos-rebuild switch` rather than at boot.

        Generations with `boot.initrd.secrets` still get their own initrd
        copy, since that file is modified after it is written.
      '';
    };

    manageNvram = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Let the installer create, replace and reorder rEFInd's NVRAM boot
        entry (requires boot.loader.efi.canTouchEfiVariables).

        Set false to own the boot entry yourself — for instance while
        migrating rEFInd between ESPs, where the existing entry is the
        rollback path and must survive the switch.
      '';
    };

    secureBoot = {
      enable = lib.mkEnableOption "signing the installed rEFInd binary with sbctl";

      sbctlPackage = lib.mkPackageOption pkgs "sbctl" { };

      pkiBundle = lib.mkOption {
        type = lib.types.strMatching "/.+";
        default = "/var/lib/sbctl";
        description = ''
          Absolute path to the sbctl PKI bundle holding keys/ and GUID.

          A string, never a Nix path: a path literal would copy the private
          Secure Boot keys into the world-readable Nix store.
        '';
      };
    };

    defaultSelection = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
      default = null;
      description = "The entry rEFInd starts when nobody picks one: a part of its title, or several separated by commas. null = the NixOS generation that was installed last, or after a rollback the one rolled back to. `+` = whatever was started last, which is what rEFInd does on its own and what it does here when `generateNixosEntries` is off. For a default that changes with the time of day write rEFInd's own `default_selection` lines in `extraConfig`.";
    };

    efiInstallAsRemovable = lib.mkEnableOption null // {
      default = !efi.canTouchEfiVariables;
      defaultText = lib.literalExpression "!config.boot.loader.efi.canTouchEfiVariables";
      description = "Install to the firmware fallback path: `EFI/BOOT/BOOTX64.EFI` on x86_64, `EFI/BOOT/BOOTAA64.EFI` on aarch64. Required when NVRAM writes fail. With `allowCoexistWithSystemdBoot`, systemd-boot is made graceful (mkDefault), because bootctl reports rEFInd at that path as another boot loader and a non-graceful update aborts on every systemd-boot version change.";
    };

    theme = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to rEFInd theme directory in the Nix store.";
      example = lib.literalExpression ''"''${pkgs.refind-theme-minimal}"'';
    };

    resolution = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
      default = null;
      description = "Screen resolution (e.g. \"1920x1080\" or \"max\").";
      example = "1920x1080";
    };

    hideUI = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "banner"
          "label"
          "singleuser"
          "safemode"
          "hwtest"
          "arrows"
          "hints"
          "editor"
          "badges"
          "all"
        ]
      );
      default = [ ];
      description = "UI elements to hide.";
    };

    showTools = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "shell"
          "gptsync"
          "apple_recovery"
          "windows_recovery"
          "mok_tool"
          "fwupdate"
          "memtest"
          "about"
          "exit"
          "shutdown"
          "reboot"
          "firmware"
          "hidden_tags"
          "netboot"
          "bootorder"
          "csr_rotate"
          "install"
        ]
      );
      default = [
        "shutdown"
        "reboot"
        "firmware"
      ];
      description = "Tool entries in the second row. Order controls display order.";
    };

    bannerScale = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.enum [
          "noscale"
          "fillscreen"
        ]
      );
      default = null;
      description = "Banner scaling mode. null = theme or rEFInd default.";
    };

    textOnly = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Text-only mode. Disables all theming.";
    };

    scanfor = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "internal"
          "external"
          "optical"
          "manual"
          "hdbios"
          "biosexternal"
          "cd"
          "firmware"
        ]
      );
      default = [ ];
      description = "Boot entry types to scan for. Empty = rEFInd default.";
    };

    fileSystemDrivers = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.listOf (
          lib.types.enum [
            "btrfs"
            "ext2"
            "ext4"
            "hfs"
            "iso9660"
            "ntfs"
            "reiserfs"
          ]
        )
      );
      default = null;
      example = [ "ext4" ];
      description = ''
        File systems rEFInd can read besides the ESP's own. The firmware reads
        FAT alone, so another Linux whose kernel lies on ext4 or btrfs shows
        up in the menu only with the driver for it.

        `null` leaves the drivers folder on the ESP as it is. A list makes the
        folder hold these drivers and no other.
      '';
    };

    dontScanDirs = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[^\n\r,]+");
      default = [
        "EFI/nixos"
      ]
      ++ lib.optional cfg.generateNixosEntries (
        if cfg.efiInstallAsRemovable then "efi/boot/kernels" else "efi/refind/kernels"
      );
      defaultText = lib.literalExpression ''[ "EFI/nixos" ] ++ lib.optional generateNixosEntries (if efiInstallAsRemovable then "efi/boot/kernels" else "efi/refind/kernels")'';
      description = "Directories to exclude from boot entry scanning.";
    };

    extraDontScanDirs = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[^\n\r,]+");
      default = [ ];
      example = [ "EFI/systemd" ];
      description = ''
        Directories appended to `dontScanDirs`, keeping its computed default.

        Use this to hide a loader you already reach through `extraEntries`;
        rEFInd otherwise finds it by scanning and lists it a second time.
      '';
    };

    useGraphicsFor = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "linux"
          "windows"
          "osx"
        ]
      );
      default = [ ];
      description = "OS types to boot in graphics mode. Empty = rEFInd default.";
    };

    enableMouse = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable mouse support in rEFInd.";
    };

    enableTouch = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable touchscreen support in rEFInd.";
    };

    graceful = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Don't fail if the ESP is not mounted. Useful for first installs or removable media.";
    };

    extraEntries = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.strMatching "[^\n\r]+";
              description = "Menu entry label displayed in rEFInd.";
            };
            loader = lib.mkOption {
              type = lib.types.strMatching "[^\n\r]+";
              description = "EFI binary path (e.g. \\EFI\\Microsoft\\Boot\\bootmgfw.efi).";
            };
            initrd = lib.mkOption {
              type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
              default = null;
              description = "initrd path on the ESP. null = omit.";
            };
            options = lib.mkOption {
              type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
              default = null;
              description = "Kernel/loader options string. null = omit.";
            };
            icon = lib.mkOption {
              type = lib.types.nullOr lib.types.path;
              default = null;
              description = "Path to icon file in the Nix store. null = omit.";
            };
            volume = lib.mkOption {
              type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
              default = null;
              description = "Volume label or GUID for the loader. null = omit.";
            };
            ostype = lib.mkOption {
              type = lib.types.nullOr (
                lib.types.enum [
                  "Linux"
                  "Windows"
                  "MacOS"
                ]
              );
              default = null;
              description = "OS type hint for rEFInd icon selection. null = omit.";
            };
            graphics = lib.mkOption {
              type = lib.types.nullOr lib.types.bool;
              default = null;
              description = "Force graphics mode on/off for this entry. null = omit.";
            };
            disabled = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Exclude this entry from the generated config.";
            };
            subEntries = lib.mkOption {
              type = lib.types.listOf (
                lib.types.submodule {
                  options = {
                    name = lib.mkOption {
                      type = lib.types.strMatching "[^\n\r]+";
                      description = "Submenu entry label.";
                    };
                    loader = lib.mkOption {
                      type = lib.types.strMatching "[^\n\r]+";
                      description = "EFI binary path for this submenu entry.";
                    };
                    initrd = lib.mkOption {
                      type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
                      default = null;
                      description = "initrd path for this submenu entry. null = omit.";
                    };
                    options = lib.mkOption {
                      type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
                      default = null;
                      description = "Options string for this submenu entry. null = omit.";
                    };
                    volume = lib.mkOption {
                      type = lib.types.nullOr (lib.types.strMatching "[^\n\r]+");
                      default = null;
                      description = "Volume for this submenu entry. null = omit.";
                    };
                    graphics = lib.mkOption {
                      type = lib.types.nullOr lib.types.bool;
                      default = null;
                      description = "Graphics mode override for this submenu entry. null = omit.";
                    };
                    disabled = lib.mkOption {
                      type = lib.types.bool;
                      default = false;
                      description = "Exclude this submenu entry from the generated config.";
                    };
                  };
                }
              );
              default = [ ];
              description = "Submenu entries nested under this entry (one level only).";
            };
          };
        }
      );
      default = [ ];
      description = "Manual boot entries for non-NixOS OSes (Windows, macOS, other Linux). Each becomes a rEFInd menuentry block.";
      example = lib.literalExpression ''
        [
          {
            name = "Windows";
            loader = "\\EFI\\Microsoft\\Boot\\bootmgfw.efi";
            icon = ./os_win.png;
            ostype = "Windows";
          }
        ]
      '';
    };

    extraConfig = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Raw lines prepended to refind.conf. WARNING: bypasses all validation — can inject include, menuentry, or any rEFInd directive. Only use for directives not covered by typed options.";
    };

    additionalFiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      description = "Extra files to copy to the ESP rEFInd directory. Keys must be relative paths.";
      example = lib.literalExpression ''{ "tools/memtest.efi" = "''${pkgs.memtest86plus.efi}/BOOTX64.efi"; }'';
    };

    allowCoexistWithSystemdBoot = lib.mkEnableOption null // {
      description = ''
        Allow rEFInd and systemd-boot to be enabled simultaneously.

        The typical use case is a Mac (where Apple firmware reliably loads
        the EFI fallback path at `/EFI/BOOT/BOOTx64.EFI` but ignores
        BootOrder): install rEFInd as the firmware fallback
        (`efiInstallAsRemovable = true`) so it always loads first, and add
        an `extraEntries` chainload to `/EFI/systemd/systemd-bootx64.efi`
        so rEFInd delegates NixOS generation selection to systemd-boot.
        systemd-boot continues to enumerate NixOS gens declaratively
        on every `nixos-rebuild switch`.

        Disabled by default to surface accidental dual-install. Opt in
        explicitly when you understand the chainload setup.
      '';
    };

    allowCoexistWithExternalInstaller = lib.mkEnableOption null // {
      description = ''
        Install rEFInd after an external bootloader installer that owns
        `boot.loader.external` — lanzaboote being the common case.

        `boot.loader.external.installHook` holds a single program, so both
        installers cannot claim it. With this set, rEFInd chains instead:
        `system.build.installBootLoader` becomes a script that runs the
        external hook first and the rEFInd installer second, so one
        `nixos-rebuild switch` refreshes both and a failure in either
        fails the switch.

        Pair with `generateNixosEntries = false`: lanzaboote's signed
        unified kernel images are what rEFInd should list.
      '';
    };
  };

  # Gate the mkMerge structure purely on cfg.allowCoexistWithSystemdBoot
  # (user-set; no config-tree reads). Reading
  # `config.boot.loader.systemd-boot.enable` from a mkMerge branch
  # creates a module-merge cycle:
  #   our boot.loader.external.enable →
  #     external.nix evaluates → reads systemd-boot.enable →
  #       systemd-boot.nix evaluates → reads boot.loader.external.enable →
  #         our flake's definition is gated on... LOOP.
  # Assertions (below) can still reference config.X.enable — they're
  # evaluated lazily after option merge, no recursion.
  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = !config.boot.loader.systemd-boot.enable || cfg.allowCoexistWithSystemdBoot;
            message = ''
              refind-nix: rEFInd and systemd-boot are both enabled. Set
              `boot.refind.allowCoexistWithSystemdBoot = true` to
              opt-in to the hybrid chainload pattern (refind acts as OS
              picker; systemd-boot owns the NixOS gen menu).
            '';
          }
          {
            assertion = !cfg.allowCoexistWithSystemdBoot || config.boot.loader.systemd-boot.enable;
            message = ''
              refind-nix: `allowCoexistWithSystemdBoot` is set but
              `boot.loader.systemd-boot.enable` is false, so rEFInd would
              never install — its installer runs from systemd-boot's
              `extraInstallCommands`, which nothing executes. Under
              lanzaboote set `allowCoexistWithExternalInstaller` instead;
              with no other bootloader leave both off and let rEFInd own
              the install slot.
            '';
          }
          {
            assertion = !(cfg.allowCoexistWithSystemdBoot && cfg.allowCoexistWithExternalInstaller);
            message = "refind-nix: allowCoexistWithSystemdBoot and allowCoexistWithExternalInstaller are mutually exclusive — pick the installer rEFInd chains after.";
          }
          {
            assertion = !cfg.allowCoexistWithExternalInstaller || config.boot.loader.external.enable;
            message = "refind-nix: allowCoexistWithExternalInstaller requires an external bootloader installer (boot.loader.external.enable, e.g. lanzaboote) for rEFInd to chain after.";
          }
          {
            assertion = !(config.boot.lanzaboote.enable or false) || cfg.allowCoexistWithExternalInstaller;
            message = ''
              refind-nix: lanzaboote is enabled — set
              `boot.refind.allowCoexistWithExternalInstaller = true`
              so rEFInd installs after it instead of fighting it for
              `boot.loader.external.installHook`.
            '';
          }
          {
            assertion = !cfg.shareSystemdBootKernels || cfg.allowCoexistWithSystemdBoot;
            message = ''
              refind-nix: shareSystemdBootKernels needs
              `allowCoexistWithSystemdBoot`, because it reuses the kernels
              systemd-boot copies to /EFI/nixos and only that mode guarantees
              systemd-boot's installer runs first.
            '';
          }
          {
            assertion = !cfg.shareSystemdBootKernels || cfg.generateNixosEntries;
            message = "refind-nix: shareSystemdBootKernels only affects generated NixOS entries, so generateNixosEntries must stay true.";
          }
          {
            assertion =
              !cfg.shareSystemdBootKernels || config.boot.loader.systemd-boot.xbootldrMountPoint == null;
            message = "refind-nix: shareSystemdBootKernels cannot be used with an XBOOTLDR partition -- systemd-boot puts the kernels there, not on the ESP rEFInd boots from.";
          }
          {
            assertion =
              !cfg.shareSystemdBootKernels
              || (
                cfg.maxGenerations != null && (systemdBootLimit == null || cfg.maxGenerations <= systemdBootLimit)
              );
            message = ''
              refind-nix: shareSystemdBootKernels needs maxGenerations set and
              no larger than boot.loader.systemd-boot.configurationLimit
              (${toString systemdBootLimit}),
              or rEFInd would list generations whose kernels systemd-boot has
              already pruned.
            '';
          }
          {
            assertion = !config.boot.loader.grub.enable;
            message = "refind-nix: rEFInd and GRUB cannot both be enabled.";
          }
          {
            assertion = pkgs.stdenv.hostPlatform.isEfi;
            message = "refind-nix: rEFInd requires a UEFI platform.";
          }
          {
            assertion = !(cfg.efiInstallAsRemovable && efi.canTouchEfiVariables);
            message = "refind-nix: efiInstallAsRemovable and canTouchEfiVariables cannot both be true.";
          }
        ];
      }

      # Default wiring: refind-nix claims the bootloader install slot via
      # boot.loader.external. Used when refind is the only bootloader.
      (lib.mkIf (!cfg.allowCoexistWithSystemdBoot && !cfg.allowCoexistWithExternalInstaller) {
        system.boot.loader.id = "refind";

        # Override boot.loader.external's mkDefault false — our installer
        # handles initrdSecrets.
        boot.loader.supportsInitrdSecrets = true;

        boot.loader.external = {
          enable = true;
          installHook = refindInstaller;
        };
      })

      # Coexistence wiring: systemd-boot owns `system.build.installBootLoader`
      # (canonical NixOS bootloader install path). Refind's installer
      # appends to systemd-boot's `extraInstallCommands` and runs as a
      # post-step inside the same activation — both bootloader states
      # refresh atomically on every `nixos-rebuild switch`, no conflict
      # on installBootLoader. boot.loader.external is NOT enabled here
      # (it would fight systemd-boot for the install slot).
      (lib.mkIf cfg.allowCoexistWithSystemdBoot {
        boot.loader.systemd-boot.extraInstallCommands = ''
          ${refindInstaller} "$@"
        '';
        boot.loader.systemd-boot.graceful = lib.mkIf cfg.efiInstallAsRemovable (lib.mkDefault true);
      })

      # External-installer coexistence: `boot.loader.external.installHook`
      # holds one program, so rEFInd chains after its owner (lanzaboote)
      # by taking over `system.build.installBootLoader` and calling both.
      # Reading `boot.loader.external.installHook` here is cycle-free — in
      # this branch refind-nix never defines it.
      (lib.mkIf cfg.allowCoexistWithExternalInstaller {
        system.build.installBootLoader = lib.mkForce (
          pkgs.writeShellScript "refind-chained-install" ''
            set -eu
            ${config.boot.loader.external.installHook} "$@"
            ${refindInstaller} "$@"
          ''
        );
      })
    ]
  );
}
