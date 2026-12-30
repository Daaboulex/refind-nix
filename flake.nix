{
  description = "Declarative rEFInd bootloader for NixOS — typed options, themes, security validation";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    std = {
      url = "github:Daaboulex/nix-packaging-standard/release";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.git-hooks.follows = "git-hooks";
    };
    refind-theme-minimal = {
      url = "github:EvanPurkhiser/rEFInd-minimal";
      flake = false;
    };
    refind-theme-regular = {
      url = "github:bobafetthotmail/refind-theme-regular";
      flake = false;
    };
  };

  outputs =
    inputs@{
      flake-parts,
      nixpkgs,
      self,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      imports = [
        inputs.std.flakeModules.base
        {
          perSystem.std.option-reference = {
            "NixOS module" = inputs.self.nixosModules.default;
          };
        }
      ];

      flake.nixosModules.default = import ./module.nix { inherit self; };
      flake.overlays.default = import ./overlay.nix { inherit self; };

      perSystem =
        { system, pkgs, ... }:
        let
          themePkgs = pkgs.extend self.overlays.default;
          throws = system: !(builtins.tryEval system.drvPath).success;
          mkTest =
            modules:
            nixpkgs.lib.nixosSystem {
              inherit system;
              modules = [
                self.nixosModules.default
                { system.stateVersion = nixpkgs.lib.trivial.release; }
              ]
              ++ modules;
            };
          minimalBase = {
            boot.loader.efi.canTouchEfiVariables = true;
            boot.refind.enable = true;
            fileSystems."/" = {
              device = "/dev/sda1";
              fsType = "ext4";
            };
            boot.loader.efi.efiSysMountPoint = "/boot";
          };
          externalInstallerBase = {
            boot.loader.external = {
              enable = true;
              installHook = "${pkgs.writeShellScript "fake-external-install" "echo external-installer-ran"}";
            };
          };
          everyOption = {
            boot.loader.efi.canTouchEfiVariables = nixpkgs.lib.mkForce false;
            boot.loader.systemd-boot.enable = true;
            boot.refind = {
              enable = true;
              package = pkgs.emptyDirectory;
              timeout = 5;
              maxGenerations = 10;
              generateNixosEntries = true;
              shareSystemdBootKernels = true;
              manageNvram = true;
              secureBoot = {
                enable = true;
                sbctlPackage = pkgs.emptyDirectory;
                pkiBundle = "/etc/secureboot";
              };
              defaultSelection = "Arch Linux";
              efiInstallAsRemovable = true;
              theme = themePkgs.refind-theme-minimal;
              resolution = "1920x1080";
              hideUI = [
                "hints"
                "editor"
              ];
              showTools = [
                "reboot"
                "firmware"
              ];
              bannerScale = "fillscreen";
              textOnly = true;
              scanfor = [
                "manual"
                "external"
              ];
              dontScanDirs = [ "EFI/nixos" ];
              fileSystemDrivers = [ "ext4" ];
              extraDontScanDirs = [ "EFI/systemd" ];
              useGraphicsFor = [ "linux" ];
              enableMouse = true;
              enableTouch = true;
              graceful = true;
              extraEntries = [
                {
                  name = "Arch Linux";
                  loader = "/vmlinuz-linux";
                  initrd = "/initramfs-linux.img";
                  options = "root=LABEL=arch rw";
                  icon = "${themePkgs.refind-theme-minimal}/icons/os_arch.png";
                  volume = "arch";
                  ostype = "Linux";
                  graphics = true;
                  disabled = true;
                  subEntries = [
                    {
                      name = "Terminal";
                      loader = "/vmlinuz-linux-lts";
                      initrd = "/initramfs-linux-lts.img";
                      options = "root=LABEL=arch rw systemd.unit=multi-user.target";
                      volume = "arch-lts";
                      graphics = false;
                      disabled = true;
                    }
                  ];
                }
              ];
              extraConfig = "log_level 1";
              additionalFiles."docs/LICENSE.txt" = ./LICENSE;
              allowCoexistWithSystemdBoot = true;
              allowCoexistWithExternalInstaller = false;
            };
          };
          ukiNative = {
            imports = [ externalInstallerBase ];
            boot.refind = {
              allowCoexistWithExternalInstaller = true;
              generateNixosEntries = false;
              manageNvram = false;
              secureBoot.enable = true;
            };
          };
          moduleEval =
            settings:
            inputs.std.lib.nixosModuleCheck {
              inherit nixpkgs system;
              module = self.nixosModules.default;
              config.imports = [
                minimalBase
                settings
              ];
            };
          # Follows the real install path — the bootloader hook the system
          # would run — to the installer's own config, so a check sees what
          # the installer sees rather than what the option tree claims.
          installerConfigOf =
            testSystem: name:
            pkgs.runCommand name { hook = testSystem.config.system.build.installBootLoader; } ''
              json=""
              for candidate in "$hook" $(grep -oE '/nix/store/[a-z0-9]{32}-[^"'"'"' )]*' "$hook" | sort -u); do
                [ -f "$candidate" ] || continue
                found=$(grep -oE '/nix/store/[a-z0-9]{32}-refind-install\.json' "$candidate" | head -1 || true)
                if [ -n "$found" ]; then json="$found"; break; fi
              done
              [ -n "$json" ] || { echo "FAIL: install hook $hook does not reach a refind-install.json"; exit 1; }
              cp "$json" $out
            '';
          # Names the assertion that fired, not merely that something threw —
          # an unconfigured test system throws for its own reasons.
          failedAssertionsOf =
            testSystem:
            builtins.concatStringsSep "\n" (
              map (a: a.message) (builtins.filter (a: !a.assertion) testSystem.config.assertions)
            );
          validConf = ''
            banner background.png
            icons_dir icons
          '';
          refusedBuild =
            name: drv: expected:
            pkgs.runCommand name { failed = pkgs.testers.testBuildFailure drv; } ''
              if grep -qF -- ${pkgs.lib.escapeShellArg expected} "$failed/testBuildFailure.log"; then
                touch $out
              else
                echo ${pkgs.lib.escapeShellArg "FAIL: ${name} expected the build to be refused with '${expected}', it failed with:"}
                cat "$failed/testBuildFailure.log"
                exit 1
              fi
            '';
        in
        {
          packages.refind = themePkgs.refind;
          packages.refind-theme-minimal = themePkgs.refind-theme-minimal;
          packages.refind-theme-regular = themePkgs.refind-theme-regular;
          packages.default = themePkgs.refind-theme-minimal;

          pre-commit.settings.hooks = {
            typos.excludes = [ "\\.patch$" ];
          };

          std.vm.boot = {
            nodes.machine = {
              imports = [ self.nixosModules.default ];
              virtualisation = {
                useBootLoader = true;
                useEFIBoot = true;
              };
              boot.loader.efi.canTouchEfiVariables = true;
              boot.refind = {
                enable = true;
                timeout = 1;
                fileSystemDrivers = [ "ext4" ];
                showTools = [
                  "gptsync"
                  "reboot"
                ];
              };
              specialisation = {
                second.configuration.environment.etc.generation.text = "second";
                pinned.configuration = {
                  environment.etc.generation.text = "pinned";
                  boot.refind.defaultSelection = "(Generation 1)";
                };
                driver.configuration =
                  { config, ... }:
                  {
                    boot.refind = {
                      defaultSelection = "Kernel on ext4";
                      extraEntries = [
                        {
                          name = "Kernel on ext4";
                          volume = "nixos";
                          loader = "/kernel-on-ext4/kernel";
                          initrd = "/kernel-on-ext4/initrd";
                          options = "init=/kernel-on-ext4/system/init ${toString config.boot.kernelParams}";
                        }
                      ];
                    };
                  };
              };
            };
            testScript =
              { nodes, ... }:
              let
                system = name: nodes.machine.specialisation.${name}.configuration.system.build.toplevel;
              in
              ''
                def rebuild(arguments):
                    machine.succeed(f"nixos-rebuild boot {arguments}")
                    machine.shutdown()
                    booted_by_refind()


                def booted_by_refind():
                    machine.wait_for_unit("multi-user.target")
                    entries = machine.succeed("${pkgs.lib.getExe pkgs.efibootmgr}")
                    current = entries.split("BootCurrent: ")[1].split()[0]
                    assert f"Boot{current}* rEFInd" in entries, entries
                    options = machine.succeed("cat /proc/cmdline")
                    assert r"initrd=\efi\refind\kernels" in options, options


                with subtest("the firmware starts rEFInd, and rEFInd starts the system"):
                    booted_by_refind()
                    machine.fail("test -e /etc/generation")

                with subtest("the chosen driver and tool are beside rEFInd"):
                    refind = "/boot/efi/refind"
                    drivers = machine.succeed(f"ls {refind}/drivers_*").split()
                    assert [name.split("_")[0] for name in drivers] == ["ext4"], drivers
                    machine.succeed(f"test -s {refind}/tools/gptsync_*.efi")
                    machine.succeed(f"grep -qx 'also_scan_tool_dirs efi/refind/tools' {refind}/refind.conf")

                with subtest("a new generation is the one that boots next"):
                    rebuild("--store-path ${system "second"}")
                    machine.succeed("grep -qx second /etc/generation")
                    entries = machine.succeed("grep -c ^menuentry /boot/efi/refind/refind.conf").strip()
                    assert entries == "2", machine.succeed("cat /boot/efi/refind/refind.conf")

                with subtest("after a rollback the older generation boots next"):
                    rebuild("--rollback --no-reexec")
                    machine.fail("test -e /etc/generation")

                with subtest("a chosen default wins over the newest generation"):
                    rebuild("--store-path ${system "pinned"}")
                    machine.fail("test -e /etc/generation")

                with subtest("with the driver rEFInd reads a kernel from an ext4 partition"):
                    machine.succeed(
                        "findmnt -no FSTYPE,LABEL / | grep -x 'ext4 *nixos'",
                        "mkdir /kernel-on-ext4",
                        "ln -s ${system "driver"} /kernel-on-ext4/system",
                        "cp -L ${system "driver"}/kernel ${system "driver"}/initrd /kernel-on-ext4/",
                        "nixos-rebuild boot --store-path ${system "driver"}",
                    )
                    machine.shutdown()
                    machine.wait_for_unit("multi-user.target")
                    options = machine.succeed("cat /proc/cmdline")
                    assert "kernel-on-ext4" in options, options
              '';
          };

          # rEFInd's bespoke option-eval, assertion-rejection, and theme-security
          # checks — richer than the generic std module-eval, so they stay.
          checks = {
            refind-version-and-source =
              let
                inherit (self.packages.${system}) refind;
              in
              pkgs.runCommand "refind-version-and-source"
                {
                  inherit (refind) version;
                  srcHash = refind.src.outputHash;
                }
                ''
                  [ "$version" = 0.14.2 ] || { echo "FAIL: rEFInd is $version, not the 0.14.2 ported from nixpkgs"; exit 1; }
                  [ "$srcHash" = sha256-99k86A2na4bFZygeoiW2qHkHzob/dyM8k1elIsEVyPA= ] || { echo "FAIL: the rEFInd source hash is $srcHash, not the one nixpkgs pinned for 0.14.2"; exit 1; }
                  touch $out
                '';

            eval-defaults =
              let
                testSystem = mkTest [ minimalBase ];
                enabled = builtins.toJSON testSystem.config.boot.refind.enable;
              in
              pkgs.runCommand "eval-defaults" { inherit enabled; } ''
                [[ "$enabled" == "true" ]] || { echo "FAIL: expected enable=true, got $enabled"; exit 1; }
                touch $out
              '';

            eval-package-without-nixpkgs-refind =
              let
                testSystem = mkTest [
                  minimalBase
                  {
                    nixpkgs.overlays = nixpkgs.lib.mkBefore [
                      (_final: _prev: { refind = throw "removed from nixpkgs"; })
                    ];
                  }
                ];
                same = builtins.toJSON (
                  testSystem.config.boot.refind.package.drvPath == self.packages.${system}.refind.drvPath
                );
              in
              pkgs.runCommand "eval-package-without-nixpkgs-refind" { inherit same; } ''
                [ "$same" = true ] || { echo "FAIL: the module installs a rEFInd other than this flake's own package"; exit 1; }
                touch $out
              '';

            eval-beside-removed-option-stub =
              let
                testSystem = mkTest [ minimalBase ];
                loaderOptions = testSystem.options.boot.loader;
                stubDeclared = builtins.toJSON (
                  loaderOptions ? refind && nixpkgs.lib.isOption loaderOptions.refind
                );
                didThrow = builtins.toJSON (throws testSystem.config.system.build.toplevel);
              in
              pkgs.runCommand "eval-beside-removed-option-stub" { inherit stubDeclared didThrow; } ''
                [[ "$stubDeclared" == "true" ]] || { echo "FAIL: the locked nixpkgs does not declare the old option path as one removed option, so this check would test nothing"; exit 1; }
                [[ "$didThrow" == "false" ]] || { echo "FAIL: the module does not evaluate on a nixpkgs that declares its old option path as removed"; exit 1; }
                touch $out
              '';

            no-old-option-path =
              pkgs.runCommand "no-old-option-path"
                {
                  oldPath = nixpkgs.lib.concatStringsSep "." [
                    "boot"
                    "loader"
                    "refind"
                  ];
                  note = "## Moving to `boot.refind`";
                }
                ''
                  cd ${self}
                  found=$(find . -type f -exec awk '
                    FNR == 1 { inNote = 0 }
                    FILENAME == "./README.md" && /^## / { inNote = ($0 == ENVIRON["note"]) }
                    index($0, ENVIRON["oldPath"]) && !inNote { print FILENAME ":" FNR ": " $0 }
                  ' {} +)
                  if [ -n "$found" ]; then
                    echo "FAIL: the old option path $oldPath is named outside the README section '$note':"
                    printf '%s\n' "$found"
                    exit 1
                  fi
                  touch $out
                '';

            module-eval-every-option = moduleEval everyOption;
            module-eval-uki-native = moduleEval ukiNative;

            eval-all-options =
              let
                inherit (nixpkgs) lib;
                testSystem = mkTest [
                  minimalBase
                  everyOption
                ];
                isSet =
                  path: value:
                  path == [ ]
                  || (
                    if lib.head path == "*" then
                      lib.any (isSet (lib.tail path)) value
                    else
                      value ? ${lib.head path} && isSet (lib.tail path) value.${lib.head path}
                  );
                unset = lib.filter (option: option.visible && !option.internal && !isSet option.loc everyOption) (
                  lib.optionAttrSetToDocList testSystem.options.boot.refind
                );
                values = everyOption.boot.refind;
                expected =
                  removeAttrs values [
                    "enable"
                    "package"
                    "efiInstallAsRemovable"
                    "secureBoot"
                    "allowCoexistWithSystemdBoot"
                    "allowCoexistWithExternalInstaller"
                  ]
                  // {
                    refindPath = values.package;
                    efiRemovable = values.efiInstallAsRemovable;
                    sign = {
                      sbctlPath = values.secureBoot.sbctlPackage;
                      inherit (values.secureBoot) pkiBundle;
                    };
                  };
              in
              pkgs.runCommand "eval-all-options"
                {
                  nativeBuildInputs = [ pkgs.jq ];
                  unset = lib.concatMapStringsSep ", " (option: option.name) unset;
                  expected = builtins.toJSON expected;
                  json = installerConfigOf testSystem "all-options-install-json";
                }
                ''
                  [ -z "$unset" ] || { echo "FAIL: this check gives no value to $unset"; exit 1; }
                  lost=$(jq --argjson expected "$expected" '
                    del(.sign.configFile) as $installer
                    | $expected
                    | with_entries(select(.value != $installer[.key]) | .value = { set: .value, installer: $installer[.key] })
                  ' "$json")
                  [ "$lost" = "{}" ] || { echo "FAIL: the installer does not get what these options are set to:"; echo "$lost"; exit 1; }
                  touch $out
                '';

            eval-extra-entries =
              let
                testSystem = mkTest [
                  minimalBase
                  {
                    boot.refind.extraEntries = [
                      {
                        name = "Windows";
                        loader = ''\\EFI\\Microsoft\\Boot\\bootmgfw.efi'';
                        icon = ./LICENSE;
                        ostype = "Windows";
                        subEntries = [
                          {
                            name = "Windows (safe mode)";
                            loader = ''\\EFI\\Microsoft\\Boot\\bootmgfw.efi'';
                            options = "/safeboot:network";
                          }
                        ];
                      }
                    ];
                  }
                ];
                entryCount = builtins.toJSON (builtins.length testSystem.config.boot.refind.extraEntries);
              in
              pkgs.runCommand "eval-extra-entries"
                {
                  inherit entryCount;
                  json = installerConfigOf testSystem "extra-entries-install-json";
                }
                ''
                  [[ "$entryCount" == "1" ]] || { echo "FAIL: expected 1 entry, got $entryCount"; exit 1; }
                  grep -qE '"icon":"/nix/store/[a-z0-9]{32}-LICENSE"' "$json" || { echo "FAIL: a path icon reached the installer without a store path of its own, so nothing keeps the file for a later install"; cat "$json"; exit 1; }
                  touch $out
                '';

            assert-rejects-systemd-boot = inputs.std.lib.assertionRefusalCheck {
              inherit pkgs;
              name = "assert-rejects-systemd-boot";
              assertions =
                (mkTest [
                  minimalBase
                  { boot.loader.systemd-boot.enable = true; }
                ]).config.assertions;
              message = "refind-nix: rEFInd and systemd-boot are both enabled.";
            };

            eval-uki-native-installer-config =
              let
                testSystem = mkTest [
                  minimalBase
                  ukiNative
                ];
              in
              pkgs.runCommand "eval-uki-native-installer-config"
                { json = installerConfigOf testSystem "uki-native-install-json"; }
                ''
                  grep -q '"generateNixosEntries":false' "$json" || { echo "FAIL: generation entries still generated"; cat "$json"; exit 1; }
                  grep -q '"manageNvram":false' "$json" || { echo "FAIL: installer would still rewrite NVRAM"; exit 1; }
                  grep -q '"pkiBundle":"/var/lib/sbctl"' "$json" || { echo "FAIL: sbctl PKI bundle not wired"; exit 1; }
                  grep -q '"sbctlPath":"/nix/store/' "$json" || { echo "FAIL: sbctl package not wired"; exit 1; }
                  touch $out
                '';

            eval-timeout-is-refind-own =
              let
                testSystem = mkTest [
                  minimalBase
                  {
                    boot.loader.timeout = 30;
                    boot.refind.timeout = 5;
                  }
                ];
              in
              pkgs.runCommand "eval-timeout-is-refind-own"
                { json = installerConfigOf testSystem "timeout-install-json"; }
                ''
                  grep -q '"timeout":5' "$json" || { echo "FAIL: boot.loader.timeout overrode the explicit rEFInd timeout"; cat "$json"; exit 1; }
                  touch $out
                '';

            eval-timeout-follows-loader-default =
              let
                testSystem = mkTest [
                  minimalBase
                  { boot.loader.timeout = 30; }
                ];
              in
              pkgs.runCommand "eval-timeout-follows-loader-default"
                { json = installerConfigOf testSystem "timeout-default-install-json"; }
                ''
                  grep -q '"timeout":30' "$json" || { echo "FAIL: unset rEFInd timeout must follow boot.loader.timeout"; cat "$json"; exit 1; }
                  touch $out
                '';

            eval-default-installer-config =
              let
                testSystem = mkTest [ minimalBase ];
              in
              pkgs.runCommand "eval-default-installer-config"
                { json = installerConfigOf testSystem "default-install-json"; }
                ''
                  grep -q '"generateNixosEntries":true' "$json" || { echo "FAIL: default must still generate generation entries"; exit 1; }
                  grep -q '"manageNvram":true' "$json" || { echo "FAIL: default must still manage NVRAM"; exit 1; }
                  grep -q '"sign":null' "$json" || { echo "FAIL: signing must be off by default"; exit 1; }
                  touch $out
                '';

            wiring-chains-after-external-installer =
              let
                testSystem = mkTest [
                  minimalBase
                  externalInstallerBase
                  { boot.refind.allowCoexistWithExternalInstaller = true; }
                ];
              in
              pkgs.runCommand "wiring-chains-after-external-installer"
                { hook = testSystem.config.system.build.installBootLoader; }
                ''
                  grep -q 'fake-external-install' "$hook" || { echo "FAIL: external installer not chained — it would never run"; cat "$hook"; exit 1; }
                  grep -q 'refind-install' "$hook" || { echo "FAIL: rEFInd installer not chained — it would never run"; cat "$hook"; exit 1; }
                  grep -q '^set -eu' "$hook" || { echo "FAIL: chained install does not abort on a failing installer"; exit 1; }
                  touch $out
                '';

            assert-rejects-sdboot-coexist-without-sdboot =
              let
                testSystem = mkTest [
                  minimalBase
                  { boot.refind.allowCoexistWithSystemdBoot = true; }
                ];
              in
              pkgs.runCommand "assert-rejects-sdboot-coexist-without-sdboot"
                {
                  failed = failedAssertionsOf testSystem;
                }
                ''
                  grep -q 'systemd-boot.enable. is false' <<< "$failed" || { echo "FAIL: the silent no-op guard did not fire — rEFInd would never install. Failing assertions: $failed"; exit 1; }
                  touch $out
                '';

            eval-sdboot-graceful-only-at-fallback-path =
              let
                gracefulWith =
                  removable:
                  nixpkgs.lib.boolToString
                    (mkTest [
                      minimalBase
                      {
                        boot.loader.systemd-boot.enable = true;
                        boot.refind.allowCoexistWithSystemdBoot = true;
                        boot.refind.efiInstallAsRemovable = removable;
                        boot.loader.efi.canTouchEfiVariables = nixpkgs.lib.mkForce (!removable);
                      }
                    ]).config.boot.loader.systemd-boot.graceful;
              in
              pkgs.runCommand "eval-sdboot-graceful-only-at-fallback-path"
                {
                  atFallback = gracefulWith true;
                  withNvram = gracefulWith false;
                }
                ''
                  [ "$atFallback" = true ] || { echo "FAIL: rEFInd at the fallback path left systemd-boot non-graceful, so bootctl's ESRCH aborts the switch on the next systemd-boot update"; exit 1; }
                  [ "$withNvram" = false ] || { echo "FAIL: systemd-boot made graceful although rEFInd does not occupy the fallback path"; exit 1; }
                  touch $out
                '';

            assert-rejects-external-coexist-without-external =
              let
                testSystem = mkTest [
                  minimalBase
                  { boot.refind.allowCoexistWithExternalInstaller = true; }
                ];
              in
              pkgs.runCommand "assert-rejects-external-coexist-without-external"
                {
                  failed = failedAssertionsOf testSystem;
                }
                ''
                  grep -q 'requires an external bootloader installer' <<< "$failed" || { echo "FAIL: coexistence with a missing external installer accepted. Failing assertions: $failed"; exit 1; }
                  touch $out
                '';

            assert-rejects-lanzaboote-without-coexist =
              let
                testSystem = mkTest [
                  minimalBase
                  (
                    { lib, ... }:
                    {
                      options.boot.lanzaboote.enable = lib.mkEnableOption "lanzaboote stand-in";
                      config.boot.lanzaboote.enable = true;
                    }
                  )
                ];
              in
              pkgs.runCommand "assert-rejects-lanzaboote-without-coexist"
                {
                  failed = failedAssertionsOf testSystem;
                }
                ''
                  grep -q 'lanzaboote is enabled' <<< "$failed" || { echo "FAIL: lanzaboote install-slot conflict accepted. Failing assertions: $failed"; exit 1; }
                  touch $out
                '';

            theme-paths-point-at-deployed-dir =
              pkgs.runCommand "theme-paths-point-at-deployed-dir"
                {
                  minimal = themePkgs.refind-theme-minimal;
                  regular = themePkgs.refind-theme-regular;
                }
                ''
                  for theme in "$minimal" "$regular"; do
                    while read -r directive value; do
                      case "$value" in
                        themes/active/*) ;;
                        *) echo "FAIL: $theme theme.conf $directive points at $value, not the deployed themes/active dir"; exit 1 ;;
                      esac
                    done < <(grep -E '^[[:space:]]*(banner|icons_dir|selection_big|selection_small|font)[[:space:]]' "$theme/theme.conf")
                  done
                  touch $out
                '';

            theme-regular-selection-present =
              pkgs.runCommand "theme-regular-selection-present" { regular = themePkgs.refind-theme-regular; }
                ''
                  while read -r directive value; do
                    target="$regular/''${value#themes/active/}"
                    [ -e "$target" ] || { echo "FAIL: theme.conf $directive references $value, which the theme does not ship"; exit 1; }
                  done < <(grep -E '^[[:space:]]*(banner|icons_dir|selection_big|selection_small|font)[[:space:]]' "$regular/theme.conf")
                  [ -f "$regular/icons/os_nixos.png" ] || { echo "FAIL: NixOS icon missing"; exit 1; }
                  touch $out
                '';

            assert-rejects-grub = inputs.std.lib.assertionRefusalCheck {
              inherit pkgs;
              name = "assert-rejects-grub";
              assertions =
                (mkTest [
                  minimalBase
                  {
                    boot.loader.grub.enable = true;
                    boot.loader.grub.device = "/dev/sda";
                  }
                ]).config.assertions;
              message = "refind-nix: rEFInd and GRUB cannot both be enabled.";
            };

            assert-rejects-removable-with-nvram = inputs.std.lib.assertionRefusalCheck {
              inherit pkgs;
              name = "assert-rejects-removable-with-nvram";
              assertions =
                (mkTest [
                  {
                    boot.loader.efi.canTouchEfiVariables = true;
                    boot.refind = {
                      enable = true;
                      efiInstallAsRemovable = true;
                    };
                    fileSystems."/" = {
                      device = "/dev/sda1";
                      fsType = "ext4";
                    };
                    boot.loader.efi.efiSysMountPoint = "/boot";
                  }
                ]).config.assertions;
              message = "refind-nix: efiInstallAsRemovable and canTouchEfiVariables cannot both be true.";
            };

            assert-accepts-valid =
              let
                testSystem = mkTest [ minimalBase ];
                didThrow = builtins.toJSON (throws testSystem.config.system.build.toplevel);
              in
              pkgs.runCommand "assert-accepts-valid" { inherit didThrow; } ''
                [[ "$didThrow" == "false" ]] || { echo "FAIL: valid config should not throw"; exit 1; }
                touch $out
              '';

            installer-entry-paths-resolve-from-esp-root =
              let
                driver = pkgs.writeText "refind-entry-path-check.py" ''
                  import importlib.util
                  import json
                  import os
                  import sys
                  import tempfile

                  spec = importlib.util.spec_from_file_location("refind_install", sys.argv[1])
                  mod = importlib.util.module_from_spec(spec)
                  spec.loader.exec_module(mod)

                  root = tempfile.mkdtemp()
                  esp = os.path.join(root, "esp")
                  refind_dir = os.path.join(esp, "efi", "boot")
                  os.makedirs(os.path.join(refind_dir, "kernels"))

                  def fake_store_file(package_id, filename):
                      d = os.path.join(root, "store", package_id)
                      os.makedirs(d, exist_ok=True)
                      p = os.path.join(d, filename)
                      with open(p, "wb") as handle:
                          handle.write(b"MZ")
                      return p

                  kernel = fake_store_file("aaaa-linux-1.2.3", "bzImage")
                  initrd = fake_store_file("bbbb-initrd-linux-1.2.3", "initrd")

                  def bootspec(toplevel):
                      return {
                          "system": "x86_64-linux",
                          "init": toplevel + "/init",
                          "kernel": kernel,
                          "kernelParams": ["quiet"],
                          "label": "NixOS test",
                          "toplevel": toplevel,
                          "initrd": initrd,
                      }

                  plain = {
                      "org.nixos.bootspec.v1": bootspec("/nix/store/tttt-system"),
                      "org.nixos.specialisation.v1": {},
                  }
                  withspec = {
                      "org.nixos.bootspec.v1": bootspec("/nix/store/tttt-system"),
                      "org.nixos.specialisation.v1": {
                          "tiny": {
                              "org.nixos.bootspec.v1": bootspec("/nix/store/uuuu-system"),
                              "org.nixos.specialisation.v1": {},
                          }
                      },
                  }

                  profiles = os.path.join(root, "profiles")
                  for gen, data in ((1, plain), (2, withspec)):
                      d = os.path.join(profiles, "system-" + str(gen) + "-link")
                      os.makedirs(d)
                      with open(os.path.join(d, "boot.json"), "w") as handle:
                          json.dump(data, handle)

                  mod.install_config = {
                      "efiMountPoint": esp,
                      "maxGenerations": 0,
                      "shareSystemdBootKernels": False,
                      "storeDir": os.path.join(root, "store"),
                  }
                  mod.refind_dir = refind_dir
                  mod.get_system_path = lambda profile="system", gen=None, spec=None: os.path.join(
                      profiles, "system-" + str(gen) + "-link"
                  )

                  plain_text = mod.generate_config_entry("system", 1)
                  spec_text = mod.generate_config_entry("system", 2)
                  both = plain_text + spec_text
                  failures = []

                  special = os.path.join(profiles, "system-2-link", "specialisation", "tiny")
                  os.makedirs(special)
                  listed = [("system", [1, 2])]
                  newest = mod.generation_title("system", 2)
                  for toplevel, title in (
                      (os.path.join(profiles, "system-1-link"), mod.generation_title("system", 1)),
                      (os.path.join(profiles, "system-2-link"), newest),
                      (special, newest),
                      (root, None),
                  ):
                      found = mod.installed_title(listed, toplevel)
                      if found != title:
                          failures.append(f"installing {toplevel} makes {found} the default, not {title}")
                  if newest not in spec_text:
                      failures.append("the default names a title no entry carries: " + newest)
                  if newest in mod.generation_title("system", 20):
                      failures.append("generation 2 as the default also selects generation 20")

                  for line in both.splitlines():
                      stripped = line.strip()
                      for keyword in ("loader ", "initrd "):
                          if stripped.startswith(keyword):
                              value = stripped[len(keyword) :]
                              if not value.startswith("/efi/boot/kernels/"):
                                  failures.append("not ESP-root absolute: " + stripped)

                  mod.verify_generated_paths(both, esp)

                  try:
                      mod.verify_generated_paths(both.replace("/efi/boot/kernels/", "kernels/"), esp)
                      failures.append("verify_generated_paths accepted a path rEFInd cannot resolve")
                  except RuntimeError:
                      pass

                  head = spec_text.split("submenuentry")[0]
                  if "submenuentry" not in spec_text:
                      failures.append("a specialisation produced no submenuentry")
                  if "loader " not in head:
                      failures.append("the specialisation wrapper has no top-level loader")
                  if "options " not in head:
                      failures.append("the specialisation wrapper has no top-level options")

                  store_icon = fake_store_file("cccc-icons", "os_win.png")
                  esp_icon = "/EFI/other/os_other.png"
                  mod.install_config["extraEntries"] = [
                      {"name": "Windows", "loader": "/EFI/Microsoft/Boot/bootmgfw.efi", "icon": store_icon},
                      {"name": "Other", "loader": "/EFI/other/other.efi", "icon": esp_icon},
                  ]
                  extra_text = mod.generate_extra_entries()
                  icons = [
                      line.strip()[len("icon ") :]
                      for line in extra_text.splitlines()
                      if line.strip().startswith("icon ")
                  ]
                  if len(icons) != 2:
                      failures.append("expected one icon line per entry, got: " + repr(icons))
                  else:
                      copied_icon = os.path.join(esp, icons[0].lstrip("/"))
                      if not icons[0].startswith("/efi/boot/icons/"):
                          failures.append("a store icon is not named from rEFInd's directory on the ESP: " + icons[0])
                      elif not os.path.isfile(copied_icon):
                          failures.append("a store icon was not copied to the ESP: " + copied_icon)
                      elif open(copied_icon, "rb").read() != open(store_icon, "rb").read():
                          failures.append("the icon copied to the ESP differs from its source")
                      elif mod.paths.get(copied_icon) is not True:
                          failures.append("the copied icon is not registered, so the sweep would delete it")
                      if icons[1] != esp_icon:
                          failures.append("an icon outside the store was rewritten: " + icons[1])

                  mod.install_config["extraEntries"] = [
                      {
                          "name": "Windows",
                          "loader": "/EFI/Microsoft/Boot/bootmgfw.efi",
                          "subEntries": [
                              {"name": "Text mode", "loader": "/EFI/x.efi", "volume": "WIN", "graphics": False},
                              {"name": "Plain", "loader": "/EFI/y.efi"},
                          ],
                      },
                  ]
                  subs = mod.generate_extra_entries().split("submenuentry")[1:]
                  if len(subs) != 2:
                      failures.append("expected two submenu entries, got " + str(len(subs)))
                  else:
                      if "    volume WIN\n" not in subs[0] or "    graphics off\n" not in subs[0]:
                          failures.append("a submenu entry lost its volume or its graphics setting: " + subs[0])
                      if "volume" in subs[1] or "graphics" in subs[1]:
                          failures.append("a submenu entry that sets neither got a volume or graphics line: " + subs[1])

                  # sharing systemd-boot's copies must point into its directory
                  # and must not leave a second copy behind
                  shared_esp = os.path.join(root, "shared")
                  shared_dir = os.path.join(shared_esp, "efi", "boot")
                  os.makedirs(os.path.join(shared_esp, "EFI", "nixos"))
                  for source in (kernel, initrd):
                      package_id = os.path.basename(os.path.dirname(source))
                      name = package_id + "-" + os.path.basename(source) + ".efi"
                      with open(os.path.join(shared_esp, "EFI", "nixos", name), "wb") as handle:
                          handle.write(b"MZ")
                  os.makedirs(shared_dir)
                  mod.install_config["efiMountPoint"] = shared_esp
                  mod.install_config["shareSystemdBootKernels"] = True
                  mod.refind_dir = shared_dir
                  shared_text = mod.generate_config_entry("system", 1)
                  mod.verify_generated_paths(shared_text, shared_esp)
                  for line in shared_text.splitlines():
                      stripped = line.strip()
                      for keyword in ("loader ", "initrd "):
                          if stripped.startswith(keyword):
                              value = stripped[len(keyword) :]
                              if not value.startswith("/EFI/nixos/"):
                                  failures.append("shared entry not in systemd-boot's dir: " + stripped)
                  if os.path.exists(os.path.join(shared_dir, "kernels")):
                      failures.append("sharing systemd-boot kernels still copied a second set")

                  # a theme must not carry UI policy the module owns, because
                  # rEFInd ORs hideui flags and they could never be turned off
                  theme_conf = os.path.join(root, "theme.conf")
                  with open(theme_conf, "wb") as handle:
                      handle.write(b"hideui label\nbanner themes/active/bg.png\nshowtools about\n")
                  mod.strip_theme_ui_directives(theme_conf)
                  after = open(theme_conf, "rb").read()
                  if b"hideui" in after or b"showtools" in after:
                      failures.append("theme.conf kept a UI directive the module owns")
                  if b"banner" not in after:
                      failures.append("theme.conf lost a directive that is not the module's")

                  # turning kernel copies off must leave no trace of them
                  leftovers = os.path.join(root, "leftovers")
                  os.makedirs(os.path.join(leftovers, "kernels", "nested"))
                  os.makedirs(os.path.join(leftovers, "themes", "active"))
                  with open(os.path.join(leftovers, "themes", "active", "theme.conf"), "wb") as handle:
                      handle.write(b"banner x.png\n")
                  mod.prune_empty_managed_dirs(leftovers)
                  if os.path.exists(os.path.join(leftovers, "kernels")):
                      failures.append("an emptied kernels directory was left on the ESP")
                  if not os.path.exists(os.path.join(leftovers, "themes", "active")):
                      failures.append("a directory that still holds files was pruned")

                  sealed = os.path.join(root, "sealed-theme")
                  os.makedirs(sealed)
                  sealed_file = os.path.join(sealed, "background.png")
                  with open(sealed_file, "wb") as handle:
                      handle.write(b"\x89PNG")
                  os.chmod(sealed_file, 0)
                  try:
                      mod.validate_theme(sealed)
                      failures.append("an unreadable theme file passed validation unchecked")
                  except RuntimeError as e:
                      if "unreadable" not in str(e):
                          failures.append("an unreadable theme file was refused for the wrong reason: " + str(e))
                  os.chmod(sealed_file, 0o644)

                  if failures:
                      print(both)
                      print(shared_text)
                      for message in failures:
                          print("FAIL: " + message)
                      sys.exit(1)
                  print(both)
                  print(shared_text)
                '';
              in
              pkgs.runCommand "installer-entry-paths-resolve-from-esp-root"
                {
                  nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.psutil ])) ];
                }
                ''
                  python3 ${driver} ${./installer/refind-install.py}
                  touch $out
                '';

            security-rejects-pe =
              let
                badSrc = themePkgs.runCommand "bad-theme-pe" { } ''
                  mkdir -p $out
                  printf 'MZ\x90\x00' > $out/background.png
                  cat > $out/theme.conf << 'CONF'
                  ${validConf}
                  CONF
                '';
              in
              refusedBuild "security-rejects-pe" (themePkgs.mkRefindTheme {
                name = "test-pe";
                src = badSrc;
              }) "SECURITY: PE binary detected";

            security-rejects-efi-ext =
              let
                badSrc = themePkgs.runCommand "bad-theme-efi" { } ''
                  mkdir -p $out
                  printf '\x00\x00' > $out/tool.efi
                  cat > $out/theme.conf << 'CONF'
                  ${validConf}
                  CONF
                '';
              in
              refusedBuild "security-rejects-efi-ext" (themePkgs.mkRefindTheme {
                name = "test-efi";
                src = badSrc;
              }) "SECURITY: EFI file extension in theme";

            security-rejects-oversized =
              let
                badSrc = themePkgs.runCommand "bad-theme-oversized" { } ''
                  mkdir -p $out
                  dd if=/dev/zero of=$out/background.png bs=1M count=6 2>/dev/null
                  cat > $out/theme.conf << 'CONF'
                  ${validConf}
                  CONF
                '';
              in
              refusedBuild "security-rejects-oversized" (themePkgs.mkRefindTheme {
                name = "test-oversized";
                src = badSrc;
              }) "SECURITY: image file > 5MB detected";

            security-rejects-unknown-directive =
              let
                badSrc = themePkgs.runCommand "bad-theme-directive" { } ''
                  mkdir -p $out
                  cat > $out/theme.conf << 'CONF'
                  scanfor internal
                  CONF
                '';
              in
              refusedBuild "security-rejects-unknown-directive" (themePkgs.mkRefindTheme {
                name = "test-directive";
                src = badSrc;
              }) "SECURITY: unknown directive in theme.conf";

            security-rejects-include =
              let
                badSrc = themePkgs.runCommand "bad-theme-include" { } ''
                  mkdir -p $out
                  cat > $out/theme.conf << 'CONF'
                  include /evil/config.conf
                  CONF
                '';
              in
              refusedBuild "security-rejects-include" (themePkgs.mkRefindTheme {
                name = "test-include";
                src = badSrc;
              }) "SECURITY: unknown directive in theme.conf";

            security-rejects-path-traversal =
              let
                badSrc = themePkgs.runCommand "bad-theme-traversal" { } ''
                  mkdir -p $out
                  cat > $out/theme.conf << 'CONF'
                  banner ../../evil.png
                  CONF
                '';
              in
              refusedBuild "security-rejects-path-traversal" (themePkgs.mkRefindTheme {
                name = "test-traversal";
                src = badSrc;
              }) "SECURITY: path traversal in directive value";

            security-rejects-symlink =
              let
                badSrc = themePkgs.runCommand "bad-theme-symlink" { } ''
                  mkdir -p $out
                  touch $out/real.png
                  ln -s $out/real.png $out/evil.png
                  cat > $out/theme.conf << 'CONF'
                  ${validConf}
                  CONF
                '';
              in
              refusedBuild "security-rejects-symlink" (themePkgs.mkRefindTheme {
                name = "test-symlink";
                src = badSrc;
              }) "SECURITY: symlink in theme";
          };
        };
    };
}
