# refind-nix

A NixOS module that installs and configures the rEFInd boot manager from typed
options. It is for a UEFI machine where you want rEFInd's settings, menu
entries and theme declared in your configuration. It carries rEFInd 0.14.2
itself, since nixpkgs removed its rEFInd package and module, and packages two
themes.

It supports x86_64 and aarch64 machines. The checks in this repository evaluate
the module, build both themes and run the installer's menu generation against a
made-up ESP. On x86_64 one also boots a virtual machine through rEFInd, installs
a new generation, rolls back, and looks at which system starts each time.

rEFInd's last release, 0.14.2, is from April 2024, and its repository sees a fix
now and then. This repository keeps that version building and installable for
machines that already rely on it; it does not develop the boot manager. For a
new setup, a boot loader nixpkgs maintains and tests, such as systemd-boot or
limine, is the safer start.
[Visor](https://github.com/IO-ZetZor/Visor-BootManager) is a newer graphical
boot manager that may be worth a look; it has not been tried here.

## Install

Add the flake:

```nix
inputs.refind-nix = {
  url = "github:Daaboulex/refind-nix";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

Then import the module and the overlay, and switch rEFInd on:

```nix
{ inputs, pkgs, ... }:
{
  imports = [ inputs.refind-nix.nixosModules.default ];
  nixpkgs.overlays = [ inputs.refind-nix.overlays.default ];

  boot.loader.systemd-boot.enable = false;
  boot.loader.efi.canTouchEfiVariables = true;

  boot.refind = {
    enable = true;
    theme = pkgs.refind-theme-minimal;
  };
}
```

The module installs the rEFInd this flake carries, built from your nixpkgs,
whether or not the overlay is applied. The overlay provides the themes, and the
same rEFInd as `pkgs.refind`.

The module refuses a configuration that also enables systemd-boot or GRUB, so
turn yours off. For GRUB that is `boot.loader.grub.enable = false`. On a
nixpkgs that still has its own rEFInd module, importing this one switches that
module off, even while `enable` is false.

## Moving to `boot.refind`

The options moved from `boot.loader.refind` to `boot.refind`. nixpkgs removed
its rEFInd package and module and now declares `boot.loader.refind` as a
removed option, which leaves no room for options below it, and only nixpkgs
could lift that. Rename the prefix in your configuration: every option keeps
its name and meaning below it, and a configuration still setting
`boot.loader.refind` fails to evaluate.

## Switching from another boot loader

Switching boot loaders is safe when done carefully:

1. Run `nixos-rebuild build`. It proves the configuration evaluates and builds,
   and changes nothing on disk.
2. Run `df -h /boot` and make sure the ESP has at least 100 MB free.
3. Run `sudo nixos-rebuild switch`. It installs rEFInd and updates NVRAM.
4. Reboot and verify.

With the configuration above rEFInd goes to `/EFI/refind` on the ESP. The
installer removes files only inside that directory, so your previous boot
loader's files stay as a fallback.

On Apple hardware set `efiInstallAsRemovable = true`. Apple firmware is
unreliable with custom NVRAM entries, and this installs rEFInd to the firmware
fallback path, `/EFI/boot`, which that firmware loads reliably. There it
replaces the fallback loader and removes the other files in that directory. It
cannot be combined with `boot.loader.efi.canTouchEfiVariables = true`.

## Options you are likely to set

| Under `boot.refind` | What it is for |
|---|---|
| `theme` | A theme directory in the Nix store, such as `pkgs.refind-theme-minimal` |
| `timeout` | Seconds the menu waits. Follows `boot.loader.timeout` unless set |
| `maxGenerations` | How many NixOS generations the menu lists. 50 unless set |
| `hideUI` | Interface elements to hide, such as `hints`, `arrows`, `label`, `badges` |
| `showTools` | Tools in the second row, such as `shutdown`, `reboot`, `firmware` |
| `fileSystemDrivers` | File systems to read, such as `ext4`, so that another Linux shows up |

Every option, with its type and default: [docs/OPTIONS.md](docs/OPTIONS.md).

## Other operating systems

rEFInd finds other operating systems on all drives by itself. For explicit
control, define the entries:

```nix
boot.refind.extraEntries = [
  {
    name = "Windows";
    loader = "\\EFI\\Microsoft\\Boot\\bootmgfw.efi";
    ostype = "Windows";
  }
];
```

## Themes

The overlay provides `pkgs.refind-theme-minimal` and
`pkgs.refind-theme-regular`. Package any other theme with `mkRefindTheme`:

```nix
boot.refind.theme = pkgs.mkRefindTheme {
  name = "my-theme";
  src = pkgs.fetchFromGitHub { owner = "..."; repo = "..."; rev = "..."; hash = "..."; };
  description = "My custom rEFInd theme";
};
```

The build runs 12 security checks on the theme and fails when one does not
pass. A theme that uses JPEG or ICNS images must convert them to PNG. A theme's
own `hideui` and `showtools` lines are dropped on the way to the ESP, because
those two are set through `hideUI` and `showTools`.

## Next to systemd-boot

`allowCoexistWithSystemdBoot` lets both boot loaders be enabled, and
`shareSystemdBootKernels` gives them one set of kernels on the ESP. See
[docs/DESIGN.md](docs/DESIGN.md#sharing-kernels-with-systemd-boot).

## Known limits

- Each NixOS generation copies a kernel (about 12 MB) and an initrd (25 to
  200 MB) to the ESP. With NVIDIA drivers the initrd is about 192 MB, so a
  500 MB ESP holds only 2 or 3 generations. Set `maxGenerations` accordingly.
- `extraConfig` bypasses all validation. Use it only for what no option covers.
- A sub-entry of `extraEntries` has no icon and no OS type of its own: rEFInd
  reads neither inside a submenu entry.

## When something does not work

If rEFInd fails, use your firmware's boot menu (F12, DEL, or Option/Alt on a
Mac) to select the old boot loader's entry.

## More

- [docs/DESIGN.md](docs/DESIGN.md): how it writes to the ESP, the theme checks
- [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md): what is packaged, the flake checks
- [SECURITY.md](SECURITY.md): how to report a vulnerability

## License

The packaging in this repository is MIT, see [LICENSE](LICENSE). `refind-theme-minimal` is MIT. `refind-theme-regular` ships the licences of its fonts, AGPL-3.0, OFL-1.1 and the Ubuntu Font Licence, and names none for its icons. rEFInd itself is GPL-3.0-or-later, as its derivation declares. That derivation, [refind/package.nix](refind/package.nix), was ported from [nixpkgs](https://github.com/NixOS/nixpkgs/tree/c589d36d2e568971ced3c50fd510f22e0d160e33/pkgs/by-name/re/refind), which is MIT.
