#!/usr/bin/env python3
"""Render the repo's Jinja templates the way Ansible does (offline, for diffing).

Ansible's template module defaults: trim_blocks=True, lstrip_blocks=False,
keep_trailing_newline=True. group_vars values are templated recursively, so
`{{ }}`-containing values (paperless_url, rp_subdomains['dns'], …) are resolved
in a second pass. Usage:  python3 deploy/files/render-templates.py [outdir]

Loads every file in deploy/group_vars/all/ — the directory layout Ansible merges
— and decrypts the vaulted secrets.yml through the vault_password_file named in
ansible.cfg: rendering without the secrets would make every secret-bearing line
look like a change. Without ansible-vault or that file the secrets are skipped
and those lines render empty (the diff is then noisy, not wrong).
"""
import subprocess, sys, pathlib, yaml, jinja2

root = pathlib.Path(__file__).resolve().parents[2]
deploy = root / "deploy"
out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/render")
out.mkdir(parents=True, exist_ok=True)


def vault_password_file():
    """vault_password_file from ansible.cfg — it lives outside the repo on
    purpose (see the comment there), hence the explicit lookup."""
    for line in (deploy / "ansible.cfg").read_text().splitlines():
        if line.strip().startswith("vault_password_file"):
            return pathlib.Path(line.split("=", 1)[1].strip()).expanduser()
    return None


def load_group_vars() -> dict:
    """group_vars/all/*.yml in alphabetical order, later file wins — the merge
    Ansible does (see the warning at the top of vars.yml about re-declaring
    secrets there)."""
    merged: dict = {}
    for path in sorted((deploy / "group_vars" / "all").glob("*.yml")):
        text = path.read_text()
        if text.startswith("$ANSIBLE_VAULT"):
            pw = vault_password_file()
            if pw is None or not pw.exists():
                print(f"  (skipping encrypted {path.name}: no vault password file)")
                continue
            try:
                text = subprocess.run(
                    ["ansible-vault", "view", "--vault-password-file", str(pw), str(path)],
                    capture_output=True, text=True, check=True,
                ).stdout
            except (OSError, subprocess.CalledProcessError) as exc:
                print(f"  (skipping encrypted {path.name}: {exc})")
                continue
        merged.update(yaml.safe_load(text) or {})
    return merged


ctx = load_group_vars()


def resolve_all(vars_: dict, rounds: int = 6) -> dict:
    """Resolve `{{ }}` in every STRING LEAF, recursively — Ansible templates
    nested vars too (rp_subdomains['dns'] is itself "{{ rp_box_ip }}:...")."""

    def walk(obj):
        if isinstance(obj, str):
            if "{{" not in obj:
                return obj
            for _ in range(4):
                try:
                    new = jinja2.Template(obj).render(**vars_)
                except Exception:
                    return obj
                if new == obj:
                    break
                obj = new
            return obj
        if isinstance(obj, dict):
            return {k: walk(v) for k, v in obj.items()}
        if isinstance(obj, list):
            return [walk(v) for v in obj]
        return obj

    for _ in range(rounds):
        new_ctx = walk(vars_)
        if new_ctx == vars_:
            break
        vars_ = new_ctx  # type: ignore[assignment]  # walk() keeps the same shape
    return vars_


ctx = resolve_all(ctx)

env = jinja2.Environment(
    trim_blocks=True,
    lstrip_blocks=False,
    keep_trailing_newline=True,
    loader=jinja2.FileSystemLoader(str(deploy / "templates")),
)

for name in ("nginx.conf.j2", "nginx-index.html.j2", "docker-compose.yml.j2", "restic-env.j2",
             "searxng-settings.yml.j2", "llm-ui-config.json.j2",
             "llm-models.ini.j2"):
    text = env.get_template(name).render(**ctx)
    target = out / name.replace(".j2", "")
    target.write_text(text)
    left = [t for t in ("{{", "{%", "{#") if t in text]
    print(f"{target}  {len(text)} bytes" + (f"  !! UNRENDERED {left}" if left else ""))
