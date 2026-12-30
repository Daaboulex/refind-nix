#!@python3@/bin/python3 -B
#
# refind-install.py - extended nixpkgs rEFInd installer.
# Base: nixpkgs/nixos/modules/system/boot/loader/refind/refind-install.py
# Extensions: theme deployment, dont_scan_dirs, #452075 fix, #453812 fix, orphan scan,
# sbctl signing (fail-closed), UKI-native mode, NVRAM opt-out, vars/ preservation.

import contextlib
import ctypes
import ctypes.util
import fcntl
import glob
import json
import os
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from typing import Any

import psutil

SUBPROCESS_TIMEOUT = 30

# Hardcoded in nixpkgs' systemd-boot module, not an option there.
SYSTEMD_BOOT_NIXOS_DIR = "/EFI/nixos"

MANAGED_SUBDIRS = ("kernels", "themes", "icons", "fonts")

libc_name = ctypes.util.find_library("c")
if not libc_name:
    libc_name = "libc.so.6"
libc = ctypes.CDLL(libc_name, use_errno=True)

refind_dir = None
install_config = None


def load_config() -> dict:
    try:
        with open("@configPath@") as f:
            return json.load(f)
    except (OSError, json.JSONDecodeError) as e:
        print(f"refind-install: failed to load config: {e}", file=sys.stderr)
        sys.exit(1)


def config(*path: str) -> Any | None:
    result = install_config
    try:
        for component in path:
            result = result[component]
    except KeyError:
        raise KeyError(f"refind config missing key: {'.'.join(path)}") from None
    return result


def sanitize_refind_value(s: str) -> str:
    """Remove characters that break rEFInd config syntax (no escape mechanism exists)."""
    return s.replace('"', "").replace("\n", "").replace("\r", "")


def get_system_path(
    profile: str = "system", gen: int | None = None, spec: str | None = None
) -> str:
    basename = f"{profile}-{gen}-link" if gen is not None else profile
    profiles_dir = "/nix/var/nix/profiles"
    if profile == "system":
        result = os.path.join(profiles_dir, basename)
    else:
        result = os.path.join(profiles_dir, "system-profiles", basename)

    if spec is not None:
        result = os.path.join(result, "specialisation", spec)

    return result


def get_profiles() -> list[str]:
    profiles_dir = "/nix/var/nix/profiles/system-profiles/"
    dirs = os.listdir(profiles_dir) if os.path.isdir(profiles_dir) else []
    return [path for path in dirs if not path.endswith("-link")]


def get_gens(profile: str = "system") -> list[int]:
    nix_env = os.path.join(config("nixPath"), "bin", "nix-env")
    output = subprocess.check_output(
        [
            nix_env,
            "--list-generations",
            "-p",
            get_system_path(profile),
            "--option",
            "build-users-group",
            "",
        ],
        universal_newlines=True,
        timeout=SUBPROCESS_TIMEOUT,
    )

    gen_lines = output.splitlines()
    gen_nums = [int(line.split()[0]) for line in gen_lines]

    max_gens = config("maxGenerations")
    if max_gens > 0:
        return gen_nums[-max_gens:]
    return gen_nums


paths = {}


def esp_uri(dest_path: str) -> str:
    """rEFInd resolves a menuentry path from the volume root, never from its own directory."""
    relative = os.path.relpath(dest_path, config("efiMountPoint"))
    if relative.startswith(os.pardir):
        raise RuntimeError(f"refind-install: {dest_path} is outside the ESP")
    return "/" + relative.replace(os.sep, "/")


def verify_generated_paths(entries: str, efi_mount: str) -> None:
    """Fail before writing: rEFInd reads these from the ESP root, so they must exist there."""
    missing = []
    for line in entries.splitlines():
        stripped = line.strip()
        for keyword in ("loader ", "initrd "):
            if not stripped.startswith(keyword):
                continue
            value = stripped[len(keyword) :].strip()
            target = os.path.join(efi_mount, value.replace("\\", "/").lstrip("/"))
            if not os.path.isfile(target):
                missing.append(f"  {stripped}  ->  {target}")
    if missing:
        raise RuntimeError(
            "refind-install: generated boot entries name files that do not exist at "
            "the ESP root, so rEFInd would fail with 'Not Found':\n"
            + "\n".join(missing)
        )


def systemd_boot_uri(store_path: str) -> str:
    """The ESP path nixpkgs' systemd-boot builder gives this store file (its boot_path())."""
    store_dir = str(config("storeDir"))
    resolved = os.path.realpath(store_path)
    relative = os.path.relpath(resolved, store_dir)
    if relative.startswith(os.pardir) or os.path.isabs(relative):
        raise RuntimeError(
            f"refind-install: {store_path} is not under {store_dir}, so systemd-boot "
            "did not copy it to the ESP and its entry cannot point there"
        )
    suffix = os.path.basename(resolved)
    store_subdir = relative.split(os.sep)[0]
    name = f"{suffix}.efi" if suffix == store_subdir else f"{store_subdir}-{suffix}.efi"
    return f"{SYSTEMD_BOOT_NIXOS_DIR}/{name}"


def get_copied_path_uri(path: str, target: str) -> str:
    package_id = os.path.basename(os.path.dirname(path))
    suffix = os.path.basename(path)
    dest_file = f"{package_id}-{suffix}"
    dest_path = os.path.join(refind_dir, target, dest_file)

    if not os.path.exists(dest_path):
        copy_file(path, dest_path)
    else:
        paths[dest_path] = True

    return esp_uri(dest_path)


def get_kernel_uri(kernel_path: str) -> str:
    if config("shareSystemdBootKernels"):
        return systemd_boot_uri(kernel_path)
    return get_copied_path_uri(kernel_path, "kernels")


def get_kernel_dest_path(kernel_path: str) -> str:
    package_id = os.path.basename(os.path.dirname(kernel_path))
    suffix = os.path.basename(kernel_path)
    return os.path.join(refind_dir, "kernels", f"{package_id}-{suffix}")


def get_icon_uri(icon: str) -> str:
    relative = os.path.relpath(icon, str(config("storeDir")))
    if relative.startswith(os.pardir):
        return icon
    dest_path = os.path.join(refind_dir, "icons", relative.replace(os.sep, "-"))
    copy_file(icon, dest_path)
    return esp_uri(dest_path)


@dataclass
class BootSpec:
    system: str
    init: str
    kernel: str
    kernelParams: list[str]
    label: str
    toplevel: str
    specialisations: dict[str, "BootSpec"]
    initrd: str | None = None
    initrdSecrets: str | None = None


def bootjson_to_bootspec(bootjson: dict) -> BootSpec:
    specialisations = bootjson.get("org.nixos.specialisation.v1", {})
    specialisations = {k: bootjson_to_bootspec(v) for k, v in specialisations.items()}
    return BootSpec(
        **bootjson["org.nixos.bootspec.v1"],
        specialisations=specialisations,
    )


def entry_lines(bootspec: BootSpec, indent: str) -> str | None:
    lines = indent + "loader " + get_kernel_uri(bootspec.kernel) + "\n"

    if bootspec.initrd:
        if bootspec.initrdSecrets:
            if not bootspec.initrdSecrets.startswith("/nix/store/"):
                print(
                    f"error: initrdSecrets path outside Nix store: {bootspec.initrdSecrets}",
                    file=sys.stderr,
                )
                return None
            initrd_dest = get_kernel_dest_path(bootspec.initrd)
            copy_file(bootspec.initrd, initrd_dest)
            try:
                subprocess.check_output(
                    [bootspec.initrdSecrets, initrd_dest],
                    stderr=subprocess.STDOUT,
                    timeout=SUBPROCESS_TIMEOUT,
                )
            except subprocess.CalledProcessError as e:
                print(
                    f"warning: initrdSecrets {bootspec.initrdSecrets} exited {e.returncode}, "
                    f"so the entry for {bootspec.kernel} is left out: "
                    f"{e.output.decode(errors='replace').strip()}",
                    file=sys.stderr,
                )
                return None
            initrd_uri = esp_uri(initrd_dest)
        else:
            initrd_uri = get_kernel_uri(bootspec.initrd)
        lines += indent + "initrd " + initrd_uri + "\n"

    safe_init = sanitize_refind_value(bootspec.init)
    safe_params = [sanitize_refind_value(p) for p in bootspec.kernelParams]
    lines += (
        indent
        + 'options "'
        + " ".join(["init=" + safe_init, *safe_params]).strip()
        + '"\n'
    )
    return lines


def config_entry(is_sub: bool, bootspec: BootSpec, label: str) -> str:
    label = sanitize_refind_value(label)
    outer = "  " if is_sub else ""
    body = entry_lines(bootspec, outer + "  ")
    if body is None:
        return ""
    keyword = "submenuentry" if is_sub else "menuentry"
    return f'{outer}{keyword} "{label}" {{\n{body}{outer}}}\n'


def generation_title(profile: str, gen: int) -> str:
    """rEFInd selects by a part of the title, and the bracket keeps generation 2 apart from 20."""
    group = "default profile" if profile == "system" else f"profile '{profile}'"
    return sanitize_refind_value(f"NixOS {group} (Generation {gen})")


def installed_title(profiles: list[tuple[str, list[int]]], toplevel: str) -> str | None:
    """The menu title of the generation this run installs, or None when none of the listed is it."""
    wanted = os.path.realpath(toplevel)
    for profile, gens in profiles:
        for gen in reversed(gens):
            system = get_system_path(profile, gen)
            specialisations = glob.glob(os.path.join(system, "specialisation", "*"))
            if wanted in map(os.path.realpath, [system, *specialisations]):
                return generation_title(profile, gen)
    return None


def generate_config_entry(profile: str, gen: int) -> str:
    boot_json_path = os.path.join(get_system_path(profile, gen), "boot.json")

    if not os.path.exists(boot_json_path):
        print(f"warning: generation {gen} has no boot.json, skipping")
        return ""

    with open(boot_json_path) as f:
        boot_json = json.load(f)
    boot_spec = bootjson_to_bootspec(boot_json)

    specialisation_list = list(boot_spec.specialisations.items())
    entry = ""

    if len(specialisation_list) > 0:
        default_lines = entry_lines(boot_spec, "  ")
        if default_lines is None:
            print(f"warning: default entry for generation {gen} failed, skipping")
            return ""

        spec_entries = ""
        for spec, spec_boot_spec in specialisation_list:
            spec_entries += config_entry(True, spec_boot_spec, spec)

        entry += f'menuentry "{generation_title(profile, gen)}" {{\n'
        entry += default_lines
        entry += spec_entries
        entry += "}\n"
    else:
        entry = config_entry(False, boot_spec, generation_title(profile, gen))
    return entry


def generate_extra_entries() -> str:
    entries = config("extraEntries")
    result = ""
    for entry in entries:
        if entry.get("disabled", False):
            continue
        name = sanitize_refind_value(entry["name"])
        result += f'menuentry "{name}" {{\n'
        result += f"  loader {sanitize_refind_value(entry['loader'])}\n"
        if entry.get("volume"):
            result += f"  volume {sanitize_refind_value(entry['volume'])}\n"
        if entry.get("icon"):
            result += f"  icon {sanitize_refind_value(get_icon_uri(entry['icon']))}\n"
        if entry.get("ostype"):
            result += f"  ostype {sanitize_refind_value(entry['ostype'])}\n"
        if entry.get("graphics") is not None:
            result += f"  graphics {'on' if entry['graphics'] else 'off'}\n"
        if entry.get("initrd"):
            result += f"  initrd {sanitize_refind_value(entry['initrd'])}\n"
        if entry.get("options"):
            result += f'  options "{sanitize_refind_value(entry["options"])}"\n'
        for sub in entry.get("subEntries", []):
            if sub.get("disabled", False):
                continue
            sub_name = sanitize_refind_value(sub["name"])
            result += f'  submenuentry "{sub_name}" {{\n'
            if sub.get("loader"):
                result += f"    loader {sanitize_refind_value(sub['loader'])}\n"
            if sub.get("volume"):
                result += f"    volume {sanitize_refind_value(sub['volume'])}\n"
            if sub.get("graphics") is not None:
                result += f"    graphics {'on' if sub['graphics'] else 'off'}\n"
            if sub.get("initrd"):
                result += f"    initrd {sanitize_refind_value(sub['initrd'])}\n"
            if sub.get("options"):
                result += f'    options "{sanitize_refind_value(sub["options"])}"\n'
            result += "  }\n"
        result += "}\n\n"
    return result


def sbctl_sign(path: str) -> None:
    sign = config("sign")
    sbctl = os.path.join(str(sign["sbctlPath"]), "bin", "sbctl")
    subprocess.check_output(
        [sbctl, "--config", str(sign["configFile"]), "sign", "-s", path],
        stderr=subprocess.STDOUT,
        universal_newlines=True,
        timeout=SUBPROCESS_TIMEOUT,
    )


def check_signing_prerequisites() -> None:
    sign = config("sign")
    if sign is None:
        return
    sbctl = os.path.join(str(sign["sbctlPath"]), "bin", "sbctl")
    if not os.access(sbctl, os.X_OK):
        raise RuntimeError(
            f"refind-install: signing enabled but sbctl is not executable: {sbctl}"
        )
    for relative in ("keys/db/db.key", "keys/db/db.pem", "GUID"):
        required = os.path.join(str(sign["pkiBundle"]), relative)
        if not os.path.exists(required):
            raise RuntimeError(
                f"refind-install: signing enabled but the sbctl PKI is incomplete: {required} is missing"
            )


def find_partuuid(part_device: str) -> str | None:
    by_partuuid = "/dev/disk/by-partuuid"
    if not os.path.isdir(by_partuuid):
        return None
    target = os.path.realpath(part_device)
    for name in os.listdir(by_partuuid):
        if os.path.realpath(os.path.join(by_partuuid, name)) == target:
            return name
    return None


def find_disk_device(part: str) -> str:
    part = os.path.realpath(part)
    part = part.removeprefix("/dev/")
    disk = os.path.realpath(os.path.join("/sys", "class", "block", part))
    disk = os.path.dirname(disk)
    return os.path.join("/dev", os.path.basename(disk))


def find_mounted_device(path: str) -> str:
    path = os.path.abspath(path)

    while not os.path.ismount(path):
        path = os.path.dirname(path)

    devices = [x for x in psutil.disk_partitions() if x.mountpoint == path]

    if len(devices) != 1:
        raise RuntimeError(
            f"Expected 1 device at {path}, found {len(devices)}: "
            f"{[d.device for d in devices]}"
        )
    return devices[0].device


def fsync_directory(path: str) -> None:
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def copy_file(from_path: str, to_path: str, sign: bool = False):
    dirname = os.path.dirname(to_path)

    if not os.path.exists(dirname):
        os.makedirs(dirname)

    shutil.copyfile(from_path, to_path + ".tmp")
    fd = os.open(to_path + ".tmp", os.O_RDONLY)
    os.fsync(fd)
    os.close(fd)
    os.rename(to_path + ".tmp", to_path)
    fsync_directory(dirname)

    if sign:
        sbctl_sign(to_path)

    paths[to_path] = True


def prune_empty_managed_dirs(directory: str) -> None:
    """A directory this installer stopped filling is state: leave no trace of it."""
    for subdir in MANAGED_SUBDIRS:
        scan_dir = os.path.join(directory, subdir)
        if not os.path.isdir(scan_dir):
            continue
        for dirpath, _, _ in os.walk(scan_dir, topdown=False):
            if not os.listdir(dirpath):
                os.rmdir(dirpath)


def install_stock_assets() -> None:
    """rEFInd forces textonly when no icons directory sits beside its binary."""
    for name in ("icons", "fonts"):
        source = os.path.join(str(config("refindPath")), "share", "refind", name)
        if not os.path.isdir(source):
            continue
        dest = os.path.join(refind_dir, name)
        shutil.copytree(source, dest, dirs_exist_ok=True, copy_function=shutil.copyfile)
        for dirpath, _, filenames in os.walk(dest):
            for f in filenames:
                paths[os.path.join(dirpath, f)] = True
        fsync_directory(dest)


def install_drivers_and_tools(platform_file: str) -> None:
    """platform_file is the end every rEFInd binary of this platform shares, such as x64.efi."""
    platform = platform_file.removesuffix(".efi")
    stock = os.path.join(str(config("refindPath")), "share", "refind")
    sign = config("sign") is not None

    drivers = config("fileSystemDrivers")
    if drivers is not None:
        dest = os.path.join(refind_dir, f"drivers_{platform}")
        if os.path.isdir(dest):
            for name in os.listdir(dest):
                paths.setdefault(os.path.join(dest, name), False)
        for driver in drivers:
            name = f"{driver}_{platform_file}"
            copy_file(
                os.path.join(stock, f"drivers_{platform}", name),
                os.path.join(dest, name),
                sign=sign,
            )

    gptsync = f"gptsync_{platform_file}"
    dest = os.path.join(refind_dir, "tools", gptsync)
    if "gptsync" in config("showTools"):
        copy_file(os.path.join(stock, f"tools_{platform}", gptsync), dest, sign=sign)
    elif os.path.exists(dest):
        paths.setdefault(dest, False)


def validate_theme(theme_dir: str) -> None:
    """Runtime safety checks for themes not built with mkRefindTheme."""
    for dirpath, _, filenames in os.walk(theme_dir):
        for f in filenames:
            full = os.path.join(dirpath, f)
            if os.path.islink(full):
                raise RuntimeError(f"theme contains symlink: {full}")
            lower = f.lower()
            if lower.endswith(".efi"):
                raise RuntimeError(f"theme contains EFI file: {full}")
            if lower.endswith((".jpg", ".jpeg", ".icns")):
                raise RuntimeError(f"theme contains JPEG/ICNS (use PNG): {full}")
            try:
                with open(full, "rb") as fh:
                    head = fh.read(2)
            except OSError as e:
                raise RuntimeError(
                    f"theme file unreadable, cannot check for PE binary: {full}"
                ) from e
            if head == b"MZ":
                raise RuntimeError(f"theme contains PE binary: {full}")
            if os.path.getsize(full) > 5 * 1024 * 1024:
                raise RuntimeError(f"theme file exceeds 5MB: {full}")


def strip_theme_ui_directives(theme_conf: str) -> None:
    """rEFInd ORs hideui flags, so a theme's own hideui could never be overridden."""
    if not os.path.isfile(theme_conf):
        return
    with open(theme_conf, "rb") as handle:
        lines = handle.read().splitlines()
    kept = [
        line
        for line in lines
        if not re.match(rb"\s*(hideui|showtools)\b", line, re.IGNORECASE)
    ]
    if len(kept) == len(lines):
        return
    with open(theme_conf, "wb") as handle:
        handle.write(b"\n".join(kept) + b"\n")


def install_theme(theme_store_path: str) -> None:
    validate_theme(theme_store_path)
    themes_dir = os.path.join(refind_dir, "themes")
    active_dir = os.path.join(themes_dir, "active")
    active_new = os.path.join(themes_dir, "active.new")
    active_old = os.path.join(themes_dir, "active.old")

    if not os.path.exists(themes_dir):
        os.makedirs(themes_dir)

    if os.path.exists(active_new):
        shutil.rmtree(active_new)

    shutil.copytree(theme_store_path, active_new)
    strip_theme_ui_directives(os.path.join(active_new, "theme.conf"))

    for dirpath, _, filenames in os.walk(active_new):
        for f in filenames:
            paths[os.path.join(dirpath, f)] = True

    # Safe swap: old->backup, new->active, then cleanup backup
    if os.path.exists(active_old):
        shutil.rmtree(active_old)

    if os.path.exists(active_dir):
        os.rename(active_dir, active_old)

    os.rename(active_new, active_dir)
    fsync_directory(themes_dir)

    if os.path.exists(active_old):
        shutil.rmtree(active_old)

    for dirpath, _, filenames in os.walk(active_dir):
        for f in filenames:
            paths[os.path.join(dirpath, f)] = True


def validate_path_within(dest: str, base: str) -> None:
    dest = os.path.normpath(dest)
    base = os.path.normpath(base)
    if not (dest.startswith(base + os.sep) or dest == base):
        raise RuntimeError(f"path escapes target directory: {dest} is outside {base}")


def install_bootloader(toplevel: str) -> None:
    global refind_dir

    efi_mount = str(config("efiMountPoint"))
    if not os.path.ismount(efi_mount):
        if config("graceful"):
            print(
                f"warning: ESP not mounted at {efi_mount}, skipping installation",
                file=sys.stderr,
            )
            return
        raise RuntimeError(f"ESP not mounted at {efi_mount}")

    check_signing_prerequisites()

    # Exclusive lock prevents concurrent installs from corrupting ESP
    lock_path = os.path.join(efi_mount, ".refind-install.lock")
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR)
    fcntl.flock(lock_fd, fcntl.LOCK_EX)

    # FIX #452075: use same base dir for both efiRemovable and normal mode
    if config("efiRemovable"):
        refind_dir = os.path.join(efi_mount, "efi", "boot")
    else:
        refind_dir = os.path.join(efi_mount, "efi", "refind")

    if not os.path.exists(refind_dir):
        os.makedirs(refind_dir)
    else:
        # vars/ holds rEFInd's own runtime state (PreviousBoot, hidden tags
        # when use_nvram is false) - never swept.
        for dir, dirs, files in os.walk(refind_dir, topdown=True):
            if os.path.abspath(dir) == os.path.abspath(refind_dir):
                dirs[:] = [d for d in dirs if d != "vars"]
            for file in files:
                paths[os.path.join(dir, file)] = False

    kernels_dir = os.path.join(refind_dir, "kernels")
    if os.path.exists(kernels_dir):
        for dir, _dirs, files in os.walk(kernels_dir, topdown=True):
            for file in files:
                paths[os.path.join(dir, file)] = False

    if config("generateNixosEntries"):
        profiles = [("system", get_gens())]
        for profile in get_profiles():
            profiles += [(profile, get_gens(profile))]
    else:
        profiles = []

    timeout = config("timeout")

    install_stock_assets()

    theme = config("theme")
    if theme:
        install_theme(theme)

    extra_config = str(config("extraConfig")).strip()
    config_file = "# refind.conf - generated by refind-nix\n"

    # why: rEFInd takes the last default_selection, so extraConfig and defaultSelection win over this one
    installed = installed_title(profiles, toplevel)
    if installed:
        config_file += f'default_selection "{installed}"\n'
    elif profiles:
        print(
            f"warning: {toplevel} is none of the generations in the menu, so rEFInd starts "
            "what it started last; boot.refind.maxGenerations limits how many are listed",
            file=sys.stderr,
        )

    if extra_config:
        config_file += extra_config + "\n\n"

    # Theme include BEFORE module directives - theme provides defaults, options override
    if theme:
        config_file += "include themes/active/theme.conf\n\n"

    config_file += f"timeout {timeout}\n"

    resolution = config("resolution")
    if resolution:
        config_file += f"resolution {sanitize_refind_value(resolution)}\n"

    banner_scale = config("bannerScale")
    if banner_scale:
        config_file += f"banner_scale {banner_scale}\n"

    text_only = config("textOnly")
    if text_only:
        config_file += "textonly true\n"

    hide_ui = config("hideUI")
    if hide_ui:
        config_file += f"hideui {','.join(hide_ui)}\n"

    show_tools = config("showTools")
    if show_tools:
        config_file += f"showtools {','.join(show_tools)}\n"
        if "gptsync" in show_tools:
            tools = os.path.relpath(os.path.join(refind_dir, "tools"), efi_mount)
            config_file += f"also_scan_tool_dirs {tools}\n"

    scanfor = config("scanfor")
    if scanfor:
        config_file += f"scanfor {','.join(scanfor)}\n"

    use_graphics_for = config("useGraphicsFor")
    if use_graphics_for:
        config_file += f"use_graphics_for {','.join(use_graphics_for)}\n"

    if config("enableMouse"):
        config_file += "enable_mouse\n"

    if config("enableTouch"):
        config_file += "enable_touch\n"

    dont_scan_dirs = list(config("dontScanDirs")) + list(config("extraDontScanDirs"))
    if dont_scan_dirs:
        config_file += f"dont_scan_dirs +,{','.join(dont_scan_dirs)}\n"

    default_selection = config("defaultSelection")
    if default_selection:
        config_file += (
            f'default_selection "{sanitize_refind_value(default_selection)}"\n'
        )

    config_file += "\n# NixOS boot entries start here\n"

    generated_entries = ""
    for profile, gens in profiles:
        for gen in sorted(gens, key=lambda x: x, reverse=True):
            generated_entries += generate_config_entry(profile, gen)

    config_file += generated_entries
    config_file += "\n# NixOS boot entries end here\n"

    extra = generate_extra_entries()
    if extra:
        config_file += "\n# Manual boot entries\n"
        config_file += extra

    verify_generated_paths(generated_entries, efi_mount)

    config_file_path = os.path.join(refind_dir, "refind.conf")
    config_content = config_file.strip()

    try:
        config_bytes = config_content.encode("ascii")
    except UnicodeEncodeError as e:
        context = config_content[max(0, e.start - 40) : e.start + 40]
        raise RuntimeError(
            "refind-install: refind.conf must be ASCII; rEFInd widens config bytes "
            f"straight to UTF-16 and would render this as garbage: {context!r}"
        ) from None

    with open(f"{config_file_path}.tmp", "wb") as file:
        file.truncate()
        file.write(config_bytes)
        file.flush()
        os.fsync(file.fileno())
    os.rename(f"{config_file_path}.tmp", config_file_path)
    fsync_directory(os.path.dirname(config_file_path))

    paths[config_file_path] = True

    for dest_rel, source_path in config("additionalFiles").items():
        dest_path = os.path.normpath(os.path.join(refind_dir, dest_rel))
        validate_path_within(dest_path, refind_dir)
        copy_file(
            source_path,
            dest_path,
            sign=config("sign") is not None and dest_path.lower().endswith(".efi"),
        )

    cpu_family = config("hostArchitecture", "family")
    if cpu_family == "x86":
        if config("hostArchitecture", "bits") == 32:
            boot_file = "BOOTIA32.EFI"
            efi_file = "refind_ia32.efi"
        elif config("hostArchitecture", "bits") == 64:
            boot_file = "BOOTX64.EFI"
            efi_file = "refind_x64.efi"
        else:
            raise Exception(
                f"Unsupported x86 variant: {config('hostArchitecture', 'bits')} bits"
            )
    elif cpu_family == "arm":
        if (
            config("hostArchitecture", "arch") == "armv8-a"
            and config("hostArchitecture", "bits") == 64
        ):
            boot_file = "BOOTAA64.EFI"
            efi_file = "refind_aa64.efi"
        else:
            raise Exception(
                f"Unsupported CPU arch: {config('hostArchitecture', 'arch')}"
            )
    else:
        raise Exception(f"Unsupported CPU family: {cpu_family}")

    efi_path = os.path.join(config("refindPath"), "share", "refind", efi_file)
    # FIX #452075: EFI binary goes in same dir as config
    dest_path = os.path.join(
        refind_dir, boot_file if config("efiRemovable") else efi_file
    )

    copy_file(efi_path, dest_path, sign=config("sign") is not None)
    install_drivers_and_tools(efi_file.removeprefix("refind_"))

    manage_nvram = config("manageNvram")

    if not config("efiRemovable"):
        if not manage_nvram:
            print(
                f"note: manageNvram is false - the NVRAM entry for \\efi\\refind\\{efi_file} "
                "is not created or updated by this installer."
            )
        elif not config("canTouchEfiVariables"):
            print(
                "warning: canTouchEfiVariables is false and efiInstallAsRemovable is false.\n"
                "  The system may be unbootable without a NVRAM entry or fallback bootloader.",
                file=sys.stderr,
            )

    if manage_nvram and config("canTouchEfiVariables"):
        if config("efiRemovable"):
            print(
                "note: efiInstallAsRemovable is true, no need to add EFI NVRAM entry."
            )
        else:
            efibootmgr = os.path.join(
                str(config("efiBootMgrPath")), "bin", "efibootmgr"
            )
            efi_partition = find_mounted_device(str(config("efiMountPoint")))
            efi_disk = find_disk_device(efi_partition)
            partition_num = efi_partition.removeprefix(efi_disk).removeprefix("p")

            try:
                efibootmgr_output = subprocess.check_output(
                    [efibootmgr, "-v"],
                    stderr=subprocess.STDOUT,
                    universal_newlines=True,
                    timeout=SUBPROCESS_TIMEOUT,
                )
            except subprocess.CalledProcessError as e:
                print(
                    f"error: efibootmgr failed: {e.output}\n"
                    "  Consider setting efiInstallAsRemovable = true",
                    file=sys.stderr,
                )
                raise

            # An entry is ours to replace only when it points at THIS ESP -
            # a same-label entry on another disk is someone else's boot path.
            esp_partuuid = find_partuuid(efi_partition)
            refind_boot_entry = None
            foreign_entries = []
            for line in efibootmgr_output.splitlines():
                entry = re.match(r"Boot([0-9a-fA-F]{4})\*?\s+rEFInd\b", line)
                if not entry:
                    continue
                if esp_partuuid is not None and esp_partuuid.lower() in line.lower():
                    if refind_boot_entry is None:
                        refind_boot_entry = entry.group(1)
                else:
                    foreign_entries.append(entry.group(1))

            if foreign_entries:
                print(
                    "note: rEFInd boot entries not on this ESP are left untouched: "
                    + ", ".join(foreign_entries)
                )

            if refind_boot_entry:
                boot_order_matches = re.findall(
                    r"BootOrder: ((?:[0-9a-fA-F]{4},?)*)", efibootmgr_output
                )
                boot_order = boot_order_matches[0] if boot_order_matches else None

                # Create new entry first - old entry remains as fallback if this fails
                create_output = subprocess.check_output(
                    [
                        efibootmgr,
                        "-c",
                        "-d",
                        efi_disk,
                        "-p",
                        partition_num,
                        "-l",
                        f"\\efi\\refind\\{efi_file}",
                        "-L",
                        "rEFInd",
                    ],
                    stderr=subprocess.STDOUT,
                    universal_newlines=True,
                    timeout=SUBPROCESS_TIMEOUT,
                )

                new_matches = re.findall(
                    r"Boot([0-9a-fA-F]{4})\*? rEFInd", create_output
                )
                new_boot_num = new_matches[-1] if new_matches else None

                # Delete old entry (non-fatal - two entries is ugly but bootable)
                try:
                    subprocess.check_output(
                        [
                            efibootmgr,
                            "-b",
                            refind_boot_entry,
                            "-B",
                        ],
                        stderr=subprocess.STDOUT,
                        universal_newlines=True,
                        timeout=SUBPROCESS_TIMEOUT,
                    )
                except subprocess.CalledProcessError as e:
                    print(
                        f"warning: failed to remove old boot entry {refind_boot_entry}: {e.output}",
                        file=sys.stderr,
                    )

                # Restore boot order with new entry replacing old position
                if boot_order and new_boot_num:
                    new_boot_order = boot_order.replace(refind_boot_entry, new_boot_num)
                    try:
                        subprocess.check_output(
                            [
                                efibootmgr,
                                "-o",
                                new_boot_order,
                            ],
                            stderr=subprocess.STDOUT,
                            universal_newlines=True,
                            timeout=SUBPROCESS_TIMEOUT,
                        )
                    except subprocess.CalledProcessError as e:
                        print(
                            f"warning: failed to restore boot order: {e.output}",
                            file=sys.stderr,
                        )
            else:
                subprocess.check_output(
                    [
                        efibootmgr,
                        "-c",
                        "-d",
                        efi_disk,
                        "-p",
                        partition_num,
                        "-l",
                        f"\\efi\\refind\\{efi_file}",
                        "-L",
                        "rEFInd",
                    ],
                    stderr=subprocess.STDOUT,
                    universal_newlines=True,
                    timeout=SUBPROCESS_TIMEOUT,
                )

    print("removing unused boot files...")
    for path in list(paths.keys()):
        if not paths[path]:
            with contextlib.suppress(FileNotFoundError):
                os.remove(path)

    # Orphan scan restricted to managed subdirectories only
    for subdir in MANAGED_SUBDIRS:
        scan_dir = os.path.join(refind_dir, subdir)
        if not os.path.exists(scan_dir):
            continue
        for dirpath, _, filenames in os.walk(scan_dir):
            for f in filenames:
                full = os.path.join(dirpath, f)
                if full not in paths and not f.startswith("."):
                    print(f"removing orphaned file: {full}")
                    os.remove(full)

    prune_empty_managed_dirs(refind_dir)
    fsync_directory(refind_dir)


def main() -> None:
    global install_config
    install_config = load_config()

    try:
        install_bootloader(sys.argv[1])
    finally:
        try:
            fd = os.open(f"{config('efiMountPoint')}", os.O_RDONLY)
            try:
                rc = libc.syncfs(fd)
                if rc != 0:
                    errno = ctypes.get_errno()
                    print(
                        f"could not sync {config('efiMountPoint')}: {os.strerror(errno)}",
                        file=sys.stderr,
                    )
            finally:
                os.close(fd)
        except OSError as e:
            print(f"warning: syncfs failed: {e}", file=sys.stderr)


if __name__ == "__main__":
    main()
