# The cloud apply

**`terraform/aws` has been applied to a real account four times, on
2026-09-17, 09-24 and twice on 09-29. `terraform/azure` has been applied
twice, on 2026-09-28 and 09-29.**

Between them those sessions observed every item on the [verification
checklist](#the-verification-checklist) on AWS, and on Azure every item
that applies there except the PKI migration, and found roughly thirty
defects on the way: ten in the first AWS apply, nineteen in the first
Azure one. Each session is recorded below, starting with
[what the first apply settled](#what-the-first-apply-settled), and the
defects are in the [roadmap](roadmap.md). What none of them settled is
the same thing on both clouds: no identity narrower than an
administrator has driven any of it.

Everything outside the cloud profiles is tested — 80 assertions against a
real three-node cluster, promtool unit tests on the alert rules,
`terraform test` against mocked providers. But mocked providers confirm
that the configuration is *well-formed*, not that AWS accepts it. The gap
between those two things is the first blocker on the
[roadmap](roadmap.md), and it is the reason this document exists.

Part of that gap has since been closed for free.
[`tests/cloud-apply-emulated`](../tests/cloud-apply-emulated/run-tests.sh)
runs a real `terraform apply` of the AWS profile, through the real AWS
provider, against an implementation of the AWS API — so the profile is
applied and destroyed on every PR, and every request is built, sent and
answered. That settles the questions this document used to open with:
whether the configuration applies at all in one pass, whether every
reference resolves in an order Terraform can satisfy, whether the AMI
filter matches anything, and whether any value is refused outright.

It settles nothing below. An emulator implements the API, not the
service: nothing boots, no health check runs, no scaling group replaces
anything, and KMS returns plausible answers without performing
cryptography. Every item in the [verification
checklist](#the-verification-checklist) is a question about behaviour at
runtime, which is exactly what an emulator does not have. Azure has no
equivalent run at all, for the reasons
[below](#why-azure-has-no-emulated-apply).

That is why the real applies happened, and why the document still reads
as instructions rather than a report: the next apply should produce the
maximum amount of evidence, rather than discovering a missing SSH key
twenty minutes in and starting again tomorrow. The first one on each
cloud found its defects the expensive way; the sections below are so the
next one does not have to.

Three parts:

1. [`scripts/preflight-cloud.sh`](../scripts/preflight-cloud.sh) — what
   can be checked for free, before spending anything
2. The [verification checklist](#the-verification-checklist) — what to
   prove while it is up, in an order that survives things going wrong
3. [`scripts/teardown-cloud.sh`](../scripts/teardown-cloud.sh) — because
   `terraform destroy` on these profiles does not fully work

---

## Which profile this is written for

The commands are **AWS** unless an item carries an **On Azure** block.
Eight of the ten do — 1, 2, 3, 4, 5, 6, 9 and 10 — and the absence
of one means the item is genuinely identical, not that the Azure case was
skipped.

Item 4 is the one where Azure differs in the *assertion* rather than the
command, because its probe has no status-code matcher to check.

Both applies are separate v1.0 blockers ([roadmap](roadmap.md)); neither
settles the other. If you are only going to do one, do AWS first: it is
the profile with the broken default, so the pre-flight earns its keep
there.

Every Azure command below is written from `terraform/azure` and its
outputs. **None has been run against a live subscription** — that is the
blocker, and it applies to this document as much as to the profile.

---

## Why Azure has no emulated apply

Not because no Azure emulator exists. One does, and it was tried on
2026-09-16 before being turned down, so that the next person to find it
does not have to repeat the exercise to learn why this repository does
not use it.

**What was checked.** LocalStack for Azure ships as a public image,
`localstack/localstack-azure`, described as a preview and tagged only
`latest` and `dev`. Started without a `LOCALSTACK_AUTH_TOKEN`, it exits
within seconds with status 55 and `License activation failed!`, before
its health endpoint ever answers. LocalStack's pricing page listed no
plan that included Azure at all, the free licence for open-source
projects among them, and offered a waitlist instead. The other
candidate, azemu, was at v0.3 and covered resource groups, virtual
networks, storage and Key Vault.

**Why a token would not have changed the answer.** Three reasons, and
the last is the one that would survive LocalStack making it free:

- **The licence is checked at start, against LocalStack's service.**
  Every version here is pinned so that a red `main` points at a change
  in this repository. A job that cannot start without reaching a vendor
  turns their outage into our failure, and with no version tags the image
  can only be pinned by digest — which pins the code, not the licence.
- **A job that needs a secret cannot run on a pull request from a
  fork.** It would have to skip there, and a skipped job fails nothing.
  That is the quiet failure this repository exists to refuse.
- **It does not implement what makes Azure different.** Its service list
  has no virtual machine scale sets, no load balancer, no network
  security groups and no Network Watcher. Those carry peer discovery, the
  health probe and instance reconciliation — the three mechanisms with no
  AWS counterpart, and the reason the Azure apply is a blocker of its own.
  An emulated apply of `terraform/azure` would have to exclude exactly
  the resources most likely to be wrong, and could not claim what
  `tests/cloud-apply-emulated` claims: that the profile applies in one
  pass.

**What would reopen it.** An Azure emulator that starts without a
licence check, or one whose service list gains scale sets and load
balancers. The place to start would be `terraform/azure/bootstrap`,
not the profile: a resource group, a storage account, a container and a
role assignment, all four of which LocalStack listed. Two things are
unverified even there. The module pins `azurerm ~> 3.0`, and LocalStack
documents its `metadata_host` setup without saying which major version it
was tested against. And a storage account that refuses shared keys has
to authenticate through an emulated Entra ID, which nothing here has
tried.

Until then, the Azure side of this document is what it has always been:
the pre-flight, the checklist and the teardown, with nothing applied
beforehand.

---

## What the first apply settled

One session, 2026-09-17, in a sandbox account: `az_count=2`,
`node_count=3`, `t3.small`, us-east-1, about two hours and under a dollar.
Every fix named here is merged; the defects themselves are in
[roadmap.md](roadmap.md).

| Item | Result |
|---|---|
| 1. The instance boots and Vault starts | **Observed.** cloud-init `done`, `vault` active on all three, 1.17.2, Raft storage |
| 2. Auto-unseal, no human | **Observed**, after two KMS key policies had to be written: `Sealed false`, `Seal Type awskms`, and `Decrypt` by the node role in CloudTrail |
| 3. Raft `auto_join` finds the other nodes | **Observed**, after the node security group was allowed to send to its own members: three voters, autopilot healthy, failure tolerance 1 |
| 4. The load balancer keeps standbys in the pool | **Observed.** All three targets healthy; a standby answers 429 bare and 200 with `standbyok`, so the `200,429` matcher is a backstop that never fires — as this document already said |
| 5. The Ansible handoff | **Observed**, after four defects: the inventory filenames, where `group_vars` live, the package spelling, and the certificate paths. The SSM tunnel reached all three nodes from a laptop |
| 6. Snapshots reach the bucket | **Not reached.** The role is off by default and enabling it was out of scope for the session |
| 7. Restoring a snapshot works | **Observed** under the KMS seal: canary written, snapshot taken, canary hard-deleted, restore, canary read back |
| 8. PKI certificates and audit devices | **Not reached.** Both roles are off by default |
| 9. An instance refresh keeps quorum | **Not reached**, and blocked by item 10: a refresh replaces every node the same way a termination replaces one |
| 10. Losing a node | **Observed failing.** See below |
| The teardown | **Observed.** `teardown-cloud.sh` in one pass; afterwards no instances, NAT gateways, EIPs, load balancer or ASG remained. The `BucketNotEmpty` path was *not* exercised — no snapshot had been written, so the bucket was empty |

### The cluster is not self-healing

Item 10 is the one that justifies the architecture, and it failed.
Terminating the leader did everything the middle of this document
promises: a new leader was elected in seconds, the load balancer dropped
the dead target, and the autoscaling group launched a replacement inside
75 seconds.

The replacement never became a Vault node. cloud-init finished, and Vault
exited with `error loading TLS cert` because `/etc/vault.d/tls/` did not
exist, until systemd stopped retrying. **Certificates reach a node only
through an Ansible run, and they are named after instance ids that do not
exist until after the launch.** Nothing in the automated path issues one.

Recovering it takes two commands, and they worked:

```bash
./scripts/generate-cloud-certs.sh --cluster-name vault-reference --add-missing
cd ansible && ansible-playbook -i inventory/aws_ec2.yml playbooks/site.yml \
    --limit <new-instance-id>
```

`--add-missing` signs one more leaf with the CA already on disk and
already trusted, leaving every other node's material alone — the CA key
was being kept for exactly this and there was no mode that used it. On
2026-09-17 the leaf was cut by hand because the flag did not exist yet;
the node then unsealed through KMS and joined as a voter.
`scripts/configure-autopilot.sh` also ran against a live cluster for the
first time here, and the dead voter was pruned once the replacement
existed.

So auto-unseal and `auto_join` work at recovery time as well as at apply
time — but only after a person intervenes, which is what item 10 exists
to rule out. Two commands is better than the guesswork it replaced, and
it is still two commands: something has to notice the node exists.
Until a replacement can get its material without a person,
**blocker 1 stays open** and item 9 cannot be attempted.

The fix since: a replacement signs its own leaf at boot, from the
bootstrap CA published to SSM, with the same SANs its peers carry —
`scripts/issue-bootstrap-cert.sh` in user-data, fed by
`scripts/publish-bootstrap-ca.sh`. The design and what it gives up are in
[security.md](security.md#a-node-the-autoscaling-group-replaces). It was
tested with shims and real `openssl` before it was ever watched on a real
cluster — and it was watched on 2026-09-24, which is the next section.

---

## What the second apply settled

One session, 2026-09-24/25, same sandbox account and shape: `az_count=2`,
`node_count=3`, `t3.small`, us-east-1, about two hours and a few dollars.
It went in for item 10 and came out with items 9 and 10 both observed and
three defects that no test here could reach.

| Item | Result |
|---|---|
| 1–4 | **Observed again**, unchanged from 2026-09-17 and without a fix in between: cloud-init `done`, `sealed false` / `awskms` on all three, leader plus two voters, all three targets healthy |
| 9. An instance refresh keeps quorum | **Observed.** All three nodes replaced; the live-node count never fell below the quorum the voter count demanded. The trigger, though, was broken — see below |
| 10. Losing a node | **Observed passing.** The replacement signed its own certificate, auto-unsealed and joined Raft with nobody touching it |
| The CA key stays out of Terraform state | **Observed** against real SSM: `bootstrap_ca_key.value` is empty in the state object and the state holds no private key material |
| 5–8 | **Not reached**, as in 2026-09-17: snapshots to the bucket, a restore, PKI and audit on a real node |
| The teardown | **Observed.** One pass; afterwards a sweep of every enabled region found no instances, NAT gateways, EIPs, load balancers, volumes, ASGs, endpoints, log groups or SSM parameters. The `BucketNotEmpty` path was again not exercised — no snapshot was ever written |

### Item 10: the replacement healed itself

The leader was terminated at 00:00:57Z. A survivor took leadership, the
autoscaling group launched a replacement, and its boot log says the part
that had never been watched:

```text
[bootstrap-cert] Wrote /etc/vault.d/tls/vault.crt for i-037621b16856600af,
                 signed by the vault-reference bootstrap CA.
[bootstrap-cert] The CA key was never written outside a private directory,
                 and is now deleted.
```

It then auto-unsealed under `awskms`, joined Raft as a voter and went
`healthy` in the target group — about four minutes end to end, no human
step. In 2026-09-17 the same check needed `generate-cloud-certs.sh
--add-missing` and an `ansible-playbook --limit`.

**Blocker 1 closes here.** What it never reached is unchanged and is
listed above; none of it is about whether a node can replace itself.

### Item 9: quorum held, and the trigger did not fire

The documented way to start a refresh — bump `vault_version` and apply —
replaced nothing. `terraform/aws/compute.tf` referenced the launch
template as `"$Latest"`, a constant, so the autoscaling group never
changed and `instance_refresh` never fired. The apply reported `0 added,
1 changed, 0 destroyed` and `describe-instance-refreshes` was empty. That
is fixed; the refresh itself was then started with
`aws autoscaling start-instance-refresh` and watched to completion.

Sampling every 45 seconds, the third node's replacement is the whole
story:

```text
live 3  peers 3  voters 3  quorum 2
live 4  peers 4  voters 3  quorum 2   replacement joined as a NON-voter
live 4  peers 4  voters 4  quorum 3   promoted, with 4 live to carry it
live 3  peers 4  voters 4  quorum 3   old instance gone: no margin
live 3  peers 3  voters 3  quorum 2   pruned
```

`Successful`, 100%, three entirely new instance ids, and at no sample did
the live count fall below the quorum the voter count demanded.

Note the fourth line. There is a window — about 50 seconds here, bounded
by `dead_server_last_contact_threshold` — where three live nodes face a
quorum of three and a second failure would stop the cluster. That is the
mechanism working, not a defect, but it is not the "never rises above
three" this repository claimed until this session; the promotion happens
before the prune, not after.

### What it found

Three defects, all in code every existing test passes:

1. **`configure-autopilot.sh` could lock out its own pruning.** It
   derived `min_quorum` from every voter `list-peers` reported, including
   a terminated one — setting the floor one too high and forbidding the
   prune it had just enabled, then verifying its own write and reporting
   success. The floor now comes from voters `autopilot state` reports
   healthy.
2. **A version bump replaced nothing**, as above.
3. **This sequence never ran `configure-autopilot.sh`**, which is why the
   cluster met item 10 with `cleanup_dead_servers = false` and a 24-hour
   threshold. It does now.

Two smaller ones cost about twenty minutes between them: the playbook
command here omitted `--private-key`, and nothing said the AWS inventory
plugin needs `boto3` in the same Python that runs Ansible.

### What is still unproven

- Any identity narrower than an administrator, on either profile. That
  is now the whole of what item 8 leaves open, since the migration itself
  was observed on 2026-09-29.
- Whether `vault operator raft autopilot state -format=json` arrives bare
  or wrapped in `.data`: this session read that command in text form
  only. The script accepts both and says so; settle it next time.
- A refresh triggered the documented way, now that the trigger is fixed.
  What was watched was a refresh started from the CLI.

## What the third AWS apply settled

2026-09-29, same sandbox and shape: `az_count=2`, three `t3.small`,
us-east-1, about ninety minutes, well under a dollar. It went in for
items 6, 7 and 8, which three previous applies across two clouds had
skipped, and got all three.

| Item | Result |
|---|---|
| 1–5 | **Observed again**, unchanged |
| **6. Snapshots reach the bucket** | **Observed.** The leader took one with the instance role and uploaded it; both standbys logged that they skipped. `sse: aws:kms` under the auto-unseal key |
| **7. A restore works** | **Observed**, four for four, under a KMS seal — including the token check, which is what separates a restore from a merge |
| **8. Audit devices** | **Observed.** Two devices, cluster-wide, with the trail hashed: `"client_token":"hmac-sha256:5976…"` |
| 8. PKI migration | **Not reached, and not reachable** — see item 8 above. A tooling gap, not a cluster one |
| The object in the bucket restores | **Observed**, and it is not on the checklist at all — see below |
| The `BucketNotEmpty` teardown path | **Observed** on its first real run, with four objects in the bucket. Three previous applies never wrote one |

### The whole backup chain, not just the restore path

The drill takes its own snapshot, deliberately: fetching the newest
uploaded one would restore to before the canary existed, and the drill
could not then tell a working restore from a broken one. So the drill
proves the restore path and says nothing about the bucket.

The other half was done by hand and is worth repeating on the next apply.
Write a secret, make the leader's timer upload a snapshot, write a second
secret, then download that object and restore it:

```text
PASS  a secret written before the upload came back
PASS  a secret written after the upload is gone
seal: awskms   sealed: false   3 peers, all voters
```

Both assertions matter and neither is sufficient. The first alone passes
against a restore that did nothing; the second alone passes against a
restore that wiped the cluster. Together they say the object in S3 is a
real snapshot of a real cluster, decryptable through KMS, and that
restoring it replaces state rather than merging into it.

`docs/disaster-recovery.md` had listed this as the step nobody had run:
`tests/restore-from-object-store` does it against an emulated S3, which
settles the upload and the download and nothing about KMS or a cluster.

### Three things it found, none of which needed a failure

- **The load balancer is internal**, and nothing said so. See
  [Reaching the Vault API](deployment.md#reaching-the-vault-api). Every
  operator instruction here read `terraform output -raw vault_addr` and
  pointed a client at it, which from outside the VPC is
  `dial tcp 10.0.10.170:8200: i/o timeout`. The default is right; the
  documentation was missing.
- **The apply sequence never initialised Vault.** `vault operator init`
  appeared once, in an aside, and `configure-autopilot.sh` two lines
  earlier needs a live unsealed cluster. Following the sequence as written
  failed there.
- **Two Azure Bastion tunnels orphaned the previous evening** were still
  holding 18200 and 18201, more than a day after the resource group they
  reached was destroyed. The drill's port check waited for the port to
  *accept a connection* and could not tell its own tunnel from anyone's,
  so it would not have failed — it would have reported on a cluster that
  no longer existed. It refuses a held port by name now.

### And one open question closed

The packaged `vault.service` is **`Type=notify`** with
`NotifyAccess=main`, read off all three nodes. So `systemctl restart
vault` returns when Vault has signalled readiness rather than when systemd
has started the process, and `throttle: 1` on the restart handler is a
genuine rolling restart: each node is serving again before the next is
touched.

### A thing that reads as a failure and is not

**The audit log is empty on the standbys.** Two of three nodes have
`/etc/vault.d/audit/` with nothing in it, and the leader has both files
growing. That is correct: the device is cluster-wide configuration, but
each node writes only what it serves, and standbys forward almost
everything to the leader. An empty file on a standby is evidence the
cluster is working, not evidence the audit device is not.

## What the Azure apply settled

`terraform/azure` was applied to a real subscription on 2026-09-28, for
the first time. It could not have applied as written — not on that
subscription, not on any — and getting it to apply, configure,
initialize, self-heal and tear down took nineteen fixes.

**None was reachable by `terraform test` against mocked providers, and
none by the emulated apply.** All 30 Azure assertions passed throughout,
and still do. That is not a criticism of them: they check that the
configuration says what it means to say, which is a different question
from whether Azure accepts it.

### Settled

- **Auto-unseal through Key Vault.** Every node reported
  `type: azurekeyvault` and unsealed itself. Nobody held a key.
- **A replacement node signing its own certificate.** The node that
  finished the cluster was not provisioned by anyone:
  `automatic_instance_repair` created it while the cluster was being
  debugged. It read the bootstrap CA from Key Vault with its own managed
  identity, signed its leaf, deleted the CA key and joined. Its SANs
  included `IP Address:` for the load balancer, which matters below.
- **Raft peer discovery by scale-set enumeration** — the Azure mechanism
  with no AWS counterpart.
- **Reachability through Azure Bastion.** Every command in the session
  went through `az network bastion tunnel`.
- **The Entra-authenticated state backend.** `shared_access_key_enabled`
  is false, so the backend uses `use_azuread_auth` and a role assignment
  rather than an account key.

A second session on 2026-09-29 added three more, against a cluster
rebuilt from the same profile:

- **Snapshots reaching blob storage** under a managed identity, against
  an account with no key — checklist item 6.
- **A restore, checked four ways**, under a Key Vault seal — item 7, and
  the first restore of a cloud cluster here.
- **Audit devices enabled cluster-wide**, which is half of item 8.

Final state: three voters, `FailureTolerance: 1`, autopilot
`cleanup_dead_servers=true min_quorum=3`.

### The shape most of the failures shared

**A policy says who, a firewall says from where, and both have to allow
it.** Three resources failed on whichever half nobody had looked at:

- The Key Vault refused the nodes at the firewall
  (`ForbiddenByFirewall`) while their access policy had been correct
  from the start. The line that would have admitted the node subnet was
  a comment saying to add it "once the VM scale set exists".
- The snapshot account refused the operator at the network rule
  (`AuthorizationFailure`) while the role assignment was correct — it
  accepts data-plane traffic only from the node subnet, and Terraform
  runs somewhere else.
- The state account refused the provider outright
  (`KeyBasedAuthenticationNotPermitted`), because the module told the
  *backend* to use Entra and never told the provider.

**Owner is a control-plane role and carries no data-plane access at
all.** That is the sentence that would have saved the most time. Two of
the nineteen fixes were in fixes written earlier the same day for the
other half of the same problem.

### Three worth reading the detail on

**The storage account and its customer-managed key undo each other.**
`azurerm_storage_account_customer_managed_key` points the account's
encryption at the auto-unseal key; `azurerm_storage_account` does not
know that, reads back a `customer_managed_key` block it never declared,
and plans to remove it. Applying that resets the account to
Microsoft-managed keys, which makes the other resource plan to put it
back — on alternate applies, forever. **Nothing fails while that
happens.** Snapshots keep being written to an account whose encryption
key has silently changed hands, and the operator sees `1 to change`
removing a block they did not write.

**The inventory returned empty with exit 0.** `azure_rm` does not
enumerate scale sets unless asked — its own documentation says "defaults
to no VMSS fetch" — and every node in this profile is a scale set
instance. Three healthy, correctly tagged nodes were running throughout.
An empty inventory is exactly what an unbooted cluster looks like, so the
failure impersonates the thing it is not.

**A failed teardown leaves the cheap things.** The destroy stopped on
`CannotRemoveRuleUsedByProbeUsedByVMSS` *after* the Bastion, NAT gateway,
public addresses and scale set were gone and *before* the load balancer
and VNet. The portal showed a mostly-empty resource group, the expensive
lines were genuinely deleted, and a load balancer went on billing on the
strength of a run that had reported failure and was read as finished.
Sweep the subscription after a teardown; do not read the resource group.

### Two things that are properties, not defects

- **Azure accepts only RSA SSH keys** on a Linux scale set. `ed25519` is
  the sensible default everywhere else and is what the AWS profile uses,
  so bringing the same key over is the obvious move and it does not
  work. The pre-flight now says so before the bootstrap bills.
- **A broken cluster burns an instance every 30 minutes.**
  `automatic_instance_repair` replaced three nodes while Vault could not
  start, and each replacement arrived needing a bootstrap CA that a
  first apply has not published yet. That is the mechanism working, and
  it is worth knowing before you spend thirty minutes debugging.

### What Azure has still not proven

- The PKI half of item 8. Audit devices were observed on 2026-09-29;
  `migrate-to-vault-pki.sh --node-exec` across a live Azure cluster has
  not been, and the [roadmap](roadmap.md#the-plan-to-v10) lists it as the
  first half of item 2. Items 1 to 7 were observed, item 10's replacement
  arrived on its own through `automatic_instance_repair`, and item 9 has
  nothing to run on Azure. This entry said "nothing on the checklist"
  until 2026-11-27, with AWS's dates for items 9 and 10.
- Any identity narrower than an administrator, on either profile. Both
  have only ever been applied and operated as one.
- VNet flow logs. Azure blocked creating NSG flow logs on 2025-06-30 and
  `azurerm` 3.x cannot create the replacement, so `enable_flow_logs`
  defaults to false. That is a real reduction in posture, recorded as
  one. The fix is azurerm 4.x.
- Whether a Bastion tunnel survives a hard-killed ProxyCommand. ssh
  kills one outright when its master exits, so no `EXIT` trap runs; the
  fix took three leaked tunnels per run down to one, and reaping the
  rest at startup is not written yet.

---

## The fifth AWS session, as a narrower identity

Written on 2026-11-27, before the session rather than after it. Every
session so far ran as an administrator, so this one changes one thing
and keeps the rest: the same profile and the same checklist, with
Terraform driven by a role holding only what this repository says it
needs. The plan in [roadmap.md](roadmap.md#the-plan-to-v10) schedules it
for the fortnight to 2026-12-26.

It settles one table row there and part of another: `terraform/aws`
applied and destroyed by that identity, which is items 1 and 4 of the
road to v1.0, and the refresh started the documented way, which is the
line item 9 below left open on 2026-09-24.

**Which identity does what.** Only Terraform runs as the narrow role:
`init`, `plan`, `apply`, `destroy`, and the `terraform output` that
`terraform-to-ansible.sh` reads. Creating the role, the operational
scripts and the `vault` commands stay with whoever ran them before. Mixing
the two questions would make a refusal ambiguous, which is the same
reason the two policies are separate files.

### N1. The role, and nothing else, made by an administrator

```bash
terraform -chdir=terraform/aws/bootstrap output -raw state_policy \
    > state-policy.json
# Three policies on one role: the apply, the state, and the one-line
# permission that lets the pre-flight ask IAM about the role itself.
aws iam create-policy --policy-name vault-reference-terraform-apply \
    --policy-document file://examples/policies/aws-terraform-apply.json
aws iam create-policy --policy-name vault-reference-terraform-state \
    --policy-document file://state-policy.json
# Created now, attached at N6 and not before: N6 watches the teardown
# stop without it first.
aws iam create-policy --policy-name vault-reference-terraform-teardown \
    --policy-document file://examples/policies/aws-terraform-teardown.json
```

Attach both to a role with no other policy, plus an inline statement
allowing `iam:SimulatePrincipalPolicy` on that role's own ARN. The third
is a session aid, not something the profile needs, and it is the only
way the pre-flight's simulation runs as the role rather than warning;
record that it was there.

**Who may assume it.** The role trusts the account and, by condition,
only the administrator running the session. Naming the account rather
than the administrator directly is what lets this work when that
administrator is itself a role session: an IAM Identity Center role has
a generated name, and a trust policy's `Principal` takes no wildcard,
where `aws:PrincipalArn` in a condition does.

```bash
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
# The administrator's ARN as IAM sees it: an IAM user's ARN as is, or
# for Identity Center arn:aws:iam::<account>:role/aws-reserved/
# sso.amazonaws.com/AWSReservedSSO_<set>_* (the role, not the session).
ADMIN_ARN=arn:aws:iam::${ACCOUNT}:user/your-admin

cat > trust.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "AWS": "arn:aws:iam::${ACCOUNT}:root" },
    "Action": "sts:AssumeRole",
    "Condition": { "ArnLike": { "aws:PrincipalArn": "${ADMIN_ARN}" } }
  }]
}
EOF
aws iam create-role --role-name vault-reference-terraform \
    --assume-role-policy-document file://trust.json
for p in vault-reference-terraform-apply vault-reference-terraform-state; do
    aws iam attach-role-policy --role-name vault-reference-terraform \
        --policy-arn "arn:aws:iam::${ACCOUNT}:policy/${p}"
done
cat > simulate-self.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": "iam:SimulatePrincipalPolicy",
    "Resource": "arn:aws:iam::${ACCOUNT}:role/vault-reference-terraform"
  }]
}
EOF
aws iam put-role-policy --role-name vault-reference-terraform \
    --policy-name simulate-self --policy-document file://simulate-self.json
```

No path on the role. The pre-flight turns the assumed-role session ARN
back into `arn:aws:iam::<account>:role/<name>` to simulate against it,
and that rewrite drops a path.

**How the session becomes it.** A profile in `~/.aws/config` that
assumes the role from the administrator's own profile, so the CLI,
Terraform and the scripts all reach it the same way:

```ini
[profile vault-terraform]
role_arn = arn:aws:iam::<account>:role/vault-reference-terraform
source_profile = your-admin-profile
role_session_name = vault-fifth-session
region = us-east-1
```

```bash
# In the shell that runs Terraform, and only there.
export AWS_PROFILE=vault-terraform
aws sts get-caller-identity   # expect assumed-role/vault-reference-terraform/
```

Keep a second shell without it for everything the checklist leaves with
the administrator: creating and attaching policies, the operational
scripts and the `vault` commands. A refusal in the wrong shell reads as a
policy gap and is not one, so check the caller before recording any.

**What is not known yet:** how a long apply behaves across the
credential's expiry. When the administrator is itself a role session,
assuming this role is role chaining, and AWS caps a chained session at
one hour whatever the role's maximum. A profile with `source_profile`
re-assumes when the credential expires, and N3 and N5 can each run past
an hour; whether the provider picks up the new credential mid-apply is
something this session will see, not something anything here has
watched. If it does not, the refusal is an expired token, not a missing
action, and the next apply picks up where state left off.

The state bucket from 2026-09-17 survives teardown by design, so the
bootstrap is not re-applied. Its `state_policy` output is newer than the
bucket: run `terraform -chdir=terraform/aws/bootstrap apply` as an
administrator first if `output` does not have it, and expect that apply
to change outputs only.

### N2. The pre-flight, as the role

```bash
export TF_VAR_az_count=2 TF_VAR_ssh_key_name=your-key
./scripts/preflight-cloud.sh --cloud aws
```

**Expect:** `this identity is allowed all 141 actions the profile asks
for`. That number assumes the version-bump actions have merged (see
[least-privilege.md](least-privilege.md)); 137 means they have not, and
N5 will be refused.

**What it does not say:** anything about the state policy, which it does
not simulate, or about the S3 statement in practice. Simulation
evaluates names against `Resource: "*"`; whether the provider's 25 bucket
requests map onto those 22 names is what N3 finds out.

### N3. Init and apply, as the role

```bash
terraform -chdir=terraform/aws init -backend-config=backend.hcl
terraform -chdir=terraform/aws apply
```

**Expect a refusal, probably in S3.** The S3 statement was mapped by hand
from request shapes rather than derived, and it is the one part of the
file nothing has evaluated. Each refusal names an action: record the
action, the resource and the request beside it, add it to the file, and
apply again. A refusal here costs a re-apply, not a rebuild, because
everything before it is already in state.

**Failure that is not the policy:** `AccessDenied` on the state object or
its `.tflock` is the state policy, not the apply policy — the key is
`<cluster_name>/…`, and an identity scoped to another cluster's prefix
fails here by design. `KMS.AccessDeniedException` on the state is the
`kms:GenerateDataKey`/`kms:Decrypt` pair, the part of that policy no
recording could see.

Then the rest of [the apply sequence](#aws), as before and as an
administrator, **including the step for items 6, 7 and 8**. N6 needs a
snapshot in the bucket, and the bucket is empty until the timer writes
one.

### N4. The autopilot state's shape, on a cloud node

*Claimed by:* `scripts/configure-autopilot.sh`, which accepts both
*Never verified:* which one a cloud node's CLI emits

```bash
vault operator raft autopilot state -format=json | jq -c 'keys'
```

**Expect** a bare object whose keys are capitalised and include
`Servers`, which is what the script's comment records the 1.17.2 CLI
printing on 2026-09-25. `["data"]`, or lowercase keys, means the CLI on
the node differs from the one that comment describes. The script reads
both, so neither is a failure; the item exists so the comment can stop
saying "both" about a question one command answers.

### N5. Item 9 the documented way, as the role

```bash
export TF_VAR_vault_version=<newer>
terraform -chdir=terraform/aws apply
aws autoscaling describe-instance-refreshes \
    --auto-scaling-group-name <asg> --query 'InstanceRefreshes[0].Status'
```

Exported rather than `-var`, so N6's destroy plans against the version
the cluster runs.

**Expect:** the plan changes the launch template and the group and
nothing else, `describe-instance-refreshes` is no longer empty, and
[item 9](#9-an-instance-refresh-keeps-quorum-aws)'s samples hold: live
count never below the quorum the voter count demands.

**Failure looks like:** a refusal naming
`autoscaling:StartInstanceRefresh`, `CancelInstanceRefresh` or
`DescribeInstanceRefreshes`. Those three were read off provider source,
not a recording, because the emulator does not implement instance
refresh; this is the first thing to evaluate them. A plan offering to
update security group rules is also a finding: the emulator does that and
the 2026-09-24 account did not.

### N6. Teardown, as the role

```bash
./scripts/teardown-cloud.sh --cloud aws
```

**Expect it to stop before destroying anything, the first time.** The
role holds the apply and state policies and not yet the teardown policy,
so it has none of `s3:ListBucketVersions`, `s3:DeleteObject` or
`s3:DeleteObjectVersion`, and the script's `list-object-versions` is
refused. The script exits non-zero at the listing, before
`terraform destroy` runs, prints the refusal AWS gave, and names the
three actions. `tests/least-privilege-apply` watches that against the
emulator; AWS has not been seen doing it.

Record the refusal and which action it named. Then attach
`vault-reference-terraform-teardown` to the role and run it again.

**Expect** the script to log `deleting N Versions` for every snapshot
the timer wrote, then `deleting N DeleteMarkers` if the lifecycle rule
has expired any, and then the destroy. This is the first evaluation of
`s3:DeleteObjectVersion` by anything: the emulator checks a batch delete
as `s3:DeleteObject` alone, so a file without it passes there, and AWS
would refuse each key. Of the policy's scope, the bucket name must match
`*-vault-snapshots-*`; a refusal at the listing on the second run means
it does not.

**Failure looks like:** the script reaching `=== terraform destroy ===`
with the bucket not emptied, or looping on `delete-objects`. Either is a
defect in the script, not a missing permission. `delete-objects refused`
on the second run, naming `AccessDenied` per key, is a missing permission
and the file gains it.

### Recording it

One more record in the shape of the four above, and in the roadmap's
table the first row moves to observed only for what was watched. A
refusal fixed by adding an action is a finding, not a failure of the
session: it is the file gaining what only AWS could tell it.

## The second Azure session, as a narrower role

Written on 2026-12-25, before the session rather than after it, in the
shape of the AWS one above. Both Azure sessions ran as Owner. This one
changes the identity and finishes the checklist: `terraform/azure`
applied and destroyed by a service principal holding only
[`azure-terraform-apply.json`](../examples/policies/azure-terraform-apply.json)
under its condition, and the PKI half of item 8, which no Azure cluster
has run. The [roadmap](roadmap.md#the-plan-to-v10) schedules it for the
fortnight to 2027-01-09.

It settles two rows of the plan's table if everything it watches holds:
the migration across a live Azure cluster, and the apply by a role
narrower than Owner. It also asks one question the first sessions left
open, whether the storage account's encryption key stays where the
profile put it.

**Which identity does what.** Only Terraform runs as the service
principal: `init`, `plan`, `apply`, `destroy`, and the `terraform output`
that `terraform-to-ansible.sh` reads. Creating the role, `az login` for
the Bastion tunnels and the inventory, the operational scripts and the
`vault` commands stay with the administrator. The same reason as AWS: a
refusal in the wrong shell reads as a policy gap.

The Key Vault soft-deleted on 2026-09-28 purges on 2026-12-27. A session
after that date does not meet it; one before it still gets a fresh name,
because the suffix is random, and it still counts against the
subscription.

### Z1. The role and the principal, made by an administrator

Create the role and assign it with its condition as
[least-privilege.md](least-privilege.md#creating-and-assigning-it) gives
it, registering the seven namespaces in the same step. Then the
principal, and the two grants the role deliberately does not carry:

```bash
SUB="$(az account show --query id -o tsv)"
# Current az creates no role assignment unless --role is given; check
# with the list below rather than trusting the version you have.
SP_JSON="$(az ad sp create-for-rbac --name vault-reference-terraform \
    -o json)"
SP_APP_ID="$(jq -r .appId <<< "$SP_JSON")"
SP_OID="$(az ad sp show --id "$SP_APP_ID" --query id -o tsv)"
# The secret is printed once. Keep it out of shell history and out of
# any file in the repository; Z2 reads it from the terminal.
jq -r .password <<< "$SP_JSON"; unset SP_JSON

# The state lives in an account that refuses keys, so the backend reads
# it through Entra, and that is a data-plane role at the account. The
# apply role reaches nothing in the state account on purpose.
STATE_SA="$(terraform -chdir=terraform/azure/bootstrap output -raw \
    state_storage_account)"
STATE_RG="$(terraform -chdir=terraform/azure/bootstrap output -raw \
    state_resource_group)"
az role assignment create --assignee-object-id "$SP_OID" \
    --assignee-principal-type ServicePrincipal \
    --role "Storage Blob Data Contributor" \
    --scope "$(az storage account show -n "$STATE_SA" -g "$STATE_RG" \
        --query id -o tsv)"
```

Use `$SP_OID` as the assignee in the role assignment from
least-privilege.md. Record that the principal holds exactly two
assignments, `az role assignment list --assignee "$SP_OID" --all -o
table`, before going on.

**The firewall half.** The role says who; the Key Vault and the snapshot
account still say from where. Put the address the principal applies from
in `operator_ip_ranges`. The first apply's three firewall failures were
all this half.

### Z2. The pre-flight, as the principal

In the shell that runs Terraform, and only there:

```bash
read -rs ARM_CLIENT_SECRET; export ARM_CLIENT_SECRET
export ARM_CLIENT_ID=<SP_APP_ID> ARM_TENANT_ID=<tenant> \
    ARM_SUBSCRIPTION_ID=<SUB> ARM_SKIP_PROVIDER_REGISTRATION=true
# RSA: Azure refuses every other key type on a Linux scale set, and the
# pre-flight reads the key from here.
export TF_VAR_ssh_public_key="$(cat ~/.ssh/id_rsa.pub)"
az login --service-principal -u "$ARM_CLIENT_ID" \
    -p "$ARM_CLIENT_SECRET" --tenant "$ARM_TENANT_ID"
./scripts/preflight-cloud.sh --cloud azure
```

The `az login` is for the pre-flight, which reads the signed-in identity
through the CLI; Terraform reads the `ARM_` variables.

**Expect:** `the signed-in identity holds Vault Reference Terraform
Apply`, followed by the line saying the condition was not read. Neither
Owner nor User Access Administrator should appear. If it says Owner, the
shell is the administrator's.

**What it does not say:** whether any of the 75 actions is enough. Azure
has no simulation call; Z3 is the only evaluation the role gets.

### Z3. Init and apply, as the principal

```bash
terraform -chdir=terraform/azure init -backend-config=backend.hcl
terraform -chdir=terraform/azure apply
```

**Expect a refusal, probably in storage.** The role was written from the
profile and the provider's source, not read off an apply. The weakest
lines, in the order the apply would meet them: how a storage account's
create is polled, which nothing mapped; `storageAccounts/queueServices/read`
during the account's refresh, which is an inference; and the NAT
gateway's three, which Microsoft's list does not publish. Each refusal
names an action and a scope: record both and the resource being created,
add the action to the role and to `check_azure_role.py`'s table in one
change, `az role definition update`, and apply again. A refusal costs a
re-apply, not a rebuild.

**Failure that is not the role:** `AuthorizationFailure` or
`ForbiddenByFirewall` is the firewall half (Z1). `AuthorizationPermissionMismatch`
on the state blob is the state account's data role, not the apply role.
A refusal on `Microsoft.*/register/action` means the skip variable is not
exported in this shell.

**Failure that is the condition:** a refusal on `roleAssignments/write`
for one of the profile's three assignments. The condition admits Reader
and Storage Blob Data Contributor by role id; record the id the request
carried.

Then the rest of [the apply sequence](#azure), the Ansible run and
`publish-bootstrap-ca.sh` as the administrator, **including the step for
items 6, 7 and 8**.

### Z4. The encryption key stays where the profile put it

*Claimed by:* `ignore_changes = [customer_managed_key]` in
`terraform/azure/storage.tf`
*Never verified:* that it ends the alternation the first apply found

```bash
terraform -chdir=terraform/azure plan -detailed-exitcode; echo "exit $?"
SA="$(terraform -chdir=terraform/azure output -raw \
    vault_snapshot_storage_account)"
az storage account show -n "$SA" \
    --query '{source: encryption.keySource, key: encryption.keyVaultProperties.keyName}'
```

Run the pair twice, once straight after Z3 and once after an `apply`
that changes nothing.

**Expect:** exit 0 both times, and `Microsoft.Keyvault` with the
auto-unseal key's name both times. That is the observation the first
session could not make, because the fix was written during it.

**Failure looks like:** `1 to change` removing a `customer_managed_key`
block, or `keySource` reading `Microsoft.Storage` after the second
apply. Either means the account changed encryption keys while snapshots
kept arriving, which is the failure this item exists for. Do not apply
it away; record the plan.

### Z5. The PKI migration, across the Azure cluster

The node names are whatever the inventory calls them, and each needs a
port of its own through the Bastion, because every gate in the driver
runs from where you launch it:

```bash
cd ansible && ansible-inventory -i inventory/azure_rm.yml --list \
    | jq -r '._meta.hostvars | to_entries[]
        | "\(.key) \(.value.ansible_host)"'
cd ..
# One per node, each left running in a terminal of its own.
az network bastion tunnel --name <bastion> --resource-group <rg> \
    --target-resource-id <ansible_host of node 1> \
    --resource-port 8200 --port 18201
```

All of Z5 runs in the administrator's shell: every connection goes
through the Bastion, which needs that shell's `az login`.

The role has to be on the nodes first: `vault_pki_enabled=true` in the
playbook run, or the first node reports a missing file. Pass
`vault_pki_alt_names=localhost,{{ vault_pki_cluster_servername }}` with
it, as the fourth AWS apply did: the default asks for the bare node name,
which the role refuses, and the renewal below would fail on it. Re-run
`terraform-to-ansible.sh --cloud azure --force` before the playbook and
check the generated file has `vault_pki_extra_ip_sans` holding the load
balancer's address; a file generated before 2026-12-25 does not.

```bash
./scripts/bootstrap-pki.sh     # once, before any of this
NODES=<name1>=127.0.0.1:18201,<name2>=127.0.0.1:18202,<name3>=127.0.0.1:18203
EXEC="./scripts/pki-node-exec.sh"
EXEC="$EXEC --inventory ansible/inventory/azure_rm.yml"
EXEC="$EXEC --private-key ~/.ssh/id_rsa"
EXEC="$EXEC --node {node} --"
./scripts/migrate-to-vault-pki.sh \
    --nodes "$NODES" --node-exec "$EXEC" --dry-run
```

**Expect the dry run to refuse a name, with nothing changed.** It
test-issues every node's carried set before planning anything. The
bootstrap leaf carries the VM name as a DNS SAN, which the role does not
cover and nothing on a cloud profile verifies: drop it with one
`--drop-san <name>` per node. **If the refusal names the common name
instead**, stop the item there and record it. A uniform scale set names
its instances `<scale set>_<n>`, the driver asks for `<name>.vault.internal`,
and Vault's roles refuse an underscore in a hostname by default. Nothing
here has seen what the inventory calls these nodes or what Vault says
about it, and widening the role mid-session is not the fix.

Then drop `--dry-run`. **Expect** the issuer to change on every node to
the Vault PKI CA, three voters throughout, and each node's served SANs to
include the load balancer's address:

```bash
echo | openssl s_client -connect 127.0.0.1:18201 2>/dev/null \
    | openssl x509 -noout -issuer -ext subjectAltName
```

**Then one renewal, because migrating is not renewing.** The timer renews
inside the last day of a 72-hour leaf, so a session will not see it on
its own. On one node:

```bash
./scripts/pki-node-exec.sh --inventory ansible/inventory/azure_rm.yml \
    --private-key ~/.ssh/id_rsa --node <name1> -- \
    systemctl cat vault-cert-renew.service
```

Check the `--ip-sans` line carries the load balancer's address, then run
the playbook again with `vault_pki_renew_within_days=3` so the next
start renews, start the unit the same way, and repeat the `s_client`
check. **Expect** a new serial with the address still in it. Put the
default back afterwards.

**Not observed by this:** a client verifying through the load balancer.
A node dialling its own internal load balancer's frontend fails whenever
the flow is sent back to itself, which Azure does not support, so a check
from a node is not a test; and the operator reaches the nodes only
through the Bastion. The SAN on the wire is the
observation; record it as that.

### Z6. Teardown, as the principal

```bash
./scripts/teardown-cloud.sh --cloud azure
```

**Expect** the destroy to finish, including the three role assignments,
which is the condition's delete clause being evaluated for the first
time, and the Key Vault soft-deleted rather than gone. An assignment the
principal can create and not remove fails here, after everything else.

**Failure looks like:** `CannotRemoveRuleUsedByProbeUsedByVMSS`, which
the script handles by destroying the scale set first; seeing it means
that step did not run. A refusal on any `delete` action is the role being
short and is recorded like Z3's.

Then sweep the subscription rather than reading the resource group, as
[Tearing down](#tearing-down) says, and remove the principal's secret:
`az ad sp credential reset` with no output kept, or delete the principal
if no further session is planned.

### Recording the Azure session

A record in the shape of the Azure one above. In the roadmap's table the
two Azure rows move to observed only for what was watched: the role row
when Z3 and Z6 completed as the principal, the PKI row when Z5's swap
held three voters. A refusal fixed by adding an action is a finding, not
a failure of the session. A refusal of the common name at Z5 leaves the
PKI row open and is the next fortnight's work.

---

## Before you apply

```bash
export TF_VAR_az_count=2 TF_VAR_ssh_key_name=your-key
./scripts/preflight-cloud.sh --cloud aws
```

It checks tooling, resolves your identity (and prints *which account* you
are about to spend money in), validates the inputs that fail late,
estimates cost, names what a teardown will not remove, and runs
`terraform plan`. It applies nothing. It exits non-zero only on
failures — warnings are things to have read, not things to fix.

**Set inputs in the environment, not with `-var`.** The pre-flight checks
the values `terraform` in the same shell will use — a `TF_VAR_*`, else
the default — and cannot see a `-var` on a command that has not run yet.
This document used to pass the key with `-var` on the apply, so the
pre-flight read the empty default, warned about it on every correct run,
and never looked the key pair up. The first real account is what showed
it. Exported once, the same values reach the plan, the apply and the
teardown's `destroy`.

**Run it twice.** The plan needs an initialised backend, and the backend
needs the bucket the bootstrap module creates, so a first run before
bootstrap checks everything *except* whether the profile plans — and
says so. Run it again after `init`, before the apply.

The failures it exists to catch, all of which cost money to discover
otherwise:

| Check | Why it is worth catching early |
|---|---|
| `ssh_key_name` is empty | **The apply succeeds** and produces instances nobody can log into. Every item in the checklist below needs a shell on a node, and the Ansible layer needs SSH specifically — the tunnel carries it, it does not replace it. |
| `session-manager-plugin` is missing | The AWS CLI execs it to open a Session Manager tunnel, which is how the playbook reaches a node with no public address. Every connection fails naming the plugin rather than the thing you were doing. |
| The key pair does not exist in this region | The apply fails at instance launch — after the VPC and NAT gateways are already billing. |
| Elastic IP quota | One EIP per NAT gateway, one NAT gateway per AZ, default limit 5. Three zones plus anything already in the account can exceed it. |
| Azure role assignment permission | The profile creates a role assignment, which needs Owner or User Access Administrator. Contributor applies most of the profile and *then* fails. |
| The Azure subscription is not offered `vm_size` | `NotAvailableForSubscription` is about the subscription, not the region, and a `Location` restriction rules out every zone in it. The apply fails creating the scale set, after the VNet, NAT gateway, load balancer and Bastion are billing. A quota increase does not lift it. |
| Azure vCPU quota, regionally and per family | Two separate ceilings. A fresh subscription gets 4 vCPUs for the whole region against a profile wanting 6, and several families capped at 0 — which looks like plenty of room right up to the request. |
| Azure Standard public IP quota | The NAT gateway takes one and the Bastion takes one, and a fresh subscription is given three. A third goes to the load balancer if `internal_lb` is false. |

The `ssh_key_name` one is not hypothetical: `terraform/aws/variables.tf`
ships it empty, so the default AWS apply produces an unreachable cluster.

Reaching the nodes at all is worth reading before the session rather than
during it — the nodes are in private subnets with no inbound 22, and the
AWS inventory tunnels SSH through Session Manager to get to them. See
[deployment.md](deployment.md#reaching-the-nodes) for what that needs.
Azure's inventory tunnels too, through `az network bastion tunnel` and
`scripts/bastion-proxy.sh`; that path has sixteen shim assertions behind it
and has never carried a connection to a real Bastion.

### A fresh Azure subscription is the hostile case

Preparing the Azure apply on 2026-09-25 found that a new subscription
cannot run this profile at its defaults, and that none of it was visible
until the pre-flight was taught to look:

- **4 vCPUs for the whole region.** `node_count = 3` at the default
  `Standard_B2s` wants 6.
- **The B-series was `NotAvailableForSubscription`** in every region
  checked — `Location` *and* `Zone` restrictions, so no zone was left to
  try. `Standard_B1ms`, `Standard_A1_v2`, `Standard_F1s` and
  `Standard_DS1_v2` were all restricted in `westus2`.
- **Two VM families were capped at 0** while the regional total showed
  headroom, which is why the two ceilings are checked separately.
- **Three Standard public IPv4 addresses**, which is exactly enough for
  the NAT gateway and the Bastion and nothing else.
- **Only RSA SSH keys.** Azure refuses every other type on a Linux scale
  set — `the provided ssh-ed25519 SSH key is not supported` — and ed25519
  is both the sensible default and the key the AWS profile uses, so
  carrying the same one over is the obvious move and it does not work.
  Generate a second key with
  `ssh-keygen -t rsa -b 4096 -f ~/.ssh/id_rsa_azure`, and remember the
  playbook then needs `--private-key ~/.ssh/id_rsa_azure`. This is not a
  subscription limit and does not vary: it applies to every Azure apply.

What fit was three nodes of `Standard_F1als_v7` in `westus2` — 1 vCPU and
2 GiB each, zonal in 1, 2 and 3, premium disks supported, its family
limit 4:

```bash
export TF_VAR_location=westus2 TF_VAR_vm_size=Standard_F1als_v7
```

Read those as an example of what to check, not as settings to copy: which
sizes a subscription is offered varies by subscription and changes over
time. The pre-flight reports the current answer for whatever `vm_size` and
`location` are set, and fails rather than warns when the apply cannot
succeed.

---

## What it costs

Estimates for comparison, not a quote. Run the pre-flight for the numbers
matching your own variables.

### AWS, at defaults (`az_count = 3`, `node_count = 3`)

| Line | Approx / month |
|---|---|
| 3 NAT gateways | ~$99 |
| 3 × `t3.small` | ~$45 |
| Network load balancer | ~$16 |
| KMS key | ~$1 |
| EBS, S3, flow logs | a few dollars |
| **Total** | **~$160/month, ~$0.22/hour** |

### The AWS lever: `az_count`

**It is the dominant cost, and it is not the node count.**
`terraform/aws/network.tf` creates one NAT gateway per availability zone,
each with an hourly charge plus data processing. At defaults they are
roughly 60% of the bill — more than the Vault nodes.

```bash
export TF_VAR_az_count=2
```

Two zones cuts the estimate to ~$128/month and still exercises Raft
`auto_join`, auto-unseal, the load balancer, and the Ansible handoff.

**Two is the floor, not one.** `terraform/aws/variables.tf` requires
`az_count` between 2 and 4, so `az_count=1` is rejected before
anything is created — this document recommended it for several releases
and it never worked. `terraform/azure/variables.tf` enforces the same
floor on `availability_zones`, for the reason both give: a cluster that
cannot survive losing a zone is not the architecture described here.

So the lever saves less than it looks like it should — one NAT gateway,
about $33/month. Use `az_count=2` for a first apply; if it works, the
second apply at `az_count=3` is the interesting one.

### Azure, at defaults (`availability_zones = ["1","2","3"]`, `node_count = 3`)

| Line | Approx / month |
|---|---|
| 1 NAT gateway | ~$33 |
| 3 × `Standard_B2s` | ~$90 |
| 3 × 64 GB Premium OS disk | ~$27 |
| Standard load balancer | ~$18 |
| Key Vault, storage, flow logs | a few dollars |
| **Total** | **~$170/month** |

**The lever is not the zone count.** `terraform/azure/network.tf` creates
one NAT gateway for the whole VNet rather than one per zone, so zone
spread is free here and shrinking `availability_zones` saves nothing.
`--az-count` does nothing on this profile and the pre-flight says so.

The largest line is compute, and `node_count` cannot go below 3 and stay
a Raft majority. That leaves size: `vm_size = "Standard_B1ms"` roughly
halves the compute line and `os_disk_size_gb = 32` halves the disk line,
at the cost of giving Vault less memory than the thing it is meant to
demonstrate. For a few hours that trade is fine.

Worth noticing that the two profiles land in the same range and get there
differently: on AWS the network is the bill, on Azure the compute is.
Cost-cutting advice does not transfer between them.

### The real risk is not the apply

At ~$0.22/hour at defaults, an afternoon of testing is a few dollars.
**An apply left
running over a weekend is $35, and an apply forgotten is $160/month
indefinitely.** Set a calendar reminder before you start, not after.

---

## The apply sequence

### AWS

```bash
# In the environment, so the pre-flight checks what the apply will use.
export TF_VAR_az_count=2 TF_VAR_ssh_key_name=your-key
./scripts/preflight-cloud.sh --cloud aws

# Once per account, before the first apply. Creates the bucket the next
# command keeps its state in — see terraform-state.md.
terraform -chdir=terraform/aws/bootstrap init
terraform -chdir=terraform/aws/bootstrap apply
terraform -chdir=terraform/aws/bootstrap output -raw backend_config \
    > terraform/aws/backend.hcl

terraform -chdir=terraform/aws init -backend-config=backend.hcl

# Again: the first run could not plan without the backend.
./scripts/preflight-cloud.sh --cloud aws

terraform -chdir=terraform/aws apply
./scripts/terraform-to-ansible.sh --cloud aws   # outputs -> group_vars

# Issued now, not before: the filenames follow inventory_hostname, which
# is an instance id. See deployment.md#certificates.
./scripts/generate-cloud-certs.sh --cluster-name vault-reference

# --private-key is not optional: the SSM tunnel carries the session, it
# does not authenticate you. Without it every host fails with
# "Permission denied (publickey)" after the tunnel connects, which reads
# like a tunnel problem and is not. See deployment.md#reaching-the-nodes
# for that and for the boto3 the inventory plugin needs.
cd ansible && ansible-playbook -i inventory/aws_ec2.yml \
    --private-key ~/.ssh/<your-key>.pem playbooks/site.yml
cd ..

# THE LOAD BALANCER IS INTERNAL. terraform/aws/variables.tf defaults
# internal_lb = true, so `terraform output -raw vault_addr` is a name
# resolving to a private address and a client outside the VPC gets
# "dial tcp 10.0.10.170:8200: i/o timeout". Forward a port instead. This
# is the Azure position exactly; the difference is only that Azure's docs
# said so. Leave this running in another terminal.
aws ssm start-session --target <an-instance-id> \
    --document-name AWS-StartPortForwardingSession \
    --parameters "portNumber=8200,localPortNumber=18200"

# Then, in this one. 127.0.0.1 verifies: every leaf carries DNS:localhost
# and IP:127.0.0.1, so nothing here needs -tls-skip-verify.
export VAULT_ADDR=https://127.0.0.1:18200
export VAULT_CACERT="$PWD/ansible/files/tls/ca.crt"

# Nothing before this point initialises Vault, and everything after it
# needs a live unsealed cluster. Under a KMS seal this returns RECOVERY
# keys, not unseal keys -- they are what generate-root and rekey need, and
# this file is the only copy. The nodes unseal themselves; no key is held
# by a person at any point.
umask 077
vault operator init -format=json > ~/vault-aws-init.json
export VAULT_TOKEN="$(jq -r .root_token ~/vault-aws-init.json)"

# So a node the autoscaling group launches later signs its own
# certificate at boot. Item 10 is where that gets watched.
./scripts/publish-bootstrap-ca.sh --cluster-name vault-reference

# Vault ships cleanup_dead_servers = false, so a replaced node stays a
# voter forever and item 9's refresh walks the cluster out of quorum.
# This sequence did not run it until 2026-09-24, which is why item 10
# left a dead voter behind that afternoon. Once per cluster.
./scripts/configure-autopilot.sh
```

### Then, for items 6, 7 and 8

The sequence above leaves a cluster that cannot reach three of the
checklist items, because `vault_snapshots_enabled` and
`vault_audit_enabled` both default to `false` — deliberately, since both
change a cluster's availability or trust characteristics, and each role's
`defaults/main.yml` says so at length.

That is one step, and it is the step that did not happen on any of the
first three applies. It is written down here for that reason.

```bash
# VAULT_ADDR, VAULT_CACERT and VAULT_TOKEN are already set if you are
# continuing from the sequence above — the forwarded port, not the load
# balancer, which is internal.
#
# dr-drill-cloud.sh is the exception and needs no help: it opens its own
# forward, because a snapshot is served by the leader alone and the one
# you have open may not be it. Stop the forward above before running it,
# or it will collide on 18200.

# The snapshot job needs a credential of its own. The instance role gets
# the file into the bucket; this is what gets the snapshot out of Vault,
# and it is why the role takes a role_id and secret_id rather than a
# token sitting in a file on every node forever.
./scripts/bootstrap-approle.sh --role vault-snapshot \
    --policy-file examples/policies/snapshot.hcl
ROLE_ID="$(vault read -field=role_id auth/approle/role/vault-snapshot/role-id)"
SECRET_ID="$(./scripts/rotate-secret-id.sh --role vault-snapshot)"

# A file rather than -e on the command line: an --extra-var is visible in
# `ps` to every account on the control machine and lands in shell history.
umask 077
cat > /tmp/enable.yml <<EOF
vault_snapshots_enabled: true
vault_snapshots_role_id: ${ROLE_ID}
vault_snapshots_secret_id: ${SECRET_ID}
vault_audit_enabled: true
vault_audit_token: ${VAULT_TOKEN}
EOF

cd ansible && ansible-playbook -i inventory/aws_ec2.yml \
    --private-key ~/.ssh/<your-key>.pem playbooks/site.yml \
    -e @/tmp/enable.yml
cd .. && shred -u /tmp/enable.yml
```

Enabling audit restarts Vault, because the drop-in that lets it write its
own log changes the mount namespace and that is built at start. The task
is `throttle: 1`, so one node at a time — without that the linear strategy
restarts all three together and a three-node Raft cluster with no node
running has no leader and no quorum. Nothing had that throttle until
2026-09-29, and auto-unseal is the reason nobody had noticed.

`vault_audit_token` needs `sudo` on `sys/audit`, which in practice means
the root token. That is the honest state of it: no identity narrower than
an administrator has been tried against either profile, and it is on the
roadmap as its own item rather than pretended away.

### Azure

```bash
./scripts/preflight-cloud.sh --cloud azure

# Once per subscription, before the first apply.
terraform -chdir=terraform/azure/bootstrap init
terraform -chdir=terraform/azure/bootstrap apply
terraform -chdir=terraform/azure/bootstrap output -raw backend_config \
    > terraform/azure/backend.hcl

terraform -chdir=terraform/azure init -backend-config=backend.hcl
terraform -chdir=terraform/azure apply \
    -var "ssh_public_key=$(cat ~/.ssh/id_ed25519.pub)"

# Writes group_vars, including the Bastion's name and resource group --
# which is what the inventory's ProxyCommand reads. Without this step
# every connection fails on an undefined variable.
./scripts/terraform-to-ansible.sh --cloud azure

# Every connection tunnels through Azure Bastion: the nodes have no
# public address and 22 is open from the Bastion subnet alone. Needs
# `az login` in this shell, not just Terraform credentials.
cd ansible && ansible-playbook -i inventory/azure_rm.yml \
    --private-key ~/.ssh/id_ed25519 playbooks/site.yml
cd ..

# So an instance the scale set creates later signs its own certificate at
# boot, from the CA in this cluster's Key Vault. Needs Set on secrets,
# which your own identity has and the nodes' does not.
KV="$(terraform -chdir=terraform/azure output -raw \
    vault_autounseal_key_vault_name)"
./scripts/publish-bootstrap-ca.sh --cloud azure \
    --cluster-name vault-reference --key-vault "$KV"

# Vault ships cleanup_dead_servers = false, so a reconciled instance
# stays a voter forever. Once per cluster; see rolling-upgrades.md.
./scripts/configure-autopilot.sh
```

`ssh_public_key` has no default and Azure will not create a Linux scale
set without either a key or a password, so this profile cannot produce
the unreachable cluster its AWS counterpart can.

Until 2026-09-25 it produced a differently unreachable one: the nodes have
no public address, and nothing routed to them. The inventory resolved a
private IP with no path to it, so the playbook could not run from outside
the VNet and a node that failed to start could not be looked at.
`terraform/azure/bastion.tf` adds the way in — Azure Bastion, Standard
SKU, tunnelling enabled, with 22 open to the nodes from the Bastion subnet
alone — and `scripts/bastion-proxy.sh` wraps it into a ProxyCommand. It
costs about $0.19/hour and is on by default, on the grounds that an apply
producing a cluster nobody can configure is the more expensive mistake.
None of it has been applied.

`terraform/aws/audit-anchors` is a third root module, applied the same
way and equally once — but only if you want the audit anchors shipped off
the box. It is deliberately not part of either sequence above: it belongs
in a different account from the cluster if you can manage one, and
read **AWS: the audit anchor bucket cannot be emptied at all** under
Tearing down before applying it. See [audit.md](audit.md).

The bootstrap step is once per account or subscription, not once per
cluster — one bucket holds every cluster's state, separated by key. Skip
it and `init` fails naming the bucket that is missing, which is the
failure you want: the alternative, a backend pointing at nothing that
quietly creates an empty state, produces a `plan` offering to build a
cluster you already have.

Terraform brings up infrastructure and cloud-init starts Vault.
Ansible configures what a running cluster needs: snapshots, audit
devices, PKI node certificates, hardening.

Note that `terraform-to-ansible.sh` writes **group_vars, not an
inventory**. The inventory is dynamic (`ansible/inventory/aws_ec2.yml`) and
discovers instances by tag, because a static inventory goes stale the
moment the scale set replaces a node — and goes stale silently. That
distinction matters for the next section: they are two separate things
to verify, and only one of them is a file you can read.

---

## The verification checklist

This is the point of the exercise. Each item is a claim this repository
currently makes **without evidence** — it passes tests against shims or
mocked providers, and has never been observed against a real cloud API.

Work top to bottom. The order is deliberate: each item depends on the
ones above it, so a failure tells you where the chain broke rather than
leaving you with a cluster that does not work for unclear reasons. The
destructive checks are last, after everything non-destructive has been
recorded.

Record the actual output. "It worked" is not evidence; a pasted
`vault status` is.

### 1. The instance boots and Vault starts

*Claimed by:* `terraform/aws/templates/user-data.sh.tftpl`,
`terraform/azure/templates/cloud-init.sh.tftpl`
*Never verified:* the template renders to a valid script on a real AMI

```bash
ssh ec2-user@<node>
sudo cloud-init status --long        # expect: status: done
sudo systemctl status vault
sudo journalctl -u vault --no-pager | head -50
```

**Failure looks like:** cloud-init reports `error`, or Vault is not
installed at all. Everything below depends on this.

**On Azure** the admin user is `azureuser` (`admin_username`), and
cloud-init writes its transcript somewhere else:

```bash
ssh azureuser@<node>
sudo cloud-init status --long
sudo tail -50 /var/log/cloud-init-output.log
sudo systemctl status vault
```

Getting to the node is its own problem. The AWS profile leaves nodes
reachable through SSM Session Manager with no inbound port 22; the Azure
profile has no equivalent, so decide on a bastion or Azure Bastion before
you need one, not after the cluster is up and unreachable.

### 2. Auto-unseal, with no human involved

*Claimed by:* `docs/auto-unseal.md`, the `seal` stanza in the templates
*Never verified:* the instance role actually grants what KMS needs

```bash
vault status        # expect: Sealed = false, Seal Type = awskms
```

**This is the highest-value single check in the list.** It proves the
instance profile, the KMS key policy, and the seal configuration all
agree — three things configured in three different files that have never
been reconciled against a real API.

**Failure looks like:** Vault running but sealed, with an
`AccessDenied` from KMS in the journal.

**On Azure** the expected value is `Seal Type = azurekeyvault`, and the
three things that must agree are different ones: the user-assigned
managed identity, the Key Vault **access policy**, and the `seal` stanza.
There is no instance profile involved.

```bash
vault status        # expect: Sealed = false, Seal Type = azurekeyvault
az keyvault key show --vault-name <kv> --name <key> -o table
```

**Failure looks like** a 403 from Key Vault in the journal. Ordering is
the thing nobody has watched: `terraform/azure/compute.tf` creates the
access policy before the scale set precisely so the first boot can
unseal, and that dependency has been reasoned about and never observed.

### 3. Raft `auto_join` finds the other nodes

*Claimed by:* the `retry_join` stanza
*Never verified:* **this is where a real bug was already found.** Azure's
go-discover provider rejects a mix of `tag_name`/`tag_value` and
`resource_group`; the merged configuration passed both until it was
fixed by reading the provider source. That bug was invisible to every
test we have, because a shim written from the same assumption as the
code confirms the assumption.

```bash
vault operator raft list-peers
```

**Expect:** every node, exactly one `leader`, the rest `follower`, all
`voter`.

**Failure looks like:** one node listing only itself — each node formed
its own single-node cluster and each thinks it is the leader. Check the
journal for the discovery query and what it matched. On AWS that query is
over EC2 instance tags.

**On Azure it is not a tag query at all.** `retry_join` matches on
resource group plus scale set name, because go-discover rejects a mix of
the two selector styles — which is the bug above, and why the
configuration looks the way it does. Two things follow that do not apply
to AWS:

- **It requires Uniform orchestration.** A Flexible scale set returns
  nothing and reports no error, so the symptom is three single-node
  clusters and a clean log.
- **Zero instances is not an error to go-discover.** An empty result and
  a result it never asked for look identical from the journal, so read
  the query itself rather than only its outcome.

### 4. The load balancer keeps standbys in the pool

*Claimed by:* `terraform/aws/lb.tf:39-48` (`matcher = "200,429"`)
*Never verified:* that a real target group treats 429 as healthy

```bash
aws elbv2 describe-target-health --target-group-arn <arn>
```

**Expect:** every node `healthy` — not just the leader.

This is the check people skip, and it fails quietly. If the matcher were
wrong, standbys would show `unhealthy`, the cluster would still serve
every request through the leader, and nothing would look broken until
the leader went away.

```bash
# 429 on a standby, 200 on the leader
curl -s -o /dev/null -w '%{http_code}\n' \
    https://<node>:8200/v1/sys/health
```

Note what this does *not* prove. `terraform/aws/lb.tf` probes
`/v1/sys/health?standbyok=true`, so a healthy standby answers 200 and the
`200,429` matcher never fires. The matcher is a second line of defence
against a path that stops sending `standbyok`; the bare `curl` above is
the only place you will see a 429 at all.

**On Azure this check is a different assertion, not a different command.**
Azure health probes accept 200-299 and nothing else — there is no matcher
to get wrong. Standbys stay in the pool *only* because `standbyok=true`
makes Vault answer 200, so what needs proving is that response:

```bash
# 200 on a standby, because of standbyok — not 429
curl -s -o /dev/null -w '%{http_code}\n' \
    'https://<node>:8200/v1/sys/health?standbyok=true'
```

If that ever returned 429, Azure would eject every standby and the leader
would serve everything, with nothing in the load balancer saying why.

Reading it back from the load balancer is the awkward part: Azure has no
`describe-target-health` equivalent. The closest is the `DipAvailability`
probe metric:

```bash
az monitor metrics list --resource <lb-resource-id> \
    --metric DipAvailability --interval PT1M -o table
```

That aggregates rather than listing per-instance state, so treat the
per-node `curl` as the real check and the metric as corroboration. **I
have not run this command against a live subscription** — verify it
before relying on the invocation.

### 5. The Ansible handoff — two separate things

*Claimed by:* `scripts/terraform-to-ansible.sh`,
`ansible/inventory/aws_ec2.yml`
*Never verified:* against real Terraform outputs, or a real cloud API

**5a. group_vars are generated from real outputs.** The script is tested
against a saved `terraform output -json`, never a live one.

```bash
./scripts/terraform-to-ansible.sh --cloud aws
cat ansible/inventory/group_vars/vault_nodes.yml
```

**Expect** the KMS key id, region and snapshot bucket to be populated.
**Failure looks like** empty values, because an output name drifted.

**5b. The dynamic inventory actually finds the nodes.** This is the half
that cannot be tested locally at all — it queries the cloud API.

```bash
cd ansible
ansible-inventory -i inventory/aws_ec2.yml --list
ansible -i inventory/aws_ec2.yml vault_nodes -m ping
```

**Expect** every node. **Failure looks like** an empty group, which means
the inventory plugin's tag filter and the tag Terraform actually applied
disagree — the same class of bug as the Azure `auto_join` mismatch in
item 3, in a second place, and equally invisible to local tests.

If `ping` fails but the inventory lists hosts, check
`session-manager-plugin` and your own `ssm:StartSession` before anything
else: `ansible_host` is the instance id and the connection is tunnelled,
so there is no IP to blame. That tunnel reached all three nodes from a
laptop outside the VPC on 2026-09-17.

**On Azure**, same two halves, different commands:

```bash
./scripts/terraform-to-ansible.sh --cloud azure
cat ansible/inventory/group_vars/vault_nodes.yml   # same path for both clouds
cd ansible
ansible-inventory -i inventory/azure_rm.yml --list
ansible -i inventory/azure_rm.yml vault_nodes -m ping
```

**And here 5a and 5b are genuinely independent, which they are not on
AWS.** The inventory filters `tags.VaultCluster`; Raft discovery
enumerates the scale set and never looks at tags. So an empty inventory
says nothing about whether the cluster formed, and a cluster that formed
is no evidence the inventory works. Check both, and do not read either
result as covering the other.

### 6. Snapshots authenticate with the instance role and reach the bucket

*Claimed by:* `ansible/roles/vault_snapshots`, `docs/disaster-recovery.md`
*Never verified:* IMDS / managed-identity auth, which cannot exist locally

```bash
sudo systemctl list-timers vault-snapshot.timer
sudo systemctl start vault-snapshot.service
sudo journalctl -u vault-snapshot --no-pager | tail -20
aws s3 ls s3://<bucket>/
```

**Expect an object in the bucket.** A green systemd unit is not
evidence — this repository has already shipped a snapshot job that
exited 0 on every node while taking no snapshot at all.

Note that the timer runs on **every** node and only the leader takes a
snapshot; standbys logging that they skipped is correct behaviour.

**On Azure** the destination is a blob container, and the identity is a
user-assigned managed identity rather than an instance role:

```bash
sudo systemctl start vault-snapshot.service
sudo journalctl -u vault-snapshot --no-pager | tail -20
az storage blob list --account-name <acct> -c <container> \
    --auth-mode login -o table
```

`--auth-mode login` is not optional here. `terraform/azure/storage.tf`
sets `shared_access_key_enabled = false`, so there is no account key to
fall back on — if the role assignment is wrong, the upload fails and no
amount of fetching keys will work around it. That is the point of the
setting, and it makes this check sharper than its AWS counterpart.

**Observed on Azure, 2026-09-29.** Two objects in the container, written
by the leader, with both standbys logging that they skipped. Read back
with `--auth-mode login` against an account that has no key at all, so
the managed identity's role assignment is proven end to end rather than
inferred from a green timer.

Reaching it took three systemd fixes, none of which is about snapshots:
see [Three fixes the hardening needed](#three-fixes-the-hardening-needed)
below. **Not observed on AWS.** The instance-role half of this claim —
`s3:PutObject` from IMDS credentials — is still untested against a real
account.

### 7. Restoring a snapshot actually works

*Claimed by:* `docs/disaster-recovery.md`
*Never verified:* on a cloud cluster, where auto-unseal changes the
restore path

Do **not** use `scripts/dr-drill.sh` here. It drives the local Docker
Compose profile and tears it down; it is not a cloud tool. Use
`scripts/dr-drill-cloud.sh`:

```bash
export VAULT_TOKEN=...            # one that can snapshot and restore
./scripts/dr-drill-cloud.sh --cloud aws
```

This document described the cloud drill as "the same idea run by hand"
for three applies, and run-by-hand is why it was skipped on all three:
every step is easy, the sequence is long, and it is always the thing
there is no time for. Writing it down as a script is the whole fix.

**Reading the canary back is the test.** A restore that silently did
nothing still leaves a healthy unsealed cluster, so "the command
succeeded" proves nothing. The script checks three more things, and the
second is the one worth understanding:

| Check | What it rules out |
|---|---|
| The canary written before the snapshot reads back | A restore that did nothing |
| **A token minted after the snapshot no longer works** | **A merge rather than a replacement** |
| The cluster is unsealed afterwards | A seal path that did not survive |
| Every peer is still a voter | Trading one disaster for another |

The token is the sharp one. It was never in the snapshot, so if it still
authenticates, whatever happened did not replace the cluster's state —
and a cluster that merged a snapshot into itself looks identical to one
that restored from it, right up until you rely on the difference.

**Observed on Azure, 2026-09-29: four for four**, under a Key Vault seal.
That is the first restore of a cloud cluster this repository has watched,
and the token check is not reachable at all from the local drill, which
has no cloud seal to restore under.

**Not observed on AWS.** The script's AWS half was written from the Azure
half's shape and, until it was rewritten, could not have worked: it
pointed at the load balancer, which is the wrong address for this one
job. `terraform/aws/lb.tf` probes with `standbyok=true` precisely so
standbys stay in the pool — item 4 above — so a TCP listener spreads
connections across all three nodes, and Vault redirects a snapshot
request to the leader's `api_addr`, a private address. Two attempts in
three would have failed the way Azure's did. Both clouds now look the
leader up and forward a port to it: SSM on AWS, Bastion on Azure.

What this specifically checks that the local drill cannot: **the restore
path when the seal is KMS rather than Transit.** The snapshot is
encrypted under the auto-unseal key, so a restore needs both the
snapshot and a live KMS key — which is why `teardown-cloud.sh` reports
the KMS key surviving destroy rather than treating it as litter.

**A backup nobody has restored is not a backup.** Do this while you still
have a cluster you do not mind breaking — which is exactly now, and
never again once it is production.

### 8. PKI node certificates and audit devices

*Claimed by:* `ansible/roles/vault_pki`, `ansible/roles/vault_audit`

```bash
vault audit list -detailed
sudo ls -l /etc/vault.d/audit/          # vault-audit.log, and the secondary
echo | openssl s_client -connect <node>:8200 2>/dev/null \
    | openssl x509 -noout -issuer -dates
```

**Expect** the issuer to be the Vault PKI CA, not the self-signed
bootstrap certificate, and the audit log to contain entries with hashed
values rather than plaintext.

**The audit half was observed on Azure, 2026-09-29**: two devices enabled
cluster-wide, entries being written with hashed values.

**Observed on AWS, 2026-09-29.** All three nodes serving
`CN=vault.internal Root CA`, one trust bundle entry each, three voters
throughout:

```text
i-023d7733be318810a | issuer=CN=vault.internal Root CA
i-08d945589b25a8e7d | issuer=CN=vault.internal Root CA
i-0fa273114ae129823 | issuer=CN=vault.internal Root CA
```

Getting there took six fixes, and the shape of all six is worth more than
the result. **Not one of them was a crash.** Each was either a silent
narrowing or a feature that had never worked:

| | |
|---|---|
| The driver invented the SAN list | The bare node name is refused by this repo's own PKI role — on every profile |
| …and left out `leader_tls_servername` | A swap does not disturb established Raft connections, so the cluster keeps working until something restarts |
| `bootstrap-pki.sh --force` | Documented, unusable, and would have invalidated every live certificate had it worked |
| `vault_pki_alt_names` | Asks for a name `allowed_domains` refuses, so the renewal timer had never renewed anything |
| `--node-exec`'s prerequisite | Unstated; surfaced as `/bin/sh: /etc/vault.d/pki.env: No such file or directory` |
| The driver's own health check | Trusted one CA during the phase whose whole purpose is trusting two |

The last is the one to remember. Phase 1 exists so that every node trusts
both CAs while phase 2 proceeds — and the driver, which health-checks
every node after every change, checked them with the bundle it was given.
The first swapped node then failed verification, and **a node the driver
cannot verify is indistinguishable from a node that did not come back.**

What held throughout: the driver stopped at the first node every time, in
the trust phase or right after one swap, and the cluster never lost a
voter. The ordering and the gates were right. What was wrong was
everything they were gating.

**One thing to do after the prune:** your own `VAULT_CACERT` is now stale,
because nothing presents the bootstrap CA any more. The same lesson as the
driver's, one layer out.

**The PKI half needs `--node-exec`.** Until 2026-09-29 the driver took one
`--tls-dir` for the whole cluster, which is right for three containers
sharing a bind mount and wrong for three machines that each read their
own `/etc/vault.d/tls/vault.crt` — run as it was, it would have issued
three certificates into the operator's own directory and reported
success. See [Where the certificates
live](security.md#where-the-certificates-live-decides-how-it-runs) in
`security.md`.

The migration itself is one command, plus one forwarded port per node
because every gate in it runs from where you launch it:

```bash
./scripts/bootstrap-pki.sh     # once, before any of this

# Set once: the driver takes them as two long arguments.
NODES=i-0aaa=127.0.0.1:18201,i-0bbb=127.0.0.1:18202,i-0ccc=127.0.0.1:18203

EXEC="./scripts/pki-node-exec.sh"
EXEC="$EXEC --inventory ansible/inventory/aws_ec2.yml"
EXEC="$EXEC --private-key ~/.ssh/vault-reference.pem"
EXEC="$EXEC --node {node} --"

./scripts/migrate-to-vault-pki.sh \
    --nodes "$NODES" --node-exec "$EXEC" --dry-run
```

Drop `--dry-run` when the plan reads right. Expect the issuer to change
from the self-signed bootstrap CA to the Vault PKI CA, and the cluster to
keep every voter throughout — the driver stops if it does not.

#### Three fixes the hardening needed

Neither half ran at all before three systemd defects were fixed, and none
of the three is about PKI or audit. The local profile runs Vault in
Docker with **no systemd**, so nothing here had ever been exercised:

| Unit | Setting | What it broke |
|---|---|---|
| `vault.service` (packaged) | `ProtectSystem=full` | `/etc` read-only, so Vault cannot open its own audit log |
| `vault-snapshot.service` | `ProtectHome=true` | The Vault CLI exits before contacting Vault |
| `vault-cert-renew.service` | `ProtectHome=true` | Same, as root — the renewal timer had never renewed anything |

The `ProtectHome` pair is the one to remember. The Vault CLI opens
`$HOME/.vault` to find its token helper **before running any
subcommand** — including `vault status`, which needs no token — so the
failure arrives as `Could not reach Vault`, about a Vault that is
answering every other caller. `ProtectHome=tmpfs` is the fix, and it is
*stricter* than `read-only`.

### 9. An instance refresh keeps quorum (AWS)

The upgrade an AWS operator would actually run, and the one check that
settles whether the autopilot fix works. Bump `vault_version` and apply,
which replaces all three nodes through the scaling group:

```bash
terraform -chdir=terraform/aws apply -var 'vault_version=<newer>'
aws autoscaling describe-instance-refreshes \
    --auto-scaling-group-name <asg> --query 'InstanceRefreshes[0].Status'
```

**Expect,** watching `vault operator raft list-peers` throughout:

- the voter count rises to four and falls back to three, once per node,
  and **never leaves three live nodes facing a quorum of three**
- each dead voter disappears within about five minutes of its instance
  going away — that is `dead_server_last_contact_threshold`, and it has
  to complete inside the ASG's `instance_warmup` of 600s or the next
  node is terminated before the last dead voter is gone
- the cluster serves reads and writes throughout, apart from a brief
  election each time the leader is the node being replaced

**If the voter count only ever rises**, autopilot is not pruning and
`scripts/configure-autopilot.sh` has not been run against this cluster —
run it and start again. That is the failure this item exists to catch,
and before the autopilot work it was the guaranteed outcome: the refresh
loses quorum partway through the *second* node, with the ASG reporting
healthy instances the whole time. See
[rolling-upgrades.md](rolling-upgrades.md) for the arithmetic.

Pruning itself has been observed locally: `tests/autopilot-prune` runs
this exact sequence against a real cluster, using a spare node with a
`node_id` the cluster has not seen, and watches the dead voter go. What
has *not* been observed is an autoscaling group producing that sequence —
in that order, with instance warmup and health checks in the way, and
with the leader among the nodes being replaced. That is what this item
settles.

**On Azure there is nothing to run.** The scale set is
`upgrade_mode = "Manual"`, so no refresh happens; the canonical upgrade
there is `scripts/vault-upgrade.sh` against the instances. The autopilot
setting still matters, because a scale set that reconciles a deleted
instance produces a new VM name and therefore a new voter.

### 10. Destructive: losing a node (do this last)

Nothing is recovered after this. Everything above should already be
recorded.

```bash
aws ec2 terminate-instances --instance-ids <leader-instance-id>
```

**Expect,** within a couple of minutes:

- `vault operator raft list-peers` shows a new leader elected from the
  remaining nodes
- the load balancer drops the dead target
- the Auto Scaling group launches a replacement
- **the replacement issues its own certificate at boot**, from the CA
  `publish-bootstrap-ca.sh` put in SSM — `grep bootstrap-cert
  /var/log/user-data.log` on it should end in `Wrote /etc/vault.d/tls/
  vault.crt` — and then **auto-unseals and joins Raft with no human
  involvement**, which is items 2 and 3 proving themselves under the only
  conditions that matter

This is the check that justifies the whole architecture. If the
replacement node joins on its own, the cluster is self-healing. If it
comes up sealed, auto-unseal works at apply time and not at recovery
time, which is the failure mode that matters most and the one least
likely to be noticed.

Note that at `az_count=2` the replacement may land in either zone, so
what this tests is node loss. Zone loss is a different exercise and not
one you can stage from the CLI.

**On Azure the mechanism is reconciliation, not replacement**, and the
timing is different enough to change what "expect" means:

```bash
az vmss list-instances -g <rg> -n <vmss> -o table
az vmss delete-instances -g <rg> -n <vmss> --instance-ids <id>
```

The scale set restores `instances = node_count` because that is the
declared state — there is no launch template being invoked. Two
consequences worth knowing before you start a stopwatch:

- `automatic_instance_repair` carries a 30-minute grace period, so a
  replacement that has not appeared in two minutes is not yet a failure.
  The AWS expectation of "a couple of minutes" does not transfer.
- `zone_balance = true` means Azure may **refuse** to place the
  replacement rather than place it in the wrong zone. A scale set stuck
  below `node_count` with a placement error is a different outcome from
  a node that came back sealed, and only one of them is about Vault.

The claim being settled is the same: a replacement node auto-unseals and
rejoins Raft with nobody watching.

---

## Tearing down

```bash
./scripts/teardown-cloud.sh --cloud aws
./scripts/teardown-cloud.sh --cloud azure
```

**Do not just run `terraform destroy`.** It fails, and it fails *after*
destroying some things, which leaves a half-torn-down deployment quietly
costing money while looking cleaned up.

### AWS: the snapshot bucket blocks destroy

`terraform/aws/storage.tf` enables versioning and does not set
`force_destroy`. Once Vault has written a single snapshot, destroy fails
with `BucketNotEmpty`.

Versioning means `aws s3 rm --recursive` is not enough either — it writes
delete markers, which are themselves objects, so the bucket is still not
empty. Both the object versions and the delete markers have to go. The
teardown script does that, paging through both lists, before it runs
destroy. If it cannot list or delete them it stops there and runs no
destroy at all, because the one it would start is known to stop halfway.

### AWS: the KMS keys are scheduled, not deleted

Both sit in `PendingDeletion`, costing nothing, and either can be
cancelled if you destroyed by mistake — which is the point of the window.
The windows differ deliberately (`terraform/aws/main.tf`):
`aws_kms_key.vault_data`, which encrypts root volumes, waits 7 days;
`aws_kms_key.vault_autounseal`, which every snapshot is sealed under,
waits 30. The teardown on 2026-09-17 left one of each, and the state
bucket's own key, which is not scheduled at all.

### Azure: the Key Vault cannot be purged, by anyone

`terraform/azure/main.tf:63-64` sets `purge_protection_enabled = true`
and `soft_delete_retention_days = 90`. **Purge protection cannot be
turned off once enabled.** The vault is retained for 90 days and nobody,
including you, can purge it sooner.

That is deliberate: losing the auto-unseal key makes every Raft snapshot
permanently undecryptable, and a snapshot you cannot decrypt is not a
backup. The cost is that **each apply of the Azure profile leaves a
soft-deleted Key Vault behind for 90 days**, counting against the
subscription's quota. The name carries a random suffix, so re-applying
still works.

If you plan to apply the Azure profile repeatedly, know this before the
first one, not after the fourth.

### AWS: the audit anchor bucket cannot be emptied at all

`terraform/aws/audit-anchors` is optional — nothing applies it unless you
do — and it is the one piece here whose teardown cost is permanent rather
than merely awkward.

Every anchor is written under a COMPLIANCE object-lock retention, which
**cannot be shortened, overridden or deleted by anyone, including the
account root**, until it expires. The default is 365 days. So the bucket
cannot be emptied, `force_destroy` would not help, and the teardown
script does not try: there is no sequence of API calls that removes those
objects.

That is the property being bought, not a defect — an attacker holding
every credential in this repository cannot erase an anchor either. But it
means applying this module to an account is a decision with a one-year
tail, so apply it with a retention you are willing to pay for. Anchors
are three fields of text and the bill is small; "small" is why it is
affordable, not a reason to skip choosing.

`--retention-days` on `scripts/ship-anchors.sh` sets it per object at
write time. Use a short one the first time you try this.

### The state bucket survives, and should

Tearing down a cluster does not remove the bucket or storage account
holding its state. That is deliberate: it belongs to the account, not to
the cluster, it holds the state of every other cluster in the account,
and it is protected by `prevent_destroy` so a `terraform destroy` in a
bootstrap directory fails rather than succeeding quietly.

Empty, it costs about a dollar a month — almost all of it the
customer-managed KMS key the state is encrypted with, not the storage.
Leave it: the next apply in this account reuses it, and removing it means
editing the configuration first, which is the deliberate act it should
be. See [terraform-state.md](terraform-state.md).

### Then check the console

A destroy that reports success can still leave resources it never had in
state — anything created by hand, or by a partial apply that was
interrupted. The script says this too. It is worth thirty seconds.

---

## After the session

Whatever happened, the results belong in the repository. If an item
passed, the claim it verifies stops being aspirational and
[the roadmap](roadmap.md) can say so. If an item failed, that is a real
bug that no amount of local testing was going to find — which is the
entire reason for doing this.

The Azure `auto_join` bug is the precedent: it survived shim tests,
`terraform test`, and review, because every one of those was written from
the same assumption as the code. It took reading the provider source to
find. Some of the items above will do the same.
