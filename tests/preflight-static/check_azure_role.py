#!/usr/bin/env python3
"""Keep examples/policies/azure-terraform-apply.json covering terraform/azure.

The AWS policy is kept honest by applying the profile as an identity
holding only that policy, against an emulator, on every PR. Azure has no
emulator here and no `simulate-principal-policy`, so this is the weaker
substitute, and it should be read as one: it proves the role names an
action for every resource type the profile declares, and that every
action it names is spelled the way Microsoft publishes it. It does not
prove Azure would authorize an apply with it. Nothing has.

What it does catch is rot. A resource type added to the profile with no
entry below fails here, rather than forty minutes into an apply as the
narrow identity, after the network and the Bastion host are already
billing.

The table below is the argument for each action. Where an action comes
from reading terraform-provider-azurerm v3.117.1 (the version
terraform/azure/.terraform.lock.hcl pins) rather than from the resource
type's own create/read/delete, the reason says so, because those are the
ones nobody would have written down from the configuration alone.

Prints OK and BAD lines; run-tests.sh turns them into PASS and FAIL.

Usage: check_azure_role.py <repo root>
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(sys.argv[1])
PROFILE = ROOT / "terraform" / "azure"
ROLE_FILE = ROOT / "examples" / "policies" / "azure-terraform-apply.json"
CONDITION_FILE = ROOT / "examples" / "policies" / "azure-terraform-apply-condition.txt"
REFERENCE = pathlib.Path(__file__).resolve().parent / "azure-operations.txt"

results = []


def ok(msg):
    results.append("OK " + msg)


def bad(msg):
    results.append("BAD " + msg)


NET = "Microsoft.Network"
SUBNET_JOIN = f"{NET}/virtualNetworks/subnets/join/action"
SERVICE_ENDPOINT_JOIN = f"{NET}/virtualNetworks/subnets/joinViaServiceEndpoint/action"
PIP_JOIN = f"{NET}/publicIPAddresses/join/action"


def crud(prefix):
    return [f"{prefix}/read", f"{prefix}/write", f"{prefix}/delete"]


# Calls the provider makes whatever the configuration holds.
BASELINE = {
    # internal/resourceproviders/registration.go lists every resource
    # provider at start-up to populate a cache. It does so even with
    # registration skipped, because enhanced validation (on by default)
    # reads the same cache. Registering is a separate question; see
    # docs/least-privilege.md.
    "Microsoft.Resources/subscriptions/providers/read": "the provider's resource-provider cache",
    # Long-running operations are polled at a URL under the namespace's
    # own locations/ path, and that GET is authorized like any other.
    f"{NET}/locations/operations/read": "polling Microsoft.Network operations",
    f"{NET}/locations/operationResults/read": "polling Microsoft.Network operations",
    "Microsoft.Compute/locations/operations/read": "polling the scale set's operations",
    "Microsoft.KeyVault/locations/operationResults/read": "polling Key Vault operations",
}

# Every resource and data source type terraform/azure declares, and what
# applying, refreshing and destroying it needs. A type the profile stops
# declaring fails as stale, so this cannot quietly accumulate.
REQUIRES = {
    "data.azurerm_client_config": [],  # read from the token's claims; no request
    "azurerm_resource_group": crud("Microsoft.Resources/subscriptions/resourceGroups") + [
        # features.resource_group.prevent_deletion_if_contains_resources
        # defaults to true in 3.x: the destroy lists the group first.
        "Microsoft.Resources/subscriptions/resourcegroups/resources/read",
    ],
    "azurerm_key_vault": crud("Microsoft.KeyVault/vaults") + [
        # Create asks whether a soft-deleted vault holds the name, and the
        # destroy reads the deletion record back before deciding not to
        # purge (purge protection is on, so it never purges).
        "Microsoft.KeyVault/locations/deletedVaults/read",
        # network_acls names the node subnet.
        SERVICE_ENDPOINT_JOIN,
    ],
    # Removing a policy is also accessPolicies/write: it is one PATCH with
    # operationKind "remove".
    "azurerm_key_vault_access_policy": [
        "Microsoft.KeyVault/vaults/read",
        "Microsoft.KeyVault/vaults/accessPolicies/write",
    ],
    # The key itself is data plane, authorized by the access policy the
    # profile grants its own caller (azurerm_key_vault_access_policy.operator),
    # not by this role. What this role needs is the provider finding the
    # vault: keyvault/client/helpers.go maps a key's URL back to a vault by
    # populating a cache of every vault in the subscription. Both reads are
    # here because which list call that is was not confirmed.
    "azurerm_key_vault_key": [
        "Microsoft.KeyVault/vaults/read",
        "Microsoft.Resources/subscriptions/resources/read",
    ],
    "azurerm_lb": crud(f"{NET}/loadBalancers") + [
        PIP_JOIN,     # public frontend (the default)
        SUBNET_JOIN,  # internal frontend, internal_lb = true
    ],
    "azurerm_lb_backend_address_pool": [f"{NET}/loadBalancers/read"]
    + crud(f"{NET}/loadBalancers/backendAddressPools"),
    # Probes and rules are written by updating the load balancer itself.
    "azurerm_lb_probe": [
        f"{NET}/loadBalancers/read",
        f"{NET}/loadBalancers/write",
        f"{NET}/loadBalancers/probes/read",
    ],
    "azurerm_lb_rule": [
        f"{NET}/loadBalancers/read",
        f"{NET}/loadBalancers/write",
        f"{NET}/loadBalancers/loadBalancingRules/read",
    ],
    "azurerm_linux_virtual_machine_scale_set": crud("Microsoft.Compute/virtualMachineScaleSets") + [
        # Every reference the scale set makes to something else is a
        # linked-access check on that something, and none of them shows in
        # the configuration as a permission:
        SUBNET_JOIN,
        f"{NET}/loadBalancers/backendAddressPools/join/action",
        f"{NET}/loadBalancers/probes/join/action",  # health_probe_id
        "Microsoft.ManagedIdentity/userAssignedIdentities/assign/action",
        # The destroy scales to zero before deleting
        # (features.virtual_machine_scale_set.scale_to_zero_before_deletion
        # defaults to true), which is virtualMachineScaleSets/write: above.
    ],
    "azurerm_nat_gateway": crud(f"{NET}/natGateways"),
    "azurerm_nat_gateway_public_ip_association": [
        f"{NET}/natGateways/read",
        f"{NET}/natGateways/write",
        PIP_JOIN,
    ],
    "azurerm_network_security_group": crud(f"{NET}/networkSecurityGroups"),
    "azurerm_network_security_rule": crud(f"{NET}/networkSecurityGroups/securityRules"),
    "azurerm_network_watcher": crud(f"{NET}/networkWatchers"),
    # count = 0 by default, and Azure has refused new NSG flow logs since
    # 2025-06-30 (see enable_flow_logs in variables.tf). Mapped anyway:
    # the type is declared, and the rule is about types, not counts.
    "azurerm_network_watcher_flow_log": crud(f"{NET}/networkWatchers/flowLogs") + [
        f"{NET}/networkWatchers/read",
        f"{NET}/networkSecurityGroups/read",
        "Microsoft.Storage/storageAccounts/read",
    ],
    "azurerm_public_ip": crud(f"{NET}/publicIPAddresses"),
    "azurerm_role_assignment": crud("Microsoft.Authorization/roleAssignments") + [
        # role_definition_name is resolved by listing role definitions at
        # the scope (authorization/role_assignment_resource.go).
        "Microsoft.Authorization/roleDefinitions/read",
    ],
    "azurerm_storage_account": crud("Microsoft.Storage/storageAccounts") + [
        # The refresh reads every service's properties, and a refusal of
        # any of them is an error rather than an absent configuration --
        # the same shape as aws_s3_bucket's, and for the same reason the
        # likeliest place for this role to be short.
        "Microsoft.Storage/storageAccounts/blobServices/read",
        "Microsoft.Storage/storageAccounts/blobServices/write",  # blob_properties
        "Microsoft.Storage/storageAccounts/fileServices/read",
        # Queue properties and the static website are read on the *data*
        # plane (storage_account_resource.go, the dataPlaneAvailable
        # branch), with Entra because storage_use_azuread is set. Both
        # Azure applies ran as Owner holding no storage data role beyond
        # Blob Data Contributor, and both reads succeeded, so they are
        # authorized by actions rather than data actions. Which actions is
        # an inference, not an observation.
        "Microsoft.Storage/storageAccounts/queueServices/read",
        # network_rules names the node subnet.
        SERVICE_ENDPOINT_JOIN,
        # Not listkeys/action, deliberately. The read calls ListKeys and
        # tolerates a 403 (storage_account_resource.go, after
        # client.ListKeys), and granting it at subscription scope would hand
        # out the keys of every storage account in the subscription.
    ],
    "azurerm_storage_account_customer_managed_key": [
        "Microsoft.Storage/storageAccounts/read",
        "Microsoft.Storage/storageAccounts/write",
        "Microsoft.KeyVault/vaults/read",  # checks soft delete and purge protection
    ],
    # In azurerm 3.x the container is created on the data plane, which the
    # profile's own snapshots_operator assignment authorizes. The control
    # plane is only finding the account: FindAccount lists every storage
    # account in the subscription.
    "azurerm_storage_container": ["Microsoft.Storage/storageAccounts/read"],
    "azurerm_subnet": crud(f"{NET}/virtualNetworks/subnets") + [f"{NET}/virtualNetworks/read"],
    "azurerm_subnet_nat_gateway_association": [
        f"{NET}/virtualNetworks/subnets/read",
        f"{NET}/virtualNetworks/subnets/write",
        f"{NET}/natGateways/join/action",
    ],
    "azurerm_subnet_network_security_group_association": [
        f"{NET}/virtualNetworks/subnets/read",
        f"{NET}/virtualNetworks/subnets/write",
        f"{NET}/networkSecurityGroups/join/action",
    ],
    "azurerm_user_assigned_identity": crud("Microsoft.ManagedIdentity/userAssignedIdentities"),
    "azurerm_virtual_network": crud(f"{NET}/virtualNetworks"),
    "azurerm_bastion_host": crud(f"{NET}/bastionHosts") + [PIP_JOIN, SUBNET_JOIN],
}

# Actions Microsoft's generated permissions reference does not list, but
# which are what ARM checks for the resource type: the reference has
# natGateways/join/action and nothing else for NAT gateways, while the
# gateway's own create, read and delete are authorized as these. Each entry
# is a claim against the reference, so one that the reference starts
# listing fails below and should be removed from here.
UNPUBLISHED = {
    f"{NET}/natGateways/read",
    f"{NET}/natGateways/write",
    f"{NET}/natGateways/delete",
}

# The built-in roles the profile assigns by name, by their fixed ids
# (docs: role-based-access-control/built-in-roles.md). The condition on
# the custom role's assignment allows exactly these to be granted.
BUILTIN_ROLE_IDS = {
    "Reader": "acdd72a7-3385-48ef-bd42-f606fba81ae7",
    "Storage Blob Data Contributor": "ba92f5b4-2d11-453d-a403-e96b0029c9fe",
}

PLACEHOLDER_SCOPE = "/subscriptions/00000000-0000-0000-0000-000000000000"


# --- what the profile declares ---------------------------------------------
text = "\n".join(p.read_text() for p in sorted(PROFILE.glob("*.tf")))
declared = set(re.findall(r'^resource\s+"(azurerm_[a-z0-9_]+)"', text, re.M))
declared |= {"data." + t for t in re.findall(r'^data\s+"(azurerm_[a-z0-9_]+)"', text, re.M)}

if len(declared) < 20:
    bad(f"only {len(declared)} azurerm types found in terraform/azure; the pattern probably stopped matching")
else:
    ok(f"terraform/azure declares {len(declared)} azurerm resource and data types")

unmapped = sorted(declared - REQUIRES.keys())
stale = sorted(REQUIRES.keys() - declared)
if unmapped:
    for t in unmapped:
        bad(f"{t} is in terraform/azure and has no entry in check_azure_role.py: "
            "add the actions it needs there and to the role, or the narrow identity "
            "finds out partway through an apply")
else:
    ok("every azurerm type the profile declares has an entry saying what it needs")
if stale:
    for t in stale:
        bad(f"{t} has an entry but terraform/azure no longer declares it: remove it and any action only it needed")
else:
    ok("no entry describes a type the profile no longer declares")

required = dict(BASELINE)
for t in sorted(declared & REQUIRES.keys()):
    for a in REQUIRES[t]:
        required.setdefault(a, t)


# --- what the role grants ---------------------------------------------------
try:
    role = json.loads(ROLE_FILE.read_text())
except (OSError, ValueError) as e:
    bad(f"{ROLE_FILE.relative_to(ROOT)} does not parse: {e}")
    print("\n".join(results))
    sys.exit(1)

actions = role.get("Actions", [])
wild = [a for a in actions + role.get("DataActions", []) if "*" in a]
if wild:
    bad(f"the role uses wildcards, which grant whatever the namespace adds next: {', '.join(wild)}")
else:
    ok(f"the role names all {len(actions)} actions without a wildcard")

dupes = sorted({a for a in actions if actions.count(a) > 1})
if dupes:
    bad(f"the role lists actions more than once: {', '.join(dupes)}")
else:
    ok("the role lists each action once")

missing = sorted(set(required) - set(actions))
extra = sorted(set(actions) - set(required))
if missing:
    for a in missing:
        bad(f"the role lacks {a}, which {required[a]} needs")
else:
    ok("the role grants every action the profile's types need")
if extra:
    for a in extra:
        bad(f"the role grants {a}, which nothing in check_azure_role.py says anything needs")
else:
    ok("the role grants nothing the table does not account for")

# The profile's data-plane access comes from access policies and role
# assignments it creates for its own caller. A data action here would be
# granted at subscription scope, to every storage account in it.
if role.get("DataActions") or role.get("NotActions") or role.get("NotDataActions"):
    bad("the role has DataActions or NotActions; the profile grants itself data-plane access per resource, "
        "and a subscription-wide data action reaches every account in the subscription")
else:
    ok("the role carries no data actions and no exclusions")

if role.get("AssignableScopes") == [PLACEHOLDER_SCOPE] and role.get("IsCustom") is True:
    ok("the role is custom and assignable at a placeholder subscription, to be replaced at create time")
else:
    bad(f"AssignableScopes should be exactly [{PLACEHOLDER_SCOPE!r}] and IsCustom true; "
        f"got {role.get('AssignableScopes')!r}, {role.get('IsCustom')!r}")

namespaces = sorted({a.split("/")[0] for a in actions})
ok(f"the role names {len(namespaces)} provider namespaces: {', '.join(namespaces)}")


# --- spelled as Microsoft publishes them ------------------------------------
reference = {l.strip() for l in REFERENCE.read_text().splitlines()
             if l.strip() and not l.startswith("#")}
ref_namespaces = {a.split("/")[0] for a in reference}

unvendored = [n for n in namespaces if n not in ref_namespaces]
if unvendored:
    bad(f"azure-operations.txt holds nothing for {', '.join(unvendored)}: vendor that namespace's "
        "operations, or nothing below checks its spelling")

# Azure matches action strings case-insensitively, so a wrong case is not
# a broken role. It is a broken comparison: this check, the condition and
# anyone grepping the file all compare exactly.
lower_ref = {a.lower(): a for a in reference}
unknown = []
for a in actions:
    if a in reference or a in UNPUBLISHED:
        continue
    if a.lower() in lower_ref:
        unknown.append(f"{a} (published as {lower_ref[a.lower()]})")
    else:
        unknown.append(a)
if unknown:
    for a in unknown:
        bad(f"{a} is not in Microsoft's published operations, and not listed as a known omission")
else:
    ok(f"every action is spelled as Microsoft publishes it, or is one of {len(UNPUBLISHED)} known omissions")

now_published = sorted(UNPUBLISHED & reference)
if now_published:
    bad(f"the reference now lists {', '.join(now_published)}: drop it from UNPUBLISHED")


# --- the condition that keeps roleAssignments/write from being Owner --------
assigned = sorted(set(re.findall(r'role_definition_name\s*=\s*"([^"]+)"', text)))
if re.search(r'^\s*role_definition_id\s*=', text, re.M):
    bad("terraform/azure assigns a role by role_definition_id, which this check cannot map to the condition")

unknown_roles = [r for r in assigned if r not in BUILTIN_ROLE_IDS]
for r in unknown_roles:
    bad(f'terraform/azure assigns "{r}", which BUILTIN_ROLE_IDS does not know: add its id there '
        "and to the condition, or the narrow identity is refused that assignment")

try:
    condition = CONDITION_FILE.read_text()
except OSError as e:
    bad(f"cannot read the role-assignment condition: {e}")
    condition = ""

# Two clauses, one per action, because the attribute source differs: the
# request for a write, the existing assignment for a delete. Each has to
# allow the same set, or the profile can create an assignment it cannot
# destroy.
clauses = {
    "write": re.search(r"@Request\[Microsoft\.Authorization/roleAssignments:RoleDefinitionId\]"
                       r"\s+ForAnyOfAnyValues:GuidEquals\s+\{([^}]*)\}", condition),
    "delete": re.search(r"@Resource\[Microsoft\.Authorization/roleAssignments:RoleDefinitionId\]"
                        r"\s+ForAnyOfAnyValues:GuidEquals\s+\{([^}]*)\}", condition),
}
want = {BUILTIN_ROLE_IDS[r] for r in assigned if r in BUILTIN_ROLE_IDS}
for verb, m in clauses.items():
    if not re.search(r"ActionMatches\{'Microsoft\.Authorization/roleAssignments/%s'\}" % verb, condition):
        bad(f"the condition does not constrain roleAssignments/{verb}")
        continue
    if not m:
        bad(f"the condition's roleAssignments/{verb} clause has no RoleDefinitionId list")
        continue
    got = {g.strip().lower() for g in m.group(1).split(",") if g.strip()}
    if got == want:
        ok(f"the condition lets roleAssignments/{verb} touch exactly the {len(want)} roles the profile assigns ({', '.join(assigned)})")
    else:
        names = {v: k for k, v in BUILTIN_ROLE_IDS.items()}
        if want - got:
            bad(f"the condition's {verb} clause omits {', '.join(names.get(g, g) for g in sorted(want - got))}, "
                "so the narrow identity is refused an assignment the profile makes")
        if got - want:
            bad(f"the condition's {verb} clause allows {', '.join(names.get(g, g) for g in sorted(got - want))}, "
                "which the profile never assigns: every extra role is one the identity can grant itself")

print("\n".join(results))
sys.exit(1 if any(r.startswith("BAD ") for r in results) else 0)
