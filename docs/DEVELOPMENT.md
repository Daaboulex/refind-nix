# Development

## What is packaged

| | |
|---|---|
| Project | Packages [rEFInd](http://refind.sourceforge.net/) from its SourceForge release with the derivation nixpkgs carried until it removed it, extends the rEFInd installer nixpkgs carried (`nixos/modules/system/boot/loader/refind/refind-install.py`), installs that rEFInd, and packages the themes [EvanPurkhiser/rEFInd-minimal](https://github.com/EvanPurkhiser/rEFInd-minimal) and [bobafetthotmail/refind-theme-regular](https://github.com/bobafetthotmail/refind-theme-regular) |
| License | See the License section of the [README](../README.md) |
| Tracked | The `master` branch of rEFInd's repository on SourceForge. The two themes are pinned to fixed revisions and not tracked |

rEFInd moves only when its `version` and `hash` are changed in
`refind/package.nix`, and a theme only when its `rev` and `hash` are changed in
`themes/minimal.nix` or `themes/regular.nix`. The Update workflow changes none
of them: it compares rEFInd's `master` with the commit in
`upstream-version.json` and opens an issue when there is something new to look
at. Whoever has looked writes the new commit into that file.

The flake follows the `nixos-unstable` branch of nixpkgs,
and the module builds rEFInd from `refind/package.nix` against whatever
nixpkgs the consumer passes in, with or without the overlay.

## Layout

- `module.nix` declares every option under `boot.refind` with its type,
  default and description, and wires the installer into the system.
- `installer/refind-install.py` is the installer that runs at
  `nixos-rebuild switch`.
- `refind/` holds the rEFInd derivation ported from nixpkgs and the patches it
  applies, kept byte for byte as nixpkgs had them.
- `lib/mkRefindTheme.nix` builds a theme and runs the 12 security checks.
- `themes/` holds the two packaged themes.
- `overlay.nix` exposes `refind`, `mkRefindTheme`, `refind-themes`,
  `refind-theme-minimal` and `refind-theme-regular`.

The flake exports `nixosModules.default`, `overlays.default` and, per system,
`packages.refind`, `packages.refind-theme-minimal`,
`packages.refind-theme-regular` and `packages.default`, which is the minimal
theme.

## Checks

```bash
nix flake check --no-eval-cache
```

The checks are declared in `flake.nix`: eval tests, assertion tests and
security unit tests. The standard also builds every package as a check, so
`nix flake check` builds rEFInd.

- `refind-version-and-source` proves the packaged rEFInd is the release and
  source ported from nixpkgs.
- `module-eval-*` evaluate a whole system with the module. `everyOption` in
  `flake.nix` sets every option once, for rEFInd in front of systemd-boot.
  `ukiNative` is the case beside an external installer, which excludes the
  first. A new option is added to `everyOption`.
- `eval-*` evaluate a system with the module and read the result, several of
  them from the installer's own JSON config rather than from the option tree.
  `eval-all-options` fails on an option the module declares and `everyOption`
  does not set, and on a value that does not reach the installer.
- `assert-*` prove a conflicting configuration is refused and a valid one is
  accepted.
- `wiring-chains-after-external-installer` proves the chained install script
  calls both the external installer and the rEFInd one, and aborts when either
  fails.
- `theme-*` prove the packaged themes point at the deployed `themes/active`
  directory, and that the regular theme ships the files its `theme.conf` names.
- `installer-entry-paths-resolve-from-esp-root` runs the installer's entry
  generation against a made-up ESP.
- `vm-boot`, on x86_64, installs rEFInd on the disk of a virtual machine and
  boots through it. It then installs a new generation, rolls back, and sets
  `defaultSelection`, with a restart after each to see which system starts. Last
  rEFInd starts a kernel it can only read with its ext4 driver. On aarch64 start
  it by name on a machine with KVM:
  `nix build -L .#vm.boot`.
- `security-rejects-*` each build a bad theme and expect `mkRefindTheme` to
  fail.
- `no-old-option-path` proves no tracked file names the old option path
  outside the README's section on moving to `boot.refind`.

No check covers `allowCoexistWithSystemdBoot`, lanzaboote or Secure Boot in a
running machine.

## Tooling and CI

The dev shell and the hooks come from `inputs.std.flakeModules.base`, the
nix-packaging-standard. `.envrc` loads the flake through direnv. Run
`direnv allow` once per clone.

`.github/workflows/ci.yml` runs the standard's `package-ci.yml` on every push
to `main` or `master`, on every pull request and on demand.
`.github/workflows/maintenance.yml` runs the standard's
`package-maintenance.yml` on a schedule.
