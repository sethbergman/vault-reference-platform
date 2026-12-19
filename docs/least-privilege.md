# Least privilege

Six real applies of this repository's cloud profiles — four on AWS, two on
Azure — and every one of them ran as an administrator. So the profiles were
known to work for somebody who can do anything, which is the one identity
nobody should be using, and "what does this actually need?" had no answer.

That answer for AWS is
[`aws-terraform-apply.json`](../examples/policies/aws-terraform-apply.json)
in `examples/policies/`: 141 actions across nine services, enough to apply
and destroy `terraform/aws` and to upgrade it the documented way.

For Azure it is
[`azure-terraform-apply.json`](../examples/policies/azure-terraform-apply.json),
a custom role of 75 actions across seven resource-provider namespaces, and
it stands on weaker ground: it was written from the resource types the
profile declares, not read off an apply, and nothing has evaluated it. See
[Azure](#azure-a-role-written-from-the-profile-not-read-off-an-apply).

## Use it

Attach it to the role or user that runs Terraform:

```bash
aws iam create-policy \
    --policy-name vault-reference-terraform-apply \
    --policy-document file://examples/policies/aws-terraform-apply.json
```

```bash
aws iam attach-role-policy \
    --role-name YourTerraformRole \
    --policy-arn arn:aws:iam::<account>:policy/vault-reference-terraform-apply
```

Then ask whether it worked, before spending anything:

```bash
./scripts/preflight-cloud.sh --cloud aws
```

The pre-flight reads the same file and asks IAM to evaluate every action
against your caller identity. A missing permission is a `FAIL` naming the
actions, which beats discovering them one at a time over a forty-minute
apply.

It needs `iam:SimulatePrincipalPolicy`. Without it the section warns rather
than failing — being unable to ask is not being unable to apply, and a narrow
identity is the likeliest one to lack it. The permission to find out what you
are missing is itself a permission.

For an assumed role, `sts get-caller-identity` returns a session ARN
(`arn:aws:sts::…:assumed-role/Role/session`) and the simulation refuses it.
The pre-flight translates that to the role ARN itself; without that step the
error is `Invalid Entity Arn`, which reads like a broken pre-flight rather
than an ARN that needs converting.

## How the list was built, which is the reason to trust it

Not from AWS documentation, and not by guessing.

`moto` enforces IAM from its core request dispatcher, so every service the
profile touches is authorized against a real access key, and its request
recorder captures every request made. One apply and one destroy against the
emulator produced **565 requests**. Each one names its service in the SigV4
credential scope and its action in the request body or the `X-Amz-Target`
header, which gives 115 actions read off what the AWS provider *did* rather
than off what the configuration says.

Three of those are the argument for deriving rather than writing it by hand:

| Action | Why nobody would have included it |
|---|---|
| `sts:GetCallerIdentity` | Called through a data source even with `skip_requesting_account_id = true` on the provider |
| `ec2:GetInstanceUefiData` | The provider probes it while reading the launch template |
| `elasticloadbalancing:DescribeCapacityReservation` | A newer API the provider asks about unprompted |

The apply fails without the first. The other two are in the list because the
provider asked for them — see "not minimal" below.

S3 is the exception, and is the weakest part of the file. moto names S3
actions from **botocore operation names** rather than IAM action names: a
bucket `HEAD` is checked as `s3:HeadBucket`, which IAM does not have at all.
So the 22 S3 actions are mapped by hand from the 25 bucket request shapes the
recording captured, using documented IAM names, and the emulator is handed
`s3:*` instead of being asked to check them.

Note how many of those 22 are reads. `aws_s3_bucket` refreshes by asking the
bucket about every feature it might have — website, CORS, logging,
replication, accelerate, request payment, object lock — and a 403 on any of
them is an error rather than an absent configuration. That is why a
least-privilege S3 policy is larger than the resource count suggests.

## The upgrade, which is neither an apply nor a destroy

The 137 actions read off the recording covered the two things the
recording did. The documented upgrade on AWS is a third: bump
`vault_version` and apply again ([rolling-upgrades.md](rolling-upgrades.md)),
which updates the launch template in place and then starts an instance
refresh. A create and a destroy contain neither, so until 2026-11-27 an
identity holding this file could build the cluster and could not upgrade
it. The emulator refused the bump at `ec2:CreateLaunchTemplateVersion`,
and the fifth AWS session would have met the same refusal on item 9 of
its checklist, with a cluster already built.

Four actions were added, and they do not have the same standing:

| Action | Where it came from | Evaluated by |
|---|---|---|
| `ec2:CreateLaunchTemplateVersion` | The recording of a bump against the emulator, which the narrow identity failed on | The emulator, every PR |
| `autoscaling:StartInstanceRefresh` | terraform-provider-aws 5.100.0's `startInstanceRefresh`, called whenever the template version moves | Nothing |
| `autoscaling:CancelInstanceRefresh` | The same function, when a refresh is already running: it cancels that one and starts again | Nothing |
| `autoscaling:DescribeInstanceRefreshes` | The wait for that cancel to finish | Nothing |

The last three are read off provider source because moto does not
implement instance refresh: it answers `StartInstanceRefresh` with a 500,
and the provider retries that until it times out. So the bump in the suite
is targeted at the launch template, the refresh half of the upgrade is not
run, and the suite can only pin that the three names are in the file. The
fifth AWS session evaluates the first; the other two stay unevaluated even
then, unless somebody applies again while a refresh is still running.

The target has a second reason. The emulator reports a referenced
security group as `<account>/<sg-id>` and drops rule descriptions, so an
untargeted second plan offers to update six rules, and the identity is
refused `ec2:ModifySecurityGroupRules` for them. That action is not in
the file and was not added: the 2026-09-24 bump against a real account
reported one change, the launch template, and the six are the emulator
disagreeing with itself rather than the profile asking for anything.

## What keeps it true

[`tests/least-privilege-apply`](../tests/least-privilege-apply/run-tests.sh)
applies **and destroys** `terraform/aws` as an IAM user holding only this
policy, on every PR. The destroy matters: it is half of what an operator does,
and the half a policy written from an apply alone always misses.

Four negative cases remove one action each and require something to fail,
because a green run on its own is equally consistent with authorization never
having been switched on:

| Removed | Shape |
|---|---|
| `ec2:CreateVpc` | a create nothing works without |
| `ec2:DescribeImages` | a read — the AMI data source resolves before anything is created, so it fails the plan |
| `iam:GetRole` | a read of something the profile itself created |
| `ec2:CreateLaunchTemplateVersion` | an update: the apply succeeds without it, and the version bump after it does not |

Between the apply and the destroy it bumps `vault_version` as the same
identity and requires the launch template's `latest_version` to move by
one, not only the command to succeed: a bump that changes nothing also
succeeds, with every permission or none.

The suite also asserts the file names every action with no wildcard, lists
each once, and fits IAM's 6144-character managed-policy limit. It is at 4718,
so there is room, and when there is not the policy has to be split and these
instructions change.

## What this does not claim

**It is not minimal.** It is sufficient, derived from what the profile
*requests*, which is not the same as what it *requires*. The clearest
evidence is `ec2:DescribeNetworkAcls`: the provider asks for it, the apply
succeeds without it, and it is still in the file. It was the obvious third
negative case until the suite showed the apply passing without it.

Pruning properly means removing each of the 141 actions in turn and
re-running the apply — about six hours of emulated applies — and has not been
done. A bisecting version of that is the next narrowing worth having.

**It is not resource-scoped.** Every statement is `Resource: "*"`. This
narrows what the identity can do, not what it can do it to. The ARNs are not
known until apply time, and a resource-scoped version is separate work the
emulator cannot check either.

**It does not cover the state backend.** `terraform/aws/bootstrap` creates
the state bucket, and reading and writing state is a different identity
question from creating infrastructure — who may see the state is not who may
build the cluster. Mixing them would make a failure ambiguous, so
`tests/least-privilege-apply` uses a local backend and this policy carries no
`s3:GetObject` or `s3:PutObject` on the state bucket. That answer is the
bootstrap module's `state_policy` output: derived the same way, scoped to one
cluster's prefix, and, unlike this file's S3 statement, evaluated by the
emulator: for the five request shapes Terraform's backend makes, moto's S3
action names coincide with IAM's, and for the provider's twenty-five they
do not. See
[terraform-state.md](terraform-state.md#who-may-reach-the-state). An
identity that runs `init` as well as `apply` attaches both.

**It does not cover the teardown.** `scripts/teardown-cloud.sh` empties
the versioned snapshot bucket before it destroys, with
`list-object-versions` and `delete-objects`, and that needs
`s3:ListBucketVersions`, `s3:DeleteObject` and `s3:DeleteObjectVersion`.
None is in the file, because the recording behind it never wrote a
snapshot, so nothing read off it empties a bucket. As an identity holding
only this file the teardown stops at the listing, before `terraform
destroy` runs, and names the three actions. Until 2026-12-11 it read the
refusal as an empty bucket and went on to a destroy that would remove
most of the profile and then stop on `BucketNotEmpty`;
`tests/cloud-preflight` now fails if it does that again. Whether the three
belong in this file or in a statement attached only to whoever tears down
is undecided: they let an identity delete every snapshot in the bucket,
which building the cluster does not need. Nothing has evaluated them
against the emulator or against AWS.

**No real AWS account has seen it.** Every result above comes from an
emulator. moto's evaluator is an approximation of IAM's: no service control
policies, no permission boundaries, no resource policies, and no condition
keys. A green suite says the policy is not obviously short. It does not say
AWS agrees, and the S3 statement in particular has never been evaluated by
anything.

**It is AWS only.** The Azure role is below, and it was not built this
way.

## The order to do this in

1. Attach the policy to a non-administrator role.
2. Run the pre-flight. It will tell you what is missing before you spend
   anything.
3. Apply. If something is refused, the error names the action — add it, and
   open an issue so the file gains it for everyone.

Step 3 is the step that has never happened. Until it does, this file is a
careful derivation against an emulator rather than a tested policy.

## Azure: a role written from the profile, not read off an apply

Both Azure applies ran as Owner, which, as [cloud-apply.md](cloud-apply.md)
records, is a control-plane role carrying no data-plane access at all.
[`azure-terraform-apply.json`](../examples/policies/azure-terraform-apply.json)
is the narrower identity: a custom role naming 75 actions, no wildcard, no
data actions. It is assigned at subscription scope with the condition in
[`azure-terraform-apply-condition.txt`](../examples/policies/azure-terraform-apply-condition.txt),
and it is not usable without it.

**It is a weaker guarantee than the AWS file's, and should be read as
one.** Azure has no emulator here to apply against and no call like
`simulate-principal-policy`, so the AWS method is not available. The role
was written from the resource types `terraform/azure` declares, the action
for each checked against Microsoft's published operations list, and the
calls the provider makes beyond each type's own create, read and delete
read off terraform-provider-azurerm 3.117.1, the version the lock file
pins. That shows the role names an action for everything the profile
declares. It does not show Azure would authorize an apply with it.
Nothing has.

### Creating and assigning it

As somebody who can create roles and assignments (Owner, or User Access
Administrator for the assignment), once per subscription:

```bash
SUB="$(az account show --query id -o tsv)"
sed "s/00000000-0000-0000-0000-000000000000/${SUB}/" \
    examples/policies/azure-terraform-apply.json > /tmp/role.json
az role definition create --role-definition @/tmp/role.json

az role assignment create \
    --assignee-object-id "<object id of the identity that applies>" \
    --assignee-principal-type ServicePrincipal \
    --role "Vault Reference Terraform Apply" \
    --scope "/subscriptions/${SUB}" \
    --condition "$(cat examples/policies/azure-terraform-apply-condition.txt)" \
    --condition-version 2.0

# The provider registers resource providers itself unless told not to,
# and a narrow identity cannot. Register the seven the role uses once,
# here, and apply with ARM_SKIP_PROVIDER_REGISTRATION=true.
for ns in $(jq -r '.Actions[] | split("/")[0]' \
        examples/policies/azure-terraform-apply.json | sort -u); do
    az provider register --namespace "$ns"
done
```

Then, as the narrow identity, with `ARM_SKIP_PROVIDER_REGISTRATION=true`
exported, `./scripts/preflight-cloud.sh --cloud azure`. It accepts the role
by name and says plainly that it cannot see the condition.

The skip is not optional. azurerm 3.x registers a list of around seventy
namespaces it considers required, most of which this profile never uses,
and fails if any registration is refused. That is a provider default
rather than a need of the profile, which is why the answer is to register
the seven by hand rather than to put `register/action` in the role.

### Why subscription scope, and the condition

The profile creates its own resource group, so the role has to hold
`resourceGroups/write` somewhere above it, and the subscription is the
only such place. Everything else rides along at that scope.

The profile also creates three role assignments: Reader and Storage Blob
Data Contributor for the nodes' managed identity, and Storage Blob Data
Contributor for whoever applies, without which it cannot create the
snapshot container in an account that refuses keys. So the role needs
`roleAssignments/write`, and on its own that action is Owner by another
name: an identity that can create any assignment can assign itself Owner.
The condition allows the write and the delete only for the two built-in
role ids the profile actually assigns. The delete clause matters too: an
identity that can create an assignment and not remove it fails every
destroy.

What the condition leaves, stated because it is real:

- The identity can grant itself or anyone Storage Blob Data Contributor on
  **any storage account in the subscription**, and Reader on anything. The
  condition constrains which role, not which scope or which principal.
  Constraining the principal is possible and was not done: the principal
  is the nodes' managed identity, whose id does not exist until the apply
  creates it.
- `vaults/accessPolicies/write` at subscription scope lets it grant itself
  key and secret permissions on **any Key Vault in the subscription that
  uses access policies**. The profile needs it for its own vault, and
  Azure has no condition that narrows it.

A subscription holding nothing but this profile makes both moot. One
shared with other workloads should read them as the cost.

### Where each action came from

| Kind | How many | Source | Standing |
|---|---|---|---|
| A type's own read, write, delete, and its sub-resources' | 54 | The type | Spelled as published; the obvious part |
| Linked access: `subnets/join`, `backendAddressPools/join`, `probes/join`, `publicIPAddresses/join`, `natGateways/join`, `networkSecurityGroups/join`, `subnets/joinViaServiceEndpoint`, `userAssignedIdentities/assign` | 8 | ARM checks each on the resource referred to, not the one referring | Absent from the configuration as permissions, and the likeliest to be pruned as unused |
| Polling: `locations/operations/read` and `operationResults/read` for Network, Compute and Key Vault | 4 | ARM's long-running operation pattern | Authorized like any other GET |
| `resourcegroups/resources/read`, `locations/deletedVaults/read`, `roleDefinitions/read`, `subscriptions/providers/read`, `subscriptions/resources/read` | 5 | Read off provider source | Each a call the configuration does not show; the last is one of two reads for the provider's vault cache, kept because which one it lists was not confirmed |
| `storageAccounts/queueServices/read` | 1 | Inference | See below |
| `natGateways/read`, `/write`, `/delete` | 3 | The type | Not in Microsoft's published list at all |

The queue read is the weakest line in the file. The provider's storage
account refresh reads queue properties and static website settings on the
**data** plane, through Entra because `storage_use_azuread` is set, and a
refusal of either is an error rather than an absent setting. Both Azure
applies made those reads as Owner, holding no data role beyond Blob Data
Contributor, and both succeeded, so some action authorizes them. Which one
is a guess. This is the same shape as the AWS file's S3 statement:
`aws_s3_bucket` asks about every feature a bucket might have, and the
refresh is where both files are likeliest to be short.

`storageAccounts/listkeys/action` is left out on purpose. The refresh calls
it and tolerates a 403, and at subscription scope it would hand over the
keys of every storage account in the subscription.

The NAT gateway's three are what ARM checks, and Microsoft's generated
reference lists `natGateways/join/action` and nothing else for the type.
The check carries them as known omissions, and fails if the reference ever
lists them, so the exception cannot outlive its reason.

### What keeps the role covering the profile

[`tests/preflight-static`](../tests/preflight-static/run-tests.sh), on
every PR, through
[`check_azure_role.py`](../tests/preflight-static/check_azure_role.py).
That file holds a table from every `azurerm_` resource and data type to
the actions it needs, with the reason for each one that is not obvious,
and the suite fails if:

- the profile declares a type with no entry, which is what a new resource
  looks like, or the table has an entry for a type the profile dropped;
- the role grants an action the table does not account for, or lacks one
  it does;
- an action is not spelled exactly as Microsoft publishes it, case
  included (Azure would not mind; every comparison here would);
- the condition allows a different set of roles from the ones the profile
  assigns by name, in either clause.

Five cases break a copy of the repository and require the matching
failure: a private endpoint added to the profile, the scale set's
`userAssignedIdentities/assign/action` removed, a published name
re-cased, a role assigned that the condition does not know, and Owner
added to the condition's delete clause alone.

The published list is vendored as
[`azure-operations.txt`](../tests/preflight-static/azure-operations.txt),
extracted from the permission tables of the azure-docs repository for the
seven namespaces, so the check needs no network and does not move when
Microsoft's does. Refresh it by the same extraction when a namespace is
added; the check fails if the role names a namespace the file holds nothing
for.

### What it does not cover

- **The state backend.** The backend reaches the state through Entra,
  with `use_azuread_auth`, which needs Storage Blob Data Contributor on
  the state account. The bootstrap grants that to whoever ran it; a
  different identity needs it granted by somebody who can, at the state
  account rather than the subscription. Nothing in this role reaches the
  state, deliberately, for the reason the AWS state statement is separate.
- **The other Azure modules.** `terraform/azure/bootstrap` and
  `terraform/azure/audit-anchors` are applied once, by an administrator,
  and the second creates a role definition of its own.
- **The firewalls.** The Key Vault and the snapshot account refuse every
  address but the node subnet and `operator_ip_ranges`. The role says who;
  the address the narrow identity applies from still has to be listed.
- **Storage's long-running operations.** Network, Compute and Key Vault
  operations are polled under each namespace's own `locations/` path, and
  the role names those. Nothing mapped how a storage account's create is
  polled, so if the first apply is refused there, that is the first place
  to look.

**No Azure subscription has seen it.** The fourth observation in the
roadmap's plan to v1.0 is an apply and destroy of `terraform/azure` by an
identity holding only this role, and that is still a session away.
