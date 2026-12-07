#!/bin/bash
# Validate this lab repo before handing it to Systems.
# Usage: tools/check.sh                        (run from anywhere inside the repo)
#        tools/check.sh --manifest <file>      also write the bundle manifest (JSON)
# Needs: bash, python3 >= 3.11 (for tomllib). Exits non-zero if anything is wrong.
#
# Problems are reported as ERROR (the check fails) or WARN (it still passes).
# What is checked:
#
# Module code and details
#   - MODULE_CODE in module.env looks like scc_253 or sccm_5550 (lower case).
#   - DEPLOY_TO is lab, vdi or both.
#   - Warning if START_DATE is not a YYYY-MM-DD date, or is already in the past.
#   - Once MODULE_CODE is no longer sccm_0000, no file name or contents still
#     contains sccm_0000 / SCCM_0000 (a half-finished rename). The READMEs,
#     tools/, .github/, images/ and dist/ are skipped.
#
# Scripts in bin/
#   - Every name is <module>_launch_<vm> or <module>_spice_<vm>, with no file
#     extension, and is executable.
#   - There is at least one <module>_launch_<vm> script.
#
# Launch scripts (bin/<module>_launch_<vm>)
#   - The filename is the VM name: bin/<module>_launch_<vm>, where <vm> uses
#     only lower-case letters, digits and underscores. The script reads VM_NAME from
#     its own filename, so it is not filled in by hand.
#   - The FILL IN block sets IMAGE, CPUS, MEMORY, QMP_PORT and SPICE_PORT,
#     none of them empty, and one network card: MAC and BRIDGE. A VM with more
#     than one network card uses numbered pairs instead (MAC1 and BRIDGE1,
#     MAC2 and BRIDGE2, ...). Each bridge may have an IP (BRIDGE_IP, BRIDGE1_IP,
#     ...) in CIDR form, e.g. 192.168.1.1/24.
#   - The script contains LAB_DIR="${LAB_DIR:-$HOME/.<module>}" so that, once
#     deployed, it finds the student's own copy of the images.
#   - IMAGE is a bare filename ending in .qcow2 (warning if it is not prefixed
#     <module>_<vm>.qcow2, matching the script name).
#   - EFIVARS, if set (a UEFI VM's writable variable store), is a bare filename
#     ending in .fd. It lives in images/ next to the image, goes to LUNA with it
#     and is deployed with it, so it is listed and checked like an image.
#   - MAC looks like 52:54:00:xx:xx:xx, and ports are numbers in 1025-65535.
#
# Uniqueness across all VMs
#   - No image filename is used by more than one VM.
#   - No MAC address is used more than once.
#   - No port is used more than once (QMP and SPICE ports together).
#   - A bridge used by several VMs has the same IP in every script that gives one.
#
# SPICE scripts (bin/<module>_spice_<vm>)
#   - Each has a matching bin/<module>_launch_<vm>, and its SPICE_PORT is the
#     same as that launch script's.
#
# sccvm configuration (sccvm/<module>.toml)
#   - It is the only file in sccvm/ and parses as TOML.
#   - Every launch script has an entry [vms.<module>_<vm>], and every entry
#     has a launch script.
#   - Each entry's script is $HOME/.<module>/bin/<module>_launch_<vm>, and its
#     spice_script, if set, is $HOME/.<module>/bin/<module>_spice_<vm>.
#   - For each entry:
#       name matches the table key;
#       module, if set, is the module code in upper case (sccvm takes the
#       module from the upper-cased filename);
#       script is present;
#       script and spice_script start with $HOME/.<module>/bin/ and point at a
#       file that exists in bin/.
#   - access_control windows have start and end as full timestamps with a
#     timezone (2026-02-16T09:00:00+00:00), with start before end. Windows
#     using override, force_unlock or force_lock are not checked.
#   - Warning if an access_control offset isn't UK time on that date
#     (+00:00 in GMT, +01:00 in BST), e.g. +00:00 for a date in July.
#   - module.actions use a valid mode (vm, spice, both, vm_with_kali_spice)
#     and only name VMs that exist.
#   - module.section_actions name a category that some VM actually uses, and
#     use a valid mode.
#   - Warning for any script in bin/ that the TOML never refers to, as
#     students would not see it.
#
# Images kept out of git
#   - No tracked file has an image or archive extension (.qcow2, .iso, .ova,
#     .vmdk, .xz, .zip, ...), which catches anything added with git add -f.
#
# Hand-off summary
#   - Lists every image filename the launch scripts refer to, i.e. exactly what
#     must be uploaded to LUNA, and whether each is present in images/ (with
#     its size).
#
# Manifest (--manifest <file>, used by tools/bundle.sh)
#   - Only written when there are no errors. Lists the module details, every VM,
#     the lab images, the assessment images grouped by access_control key, and
#     the bridges, for the Systems Ansible role to deploy from.
#
# Not checked: whether QEMU actually boots the image, whether the copy on LUNA
# matches the one in images/, or whether the QEMU hardware options are sensible.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

MANIFEST=""
while [ $# -gt 0 ]; do
	case "$1" in
		--manifest)
			MANIFEST="${2:?--manifest needs a file path}"
			shift 2
			;;
		*)
			echo "usage: tools/check.sh [--manifest <file>]" >&2
			exit 2
			;;
	esac
done
# Make the manifest path absolute, so it doesn't depend on where python runs
if [ -n "$MANIFEST" ]; then
	MANIFEST="$(cd "$(dirname "$MANIFEST")" && pwd)/$(basename "$MANIFEST")"
fi

if ! python3 -c 'import sys, tomllib; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
	echo "tools/check.sh needs python3 3.11 or newer (for tomllib)." >&2
	exit 2
fi

# module.env is plain shell assignments
# shellcheck source=/dev/null
source "$ROOT/module.env"

TRACKED_FILES=""
if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
	TRACKED_FILES="$(git -C "$ROOT" ls-files)"
fi

export ROOT MODULE_CODE TRACKED_FILES MANIFEST
exec python3 -I - <<'PY'
import ipaddress
import json
import os
import re
import sys
import tomllib
from datetime import date, datetime
try:
    from zoneinfo import ZoneInfo
    UK = ZoneInfo("Europe/London")
except Exception:  # no tz database: skip the UK offset warning
    UK = None
from pathlib import Path

ROOT = Path(os.environ["ROOT"])
CODE = os.environ.get("MODULE_CODE", "")
TRACKED = [f for f in os.environ.get("TRACKED_FILES", "").splitlines() if f]
MANIFEST = os.environ.get("MANIFEST", "")
MANIFEST_FORMAT = 1
TEMPLATE_CODE = "sccm_0000"
IMAGE_EXTS = (".qcow2", ".img", ".raw", ".iso", ".vmdk", ".vdi", ".vhd", ".vhdx", ".ova", ".ovf",
              ".xz", ".gz", ".zst", ".zip", ".7z", ".tar", ".bz2")
MODES = {"vm", "spice", "both", "vm_with_kali_spice"}

tty = sys.stdout.isatty()
def c(code, s): return f"\033[{code}m{s}\033[0m" if tty else s

errors, warnings = [], []
def err(msg): errors.append(msg)
def warn(msg): warnings.append(msg)

# 1. Module code ------------------------------------------------------------
if not re.fullmatch(r"scc(m)?_[0-9]+", CODE):
    err(f"module.env: MODULE_CODE={CODE!r} must look like scc_253 or sccm_5550 (lower case)")

if CODE != TEMPLATE_CODE:
    skip = {"README.md", "MAINTAINERS.md", "CLAUDE.md", "AGENTS.md"}
    for p in sorted(ROOT.rglob("*")):
        rel = p.relative_to(ROOT).as_posix()
        if p.is_dir() or rel in skip or rel.startswith((".git/", ".github/", "tools/", "images/", "dist/")):
            continue
        if TEMPLATE_CODE in rel:
            err(f"{rel}: filename still contains '{TEMPLATE_CODE}' - rename it to use '{CODE}'")
        try:
            text = p.read_text()
        except (UnicodeDecodeError, OSError):
            continue
        for n, line in enumerate(text.splitlines(), 1):
            if TEMPLATE_CODE in line or TEMPLATE_CODE.upper() in line:
                err(f"{rel}:{n}: still contains '{TEMPLATE_CODE}' - replace with '{CODE}'")

# 2. bin/ files ------------------------------------------------------------
bin_dir = ROOT / "bin"
bin_files = sorted(p for p in bin_dir.iterdir() if p.is_file()) if bin_dir.is_dir() else []
for p in bin_files:
    if not p.name.startswith(f"{CODE}_"):
        err(f"bin/{p.name}: script names must start with '{CODE}_'")
    if not os.access(p, os.X_OK):
        err(f"bin/{p.name}: not executable - run: chmod +x bin/{p.name}")
    if p.suffix:
        err(f"bin/{p.name}: no file extension please (e.g. {CODE}_launch_kali, not .sh)")

def fill_in(path):
    """Return the KEY=value assignments from a script's FILL IN block."""
    out = {}
    for line in path.read_text().splitlines():
        m = re.match(r'^([A-Z][A-Z0-9_]*)=("?)([^"#]*?)\2\s*(#.*)?$', line)
        if m:
            out.setdefault(m.group(1), m.group(3).strip())
    return out

env = fill_in(ROOT / "module.env")
if env.get("DEPLOY_TO") not in ("lab", "vdi", "both"):
    err(f"module.env: DEPLOY_TO={env.get('DEPLOY_TO')!r} must be lab, vdi or both")
try:
    start_date = date.fromisoformat(env.get("START_DATE", ""))
    if start_date < date.today():
        warn(f"module.env: START_DATE={env['START_DATE']} is in the past - is it this year's first teaching day?")
except ValueError:
    warn(f"module.env: START_DATE={env.get('START_DATE')!r} should be a date like 2027-01-11")

launch = {p.name[len(f"{CODE}_launch_"):]: p for p in bin_files if p.name.startswith(f"{CODE}_launch_")}
spice = {p.name[len(f"{CODE}_spice_"):]: p for p in bin_files if p.name.startswith(f"{CODE}_spice_")}
for p in bin_files:
    if p.name.startswith(f"{CODE}_") and not p.name.startswith((f"{CODE}_launch_", f"{CODE}_spice_")):
        err(f"bin/{p.name}: should be {CODE}_launch_<vm> or {CODE}_spice_<vm>")

if not launch:
    err(f"bin/: no launch scripts found (expected bin/{CODE}_launch_<vm>)")

# The launch script filename is the source of truth for VM names:
# bin/<module>_launch_<vm> is VM <vm>; its sccvm entry is [vms.<module>_<vm>]
# and its suggested image is <module>_<vm>.qcow2.
VM_RE = re.compile(r"[a-z0-9]+(_[a-z0-9]+)*")
def toml_key(vm): return f"{CODE}_{vm}"
for vm, p in launch.items():
    if not VM_RE.fullmatch(vm):
        err(f"bin/{p.name}: VM name {vm!r} must use only lower-case letters, digits and underscores")
    elif {"launch", "spice"} & set(vm.split("_")):
        err(f"bin/{p.name}: VM name {vm!r} can't contain 'launch' or 'spice' as a word")

# 3. Launch scripts: unique image / MAC / ports --------------------------------
images, macs, ports = {}, {}, {}
vm_image = {}
vm_efivars = {}  # vm -> EFIVARS .fd file, deployed alongside its image
bridges = {}  # bridge name -> {ip: [scripts]}
for vm, p in launch.items():
    v = fill_in(p)
    rel = f"bin/{p.name}"
    for key in ("IMAGE", "CPUS", "MEMORY", "QMP_PORT", "SPICE_PORT"):
        if not v.get(key):
            err(f"{rel}: FILL IN value {key}= is missing or empty")

    # Network cards: MAC + BRIDGE, or numbered MAC1 + BRIDGE1, MAC2 + BRIDGE2, ...
    nics = sorted(m.group(1) for k in v if (m := re.fullmatch(r"MAC([0-9]*)", k)))
    if not nics:
        err(f"{rel}: FILL IN value MAC= is missing (or MAC1=, MAC2=, ... for more than one network card)")
    elif "" in nics and len(nics) > 1:
        err(f"{rel}: use either MAC= or numbered MAC1=, MAC2=, ..., not both")
    for n in nics:
        mac = v.get(f"MAC{n}", "")
        if not mac:
            err(f"{rel}: FILL IN value MAC{n}= is empty")
        elif not re.fullmatch(r"52:54:00(:[0-9a-fA-F]{2}){3}", mac):
            err(f"{rel}: MAC{n}={mac!r} should look like 52:54:00:xx:xx:xx")
        else:
            macs.setdefault(mac.lower(), []).append(rel)
        br = v.get(f"BRIDGE{n}", "")
        if not br:
            err(f"{rel}: MAC{n}= needs a matching BRIDGE{n}= (e.g. br1)")
            continue
        if not re.fullmatch(r"[a-z][a-z0-9]{0,14}", br):
            err(f"{rel}: BRIDGE{n}={br!r} is not a valid bridge name")
        ip = v.get(f"BRIDGE{n}_IP", "")
        if ip:
            try:
                ip = str(ipaddress.ip_interface(ip))
            except ValueError:
                err(f"{rel}: BRIDGE{n}_IP={ip!r} should look like 192.168.1.1/24")
                ip = ""
        bridges.setdefault(br, {}).setdefault(ip, []).append(rel)
    lab_line = f'LAB_DIR="${{LAB_DIR:-$HOME/.{CODE}}}"'
    if lab_line not in p.read_text():
        err(f"{rel}: must contain the line {lab_line}")

    img = v.get("IMAGE", "")
    if img:
        if "/" in img:
            err(f"{rel}: IMAGE={img!r} must be a bare filename (no folders) - all images live in images/")
        if not img.endswith(".qcow2"):
            err(f"{rel}: IMAGE={img!r} must be an uncompressed .qcow2")
        elif img != f"{CODE}_{vm}.qcow2":
            warn(f"{rel}: IMAGE={img!r} - suggest {CODE}_{vm}.qcow2 to match the script name")
        images.setdefault(img, []).append(rel)
        vm_image[vm] = img

    efi = v.get("EFIVARS", "")
    if efi:
        if "/" in efi:
            err(f"{rel}: EFIVARS={efi!r} must be a bare filename (no folders) - it lives in images/ with the image")
        elif not efi.endswith(".fd"):
            err(f"{rel}: EFIVARS={efi!r} should be the UEFI variable store, ending in .fd")
        images.setdefault(efi, []).append(rel)
        vm_efivars[vm] = efi

    for key in ("QMP_PORT", "SPICE_PORT"):
        port = v.get(key, "")
        if port:
            if not port.isdigit() or not 1024 < int(port) < 65536:
                err(f"{rel}: {key}={port!r} is not a valid port")
            ports.setdefault(port, []).append(f"{rel} ({key})")

    if vm in spice:
        sp = fill_in(spice[vm]).get("SPICE_PORT")
        if sp != v.get("SPICE_PORT"):
            err(f"bin/{spice[vm].name}: SPICE_PORT={sp} does not match {rel} SPICE_PORT={v.get('SPICE_PORT')}")

for img, where in images.items():
    if len(where) > 1:
        err(f"image filename {img!r} is used by more than one VM: {', '.join(where)} - every VM needs its own uniquely named image")
for mac, where in macs.items():
    if len(where) > 1:
        err(f"MAC {mac} is used more than once: {', '.join(where)}")
for port, where in ports.items():
    if len(where) > 1:
        err(f"port {port} is used more than once: {', '.join(where)}")
for br, by_ip in bridges.items():
    ips = sorted(ip for ip in by_ip if ip)
    if len(ips) > 1:
        detail = "; ".join(f"{ip} in {', '.join(by_ip[ip])}" for ip in ips)
        err(f"bridge {br} is given different IPs: {detail}")

for vm, p in spice.items():
    if vm not in launch:
        err(f"bin/{p.name}: no matching bin/{CODE}_launch_{vm}")

# 4. sccvm TOML ---------------------------------------------------------------
tomls = sorted((ROOT / "sccvm").glob("*.toml"))
expected_toml = ROOT / "sccvm" / f"{CODE}.toml"
if tomls != [expected_toml]:
    err(f"sccvm/: expected exactly one file, sccvm/{CODE}.toml (found: {', '.join(t.name for t in tomls) or 'none'})")

referenced = set()
vms = {}
if expected_toml.exists():
    try:
        cfg = tomllib.loads(expected_toml.read_text())
    except tomllib.TOMLDecodeError as e:
        err(f"sccvm/{CODE}.toml: not valid TOML - {e}")
        cfg = {}

    vms = cfg.get("vms", {})
    if not vms and cfg:
        err(f"sccvm/{CODE}.toml: no [vms.*] entries")
    prefix = f"$HOME/.{CODE}/bin/"
    categories = set()
    by_key = {toml_key(vm): vm for vm in launch}
    for vm in launch:
        if toml_key(vm) not in vms:
            err(f"bin/{CODE}_launch_{vm}: needs an entry [vms.{toml_key(vm)}] in sccvm/{CODE}.toml")
    for key, vm in vms.items():
        where = f"sccvm/{CODE}.toml [vms.{key}]"
        if key not in by_key:
            err(f"{where}: no matching launch script - [vms.{CODE}_<vm>] needs bin/{CODE}_launch_<vm>")
        else:
            expected = {"script": f"{prefix}{CODE}_launch_{by_key[key]}",
                        "spice_script": f"{prefix}{CODE}_spice_{by_key[key]}"}
            for field, want in expected.items():
                if vm.get(field) and vm[field] != want:
                    err(f"{where}: {field} must be {want!r}")
        if vm.get("name") != key:
            err(f"{where}: name = {vm.get('name')!r} must equal the table key {key!r}")
        if vm.get("module") and vm["module"] != CODE.upper():
            err(f"{where}: module = {vm['module']!r} must be {CODE.upper()!r} (or removed)")
        if vm.get("category"):
            categories.add(vm["category"])
        if not vm.get("script"):
            err(f"{where}: script is required")
        for field in ("script", "spice_script"):
            path = vm.get(field)
            if not path:
                continue
            if not path.startswith(prefix):
                err(f"{where}: {field} must start with {prefix}")
                continue
            name = path[len(prefix):]
            referenced.add(name)
            if not (bin_dir / name).is_file():
                err(f"{where}: {field} points at bin/{name}, which does not exist")
        for period, ac in vm.get("access_control", {}).items():
            aw = f"{where} access_control.{period}"
            if ac.get("override") or ac.get("force_unlock") or ac.get("force_lock"):
                continue
            times = {}
            for f in ("start", "end"):
                try:
                    t = datetime.fromisoformat(str(ac.get(f, "")))
                    if t.tzinfo is None:
                        raise ValueError
                    times[f] = t
                except ValueError:
                    err(f"{aw}: {f} = {ac.get(f)!r} must be like 2026-02-16T09:00:00+00:00")
            if len(times) == 2 and times["start"] >= times["end"]:
                err(f"{aw}: start must be before end")
            for f, t in times.items():
                if UK and t.utcoffset() != t.replace(tzinfo=UK).utcoffset():
                    uk = t.replace(tzinfo=UK).strftime("%z")
                    warn(f"{aw}: {f} = {ac.get(f)!r} - UK time on that date is {uk[:3]}:{uk[3:]}, not {t.strftime('%z')[:3]}:{t.strftime('%z')[3:]}")

    module = cfg.get("module", {})
    for i, action in enumerate(module.get("actions", []), 1):
        aw = f"sccvm/{CODE}.toml module.actions #{i} ({action.get('name', '?')})"
        if action.get("mode", "vm") not in MODES:
            err(f"{aw}: mode must be one of {sorted(MODES)}")
        for n in action.get("vm_names", []):
            if n not in vms:
                err(f"{aw}: vm_names entry {n!r} is not a [vms.*] entry")
    for cat, sa in module.get("section_actions", {}).items():
        aw = f"sccvm/{CODE}.toml module.section_actions.{cat!r}"
        if cat not in categories:
            err(f"{aw}: no VM has category = {cat!r}")
        if sa.get("mode", "vm") not in MODES:
            err(f"{aw}: mode must be one of {sorted(MODES)}")

for p in bin_files:
    if p.name not in referenced:
        warn(f"bin/{p.name}: not referenced from sccvm/{CODE}.toml - students won't see it")

# 5. Nothing image-like committed --------------------------------------------
for f in TRACKED:
    if f.lower().endswith(IMAGE_EXTS):
        err(f"{f}: VM images/archives must not be committed - run: git rm --cached '{f}'")

# Report ---------------------------------------------------------------------
for w in warnings:
    print(c("1;33", "WARN  ") + w)
for e in errors:
    print(c("1;31", "ERROR ") + e)

print()
print(c("1", "VM images (and EFIVARS .fd files) to upload to LUNA, exact filenames:"))
img_dir = ROOT / "images"
for img in sorted(images):
    p = img_dir / img
    if p.is_file():
        status = c("32", f"found in images/ ({p.stat().st_size / 1024**3:.1f} GB)")
    else:
        status = c("33", "not in images/ (fine if already uploaded)")
    print(f"  - {img}  {status}")

print()
if errors:
    print(c("1;31", f"{len(errors)} error(s) - fix these before handing over."))
    if MANIFEST:
        print(f"No manifest written to {MANIFEST}.", file=sys.stderr)
    sys.exit(1)

# Manifest ---------------------------------------------------------------------
# What the Systems Ansible role deploys from. Bump MANIFEST_FORMAT on any
# change that isn't purely additive, so the role can refuse what it can't read.
if MANIFEST:
    manifest_vms, lab_images, assessment_images = [], [], {}
    for vm in sorted(launch):
        key = toml_key(vm)
        entry = vms.get(key, {})
        acl_keys = sorted(entry.get("access_control", {}))
        img = vm_image[vm]
        efi = vm_efivars.get(vm)
        files = [img] + ([efi] if efi else [])
        manifest_vms.append({
            "name": key,
            "vm": vm,
            "display_name": entry.get("display_name", ""),
            "category": entry.get("category", ""),
            "launch": f"bin/{CODE}_launch_{vm}",
            "spice": f"bin/{CODE}_spice_{vm}" if vm in spice else None,
            "image": img,
            "efivars": efi,
            "assessment_keys": acl_keys,
        })
        if acl_keys:
            for k in acl_keys:
                assessment_images.setdefault(k, []).extend(files)
        else:
            lab_images.extend(files)
    manifest = {
        "format": MANIFEST_FORMAT,
        "module": CODE,
        "version": os.environ.get("BUNDLE_VERSION", "dev"),
        "module_name": env.get("MODULE_NAME", ""),
        "convenor": env.get("CONVENOR", ""),
        "convenor_email": env.get("CONVENOR_EMAIL", ""),
        "term": env.get("TERM", ""),
        "start_date": env.get("START_DATE", ""),
        "deploy_to": env.get("DEPLOY_TO", ""),
        "notes": env.get("NOTES", ""),
        "toml": f"sccvm/{CODE}.toml",
        "vms": manifest_vms,
        "images": {
            "lab": sorted(lab_images),
            "assessment": {k: sorted(v) for k, v in sorted(assessment_images.items())},
        },
        "bridges": [
            {"name": br, "ip": next((ip for ip in sorted(by_ip) if ip), None)}
            for br, by_ip in sorted(bridges.items())
        ],
    }
    Path(MANIFEST).write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Manifest written to {MANIFEST}")

print(c("1;32", "All checks passed.") + (f" ({len(warnings)} warning(s))" if warnings else ""))
PY
