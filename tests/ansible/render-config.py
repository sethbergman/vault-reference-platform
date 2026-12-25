#!/usr/bin/env python3
"""Render ansible/roles/vault/templates/vault.hcl.j2 outside Ansible.

Usage:
    render-config.py [--template <role>/<file>] <group_vars.yml> [key=value ...]

Reads a group_vars file — normally one scripts/terraform-to-ansible.sh
just generated — layers the role defaults underneath it, applies any
key=value overrides, and prints the rendered vault.hcl to stdout.

--template renders another role's template instead, e.g.
vault_pki/vault-cert-renew.service.j2. The vault role's defaults are
still layered first, as site.yml runs that role before any other, then
the named role's, then the group_vars.

The point is to test the template against the values the handoff script
actually produces, rather than against values a test made up. A test that
invents its own variables proves the template renders; it does not prove
the two halves of the handoff agree, which is the part that breaks.

Undefined variables raise instead of rendering empty. Jinja2's default
behaviour would turn a missing kms key id into `kms_key_id = ""` and
produce a config that parses fine and cannot unseal.
"""

import sys
from pathlib import Path

import yaml
from jinja2 import Environment, FileSystemLoader, StrictUndefined

REPO_ROOT = Path(__file__).resolve().parents[2]
ROLE = REPO_ROOT / "ansible" / "roles" / "vault"


def main() -> int:
    args = sys.argv[1:]
    role, template = ROLE, "vault.hcl.j2"
    if args[:1] == ["--template"]:
        if len(args) < 2 or "/" not in args[1]:
            print(__doc__, file=sys.stderr)
            return 1
        name, _, template = args[1].partition("/")
        role = REPO_ROOT / "ansible" / "roles" / name
        args = args[2:]
    if not args:
        print(__doc__, file=sys.stderr)
        return 1

    variables = yaml.safe_load((ROLE / "defaults" / "main.yml").read_text()) or {}
    if role != ROLE:
        variables.update(yaml.safe_load((role / "defaults" / "main.yml").read_text()) or {})
    variables.update(yaml.safe_load(Path(args[0]).read_text()) or {})

    for override in args[1:]:
        key, _, value = override.partition("=")
        variables[key] = value

    # Facts Ansible would gather from the host, and the magic variable the
    # TLS source paths are anchored to.
    variables.setdefault("inventory_hostname", "vault-0")
    variables.setdefault("playbook_dir", str(REPO_ROOT / "ansible" / "playbooks"))
    variables.setdefault("ansible_default_ipv4", {"address": "10.0.1.10"})

    # defaults/main.yml defines the TLS paths in terms of
    # inventory_hostname, so they arrive here as literal Jinja2 rather
    # than as values. Ansible resolves that lazily; do the same.
    env = Environment(
        loader=FileSystemLoader(str(role / "templates")),
        undefined=StrictUndefined,
        keep_trailing_newline=True,
    )
    # Twice, because the vault_pki defaults nest: vault_pki_alt_names
    # names vault_pki_cluster_servername, which is itself Jinja.
    for _ in range(2):
        for key, value in list(variables.items()):
            if isinstance(value, str) and "{{" in value:
                variables[key] = env.from_string(value).render(variables)

    sys.stdout.write(env.get_template(template).render(variables))
    return 0


if __name__ == "__main__":
    sys.exit(main())
