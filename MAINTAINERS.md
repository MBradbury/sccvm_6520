# Maintainer notes (Systems)

How a filled-in lab repo gets onto the lab machines. The full workflow, including the Ansible side, is in `docs/sccvm_labs.md` in `scc-systems/ansible_workspace`.

## Giving an academic a repo

Most academics aren't in `scc-systems`, so create the repo for them:

```bash
gh repo create scc-systems/<module>_lab --private --template scc-systems/sccvm_lab_template
gh api -X PUT repos/scc-systems/<module>_lab/collaborators/<their-gh-user> -f permission=push
```

Repos made from the template don't pick up later template changes. If `tools/`, `.github/` or `CLAUDE.md` change here, copy them into existing lab repos by PR.

## Releases

Academics tag `academic_year.channel.version`: `26.0.x` for testing, `26.1.x` for live. Each tag runs `.github/workflows/release.yml`, which runs `tools/check.sh` and publishes:

- `<module>-<tag>.tar.gz`: `bin/`, `sccvm/<module>.toml`, `module.env` and `manifest.json`
- `<module>-<tag>.tar.gz.sha256`
- release notes listing the images and bridges

Channel 0 tags are pre-releases. The bundle is reproducible: the same commit always gives the same checksum.

`manifest.json` (format 1) is what the Ansible role reads:

```json
{
  "format": 1,
  "module": "sccm_7604",
  "version": "26.0.1",
  "deploy_to": "both",
  "toml": "sccvm/sccm_7604.toml",
  "vms": [{"name": "sccm_7604_lab_kali", "vm": "lab_kali", "launch": "bin/...", "spice": "bin/...",
           "image": "sccm_7604_lab_kali.qcow2", "assessment_keys": []}],
  "images": {"lab": ["sccm_7604_lab_kali.qcow2"], "assessment": {"day": ["sccm_7604_group_assessment_kali.qcow2"]}},
  "bridges": [{"name": "br0", "ip": "192.168.1.1/24"}]
}
```

It also carries `module_name`, `convenor`, `convenor_email`, `term`, `start_date` and `notes` from `module.env`. Bump `MANIFEST_FORMAT` in `tools/check.sh` for any change that isn't purely additive.

## Hand-off checklist

1. The release workflow succeeded for the tag they gave you.
2. `module.env` dates match the module's requirements and the term calendar.
3. The `access_control` windows match what the academic asked for.
4. Every image in the release notes is on their LUNA share, uncompressed.
5. The bridges in the release notes exist, with those IPs, in the inventory spec for the target hosts.

Send corrections back to the academic and wait for a new tag, rather than editing their repo.

## Asset server

```bash
gh release download <tag> -R <owner>/<repo> -D /tmp/<module>
```

Copy to `scc-assets:/docker/vols/nginx_www/teaching/<academic_year>/<module>/`:

```
<module>-<tag>.tar.gz
<module>-<tag>.tar.gz.sha256
images/<module>_<vm>.qcow2                     lab VMs (no access_control)
assessment/<key>/images/<module>_<vm>.qcow2    one folder per access_control key
```

A VM with several `access_control` keys needs its image under each key.

## On the lab machine

```
/opt/<module>/bin/                     from the bundle; copied to ~/.<module>/bin at login
/opt/<module>/images/                  lab images; reflink copied to ~/.<module>/images at login
/opt/<module>/assessment/<key>/        locked (root:root 0700) until the window opens
/etc/sccvm/conf.d/<module>.toml        from the bundle, unchanged
```

- sccvm_manager runs every minute from cron. It unlocks `assessment/<key>/` read-only to `scc_users` while the window is open, and locks it again afterwards. On locking it sets the wipe flag, so the next boot wipes local home profiles.
- When a student launches a VM with an open window, sccvm copies `assessment/<key>/` into `~/.<module>/` (missing files only, by reflink), so the launch script finds the image under `$LAB_DIR/images/` as usual.
- The reflink copies are cheap on the btrfs lab machines but full copies anywhere else, so check the filesystem on new targets.
- For VDI (`DEPLOY_TO` of `vdi` or `both`), the TOML's `$HOME/.<module>` paths are replaced with the install directory at deploy time.

## sccvm behaviour worth knowing

- The module tab name is the TOML filename in upper case, so `scc_253.toml` becomes `SCC_253`. `module = "..."` in each VM must match it or be omitted.
- sccvm runs `script` / `spice_script` directly with no arguments, which is why every VM has its own self-contained SPICE script.
- Action modes: `vm`, `spice`, `both`, `vm_with_kali_spice` (SPICE only for VMs whose name contains "kali").
