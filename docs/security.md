# Security Model

## Transport

All client and inter-node traffic is TLS-terminated at the Vault process
itself, not offloaded at the load balancer. That constraint is why both
cloud profiles use a layer-4 load balancer rather than an application
gateway — see [`docs/deployment.md`](deployment.md).

Certificates come from different places per profile:

| Profile | Issued by |
|---|---|
| Local / CI | `scripts/generate-dev-certs.sh` — a local CA, per-node leaves |
| AWS / Azure | Your own CA or ACM Private CA to bootstrap; Vault PKI for renewals |

The local CA is generated on demand into `docker/dev/tls/`, which is
gitignored. Nothing there is committed: a private key in version control
is compromised from the moment it lands, whether or not anyone notices.

The cloud profiles deliberately do **not** issue certificates in the
Terraform. Nodes come up expecting them at `/etc/vault.d/tls/` and Vault
refuses to start without them, which is the correct failure — a Vault
serving plaintext is worse than one that will not boot.

### Renewal from Vault's own PKI

Once a cluster is running, `scripts/bootstrap-pki.sh` configures Vault's
PKI engine to issue node certificates, and a daily systemd timer on each
node renews them through `scripts/issue-node-cert.sh`.

Certificates default to a 72-hour lifetime, renewed when less than a day
remains. Short-lived on purpose: a stolen key is useful for hours rather
than months, and the renewal path runs constantly instead of annually, so
it is not discovered to be broken during an incident.

Renewal is graceful. Vault reloads the *contents* of `tls_cert_file` and
`tls_key_file` on `SIGHUP`, using the paths it was given at startup — so
writing new material to the same paths and signalling means no restart,
no re-unseal, and no leadership change. The corollary is that the paths
must never move: Vault ignores a changed `tls_cert_file` on `SIGHUP` and
keeps serving from the original path, which would look like it worked.

This is verified rather than assumed. `tests/integration` swaps a
certificate on a running three-node cluster and checks that the node
serves the new one while its process start time is unchanged — a restart
would also swap the certificate, so the start time is what separates the
two.

**A renewal must issue every name the certificate it replaces carried.**
On Azure the load balancer is reached by address, not by name —
`vault_addr` is `https://<frontend ip>:8200` — so a client arriving
through it verifies an IP SAN. The leaf a node signs at boot carries it,
and `migrate-to-vault-pki.sh` carries whatever the node is serving when
it swaps. Until 2026-12-25 the renewal timer issued `<node ip>,127.0.0.1`
and nothing else, so the first renewal after a migration, a day or two
later, would have dropped the address: every node healthy, every peer
connection fine, and only clients through the load balancer refused.
`scripts/terraform-to-ansible.sh` now writes the address into
`vault_pki_extra_ip_sans` from `vault_addr`, and the unit appends it.

What that proves is the shape: `tests/ansible` renders the real unit with
the vars the handoff writes from a saved Azure output and pins the whole
`--ip-sans` value. What it does not prove is that a renewal on an Azure
node issues it. No Azure node has run the migration, so no Azure node has
renewed from Vault PKI at all; that is item Z5 of
[the Azure session](cloud-apply.md#the-second-azure-session-as-a-narrower-role).
AWS is unchanged: its load balancer is a name AWS generates, which no
leaf carries unless `--extra-san` or `vault_pki_alt_names` adds it.

### A successful reload command does not mean a successful reload

`systemctl reload vault` exits 0 as soon as the signal is delivered.
Vault reports reload failures afterwards, in its own log:

```text
==> Vault reload triggered
Error(s) were encountered during reload: 1 error occurred:
    * error encountered reloading listener: open ...vault.key: permission denied
```

The node keeps serving the previous certificate and nothing upstream
notices. On a daily timer that is a green unit every day until the
certificate expires and the node drops out of the cluster.

So `issue-node-cert.sh` connects to the listener afterwards and compares
the served certificate's serial with the one it just installed, failing
if they differ. Pass `--no-verify-reload` to skip it.

The usual cause is a key Vault cannot read — worth remembering that the
renewal process and the Vault process are not the same user.

### The bootstrap problem

**Vault's PKI cannot issue the certificates the cluster hosting it needs
in order to start.** Vault will not serve without TLS, so the first
certificate on every node has to come from somewhere else:

1. Bootstrap certificates from `generate-dev-certs.sh` (local) or
   `generate-cloud-certs.sh` (cloud) bring the cluster up. On the cloud
   profiles the same CA then signs any replacement node's certificate at
   boot — see below.
2. `bootstrap-pki.sh` configures the PKI engine on the running cluster.
3. Nodes renew from Vault PKI from then on, including nodes that join
   later.

The bootstrap CA stays load-bearing until every node has been re-issued
from Vault PKI and reloaded, and it has to remain in the trust bundle
until then. There is no way around that ordering. The `vault_pki` Ansible
role is off by default and refuses to run on a node with no existing
certificate, rather than producing a timer that fails quietly every night.

### A node the autoscaling group replaces

The ordering above describes a cluster being built. A cluster being
*repaired* has the same problem in a sharper form: the autoscaling group
launches a replacement without asking, and the replacement needs a
certificate before Vault will start. On the first real AWS apply it got
none — certificates came only from an Ansible run, named after an
instance id that did not exist until the launch — and it sat there while
the cluster ran one voter short.

The design chosen, of three considered:

| Design | Why or why not |
|---|---|
| **The node signs its own leaf from the bootstrap CA, read from SSM at boot** (chosen) | No new service, nothing to pay for, the same shape on Azure with a Key Vault secret, and it works on a cold start with every node down |
| The node asks the running cluster, authenticating with its instance role, and takes a leaf from Vault's PKI | The CA key never leaves Vault. But it needs the PKI migration done, two cloud auth methods nothing here has tested, and a quorate cluster to ask — so it cannot help a cold start, and would still need the first design beneath it |
| ACM Private CA | The key never leaves an HSM. About $400 a month per CA, more than the cluster, and AWS-only — Azure has no managed private CA to mirror it |

**What the chosen design gives up**, stated where it is granted: every
node can read the bootstrap CA key, so a compromised node can mint a leaf
its peers accept. A compromised node already holds the seal key's
`Decrypt` and the Raft data on its own disk, so the added exposure is
peer impersonation inside a boundary that has already gone. The key is
on a node for seconds, in a private temporary directory, and never in
Terraform state.

The mechanics:

- `terraform/aws/tls.tf` creates two SSM parameters with a placeholder,
  the key's as a write-only argument. `ignore_changes = [value]` is not
  enough and was the first version: the provider reads a SecureString
  back with decryption on every refresh, so the apply after publication
  wrote the decrypted key into state while reporting "No changes".
  `tests/cloud-apply-emulated` publishes a key and re-applies to hold it.

  `scripts/publish-bootstrap-ca.sh` overwrites them after
  `generate-cloud-certs.sh`, putting the key back under the volume KMS key
  it was created with — `put-parameter` without `--key-id` re-encrypts
  under the account's `aws/ssm` key, which the node role cannot decrypt,
  and reports success. It reads both back before saying so.
- `scripts/issue-bootstrap-cert.sh`, embedded in user-data, runs before
  Vault starts. A node with a certificate is left alone; a placeholder
  means "first apply" and defers to Ansible, as before; otherwise it
  refuses a CA that is not this cluster's, signs a leaf with exactly the
  SANs `generate-cloud-certs.sh` would, and verifies it before writing.
- The node role may call `ssm:GetParameter` on those two parameters, and
  `kms:Decrypt` on the volume key only through SSM.

**What is not proven:** a node on AWS doing it. `tests/bootstrap-cert`
drives both scripts with real `openssl` against shims that model SSM and
IMDSv2, and `terraform/aws/tests` asserts the parameters, the grant and
the embedded script. No replacement has been watched issuing its own
certificate on a real cluster. Once the PKI migration is done, the
second design is the one that takes the key off the nodes — with this
one kept beneath it for a cold start.

### The same problem on Azure, solved with different parts

Azure reached 2026-09-25 with no self-issued certificate at all: cloud-init
said so in a comment, and a replacement instance waited for a person. The
mechanism now mirrors AWS's, with three differences worth knowing.

**The CA lives in the cluster's Key Vault, as two secrets.** The node
identity is granted `Get` on secrets and nothing else. Keys and secrets are
separate permission surfaces in an access policy, which is what makes one
vault enough: reading the CA does not imply unwrapping the seal key, and
neither implies writing. `Set` is deliberately absent — with it, a
compromised node could replace the CA every later node will trust, which is
a cluster-wide trust decision taken by whichever box was unlucky. `List` is
absent too, so a node cannot enumerate what else the vault holds.

**Terraform does not own the secrets.** On AWS it creates both parameters
with a placeholder, and a write-only argument keeps the published key out of
state. `azurerm` has no such argument for `azurerm_key_vault_secret`:
`value` is required and the provider reads it back on refresh, so a
Terraform-owned placeholder would carry the CA key into state on the next
apply — the defect fixed for AWS in #105, with no fix available here. So
`publish-bootstrap-ca.sh --cloud azure` creates them. Nothing is orphaned:
they live in the cluster's own Key Vault and die with it. What is lost is
the placeholder's other job — `terraform plan` no longer shows whether a CA
has been published.

**The node authenticates with a managed identity, not a role.** The script
asks IMDS for a token scoped to `vault.azure.net` and calls the Key Vault
REST API with `curl`. No `az` CLI on the node, no credential on disk, and
nothing installed that the image does not already carry.

What is proven: `tests/bootstrap-cert` issues a leaf from a real CA through
a fake Key Vault and checks it verifies, that its CN is the VM name Raft
uses for `node_id`, that the load balancer's address is an **IP** SAN rather
than a DNS entry holding an address, and that a 403 is not mistaken for "not
published yet". What is not: any of it against a real subscription.
`terraform/azure` has never been applied.

### Doing the migration

`scripts/migrate-to-vault-pki.sh` sequences the rollout. It is not a loop
around `issue-node-cert.sh`: get the order wrong and nodes stop trusting
each other, which presents as a network fault and gets diagnosed as one.

```bash
./scripts/migrate-to-vault-pki.sh \
    --nodes vault-0=10.0.1.10:8200,vault-1=10.0.1.11:8200 \
    --domain vault.internal \
    --dry-run
```

Three phases, and the order is the whole point:

| Phase | What | Why it is not optional |
|---|---|---|
| `trust` | Every node's bundle gains the PKI CA, keeping the old one | A node presenting a PKI certificate before its peers trust that CA is a node its peers refuse |
| `swap` | One node at a time moves onto a PKI certificate | Peers already trust the new CA; the node still trusts them |
| `prune` | The bootstrap CA comes out | Only safe once nothing presents a bootstrap certificate |

Run `--dry-run` first: it prints the plan, including which node is
active, and changes nothing.

**Standbys first, the active node last.** Not to avoid an election — a
swap costs no leadership, since Vault reloads on `SIGHUP` without
restarting. It is about what is still true if the run fails halfway: the
leader is the node you least want in an unknown state, so it is touched
last, once the procedure has already worked twice.

**The prune refuses while any node still serves a bootstrap
certificate**, checked on the wire rather than on disk. A certificate
written and never reloaded is not migrated, and dropping the bootstrap CA
at that point makes every peer reject that node.

Each phase gates on the node coming back healthy *and* the cluster still
having every voter before moving on. A run that fails stops where it is
and says which nodes were untouched.

#### Where the certificates live decides how it runs

A cluster's certificates sit in one of two places, and the driver has a
mode for each. Picking the wrong one is not subtle — it does nothing to
the cluster and says it succeeded.

| | Shared directory | Per node |
|---|---|---|
| Profile | Local Docker | AWS, Azure |
| Where the files are | One directory this machine writes | `/etc/vault.d/tls` on each node |
| Files differ by | `--cert-name` | Nothing; every node has `vault.crt` |
| Reload | `--reload-cmd`, from here | `systemctl reload vault`, there |
| Flag | *(default)* | `--node-exec` |

**The default is the local profile's**, where three containers bind-mount
the same `docker/dev/tls`. Run it unchanged against a cloud cluster and it
issues three certificates into *your* `/etc/vault.d/tls`, reloads nothing,
and reports three successes.

**`--node-exec` runs the per-node work on the node.** Everything it needs
is already there: `ansible/roles/vault_pki` installs `issue-node-cert.sh`
at `/usr/local/bin/vault-issue-node-cert.sh` and writes
`/etc/vault.d/pki.env` with `VAULT_ADDR`, `VAULT_CACERT` and the AppRole
the renewal timer uses. So the per-node invocation passes **fewer** flags,
not more — the node's own defaults are the right ones, and supplying
yours would supply the wrong ones.

`scripts/pki-node-exec.sh` is the wrapper to pass. It runs one command on
one node, as root, with that env file sourced, over the same Ansible
inventory the playbooks use:

```bash
# One forwarded port per node, in their own terminals.
aws ssm start-session --target i-0aaa \
    --document-name AWS-StartPortForwardingSession \
    --parameters "portNumber=8200,localPortNumber=18201"
```

```bash
# Set once: the driver takes them as two long arguments.
NODES=i-0aaa=127.0.0.1:18201,i-0bbb=127.0.0.1:18202,i-0ccc=127.0.0.1:18203

EXEC="./scripts/pki-node-exec.sh"
EXEC="$EXEC --inventory ansible/inventory/aws_ec2.yml"
EXEC="$EXEC --private-key ~/.ssh/vault-reference.pem"
EXEC="$EXEC --node {node} --"

./scripts/migrate-to-vault-pki.sh \
    --nodes "$NODES" --node-exec "$EXEC" --dry-run
```

It is a script rather than a documented one-liner because the quoting is
the hard part, and getting it wrong happens *mid-migration* — the worst
moment for a cluster to be partly migrated. Arguments are quoted with
`printf %q` and handed over as one remote script.

It also refuses a node the inventory does not know. Without boto3 in
Ansible's own interpreter the `aws_ec2` plugin returns an **empty**
inventory and exits 0, so `ansible <node> -a ...` warns about an unmatched
pattern, runs nowhere, and succeeds. That has cost three sessions here,
and during a certificate rollout it would leave the driver believing a
node's trust bundle had changed when nothing had run at all.

#### The names on the new certificate come from the old one

The driver does not decide a node's SANs. It reads what the node is
serving and asks for the same set, because the profiles disagree about
which names matter and both are right:

- The **local** profile joins by `leader_api_addr = https://vault-0:8200`,
  so a peer verifies the container name and `DNS:vault-0` is load-bearing.
- The **cloud** profiles set `leader_tls_servername`, so
  `<cluster>.vault.internal` is what every follower verifies the leader
  by — and the instance id is a name nothing checks.

It used to ask for `<node>,localhost` and `127.0.0.1`, which was wrong
twice. The bare node name is **refused** by the role `bootstrap-pki.sh`
creates — `allowed_domains` is `vault.internal,localhost`, and neither
`vault-0` nor `i-0abc` is under it:

```text
* subject alternate name i-023d7733be318810a not allowed by this role
```

And the invented set left out the cluster servername and the node's own
address. That half is the dangerous one: **a certificate swap does not
disturb established Raft connections**, so a cluster that has quietly lost
the name its peers verify by keeps working until something restarts.

Narrowing the set is `--drop-san <name>`, and widening what the role will
sign is `bootstrap-pki.sh --extra-domains`. Neither happens by accident.

Before it installs anything, the driver test-issues each node's carried
set against the role and throws the result away. A name the role will not
sign stops the run with that name in the message:

```text
REFUSED  i-023d...: subject alternate name vault-2026...elb... not allowed
ERROR: ... Nothing has been changed.
```

On a cloud profile expect to widen the role for the load balancer's DNS
name, and to drop the instance ids — nothing verifies them there, and they
change with every replacement, so they cannot live in a role durably.

#### The node has to have been prepared

Per-node mode runs the issue script **on** the node, using the credentials
in `/etc/vault.d/pki.env`. Both come from `ansible/roles/vault_pki`, which
is off by default — and the enable step for a cloud cluster turns on
snapshots and audit, not PKI. Run the playbook with
`vault_pki_enabled=true` first, or the migration reaches its first node
and reports a missing file.

`pki-node-exec.sh` checks for both before it runs anything — as the first
thing the one connection runs, so neither check costs a round trip of its
own — and says which of the two is missing and which role puts it there.

#### The driver trusts both CAs, for the reason the nodes do

Phase 1 exists so every node trusts both CAs while phase 2 proceeds. The
driver is in the same position — it health-checks every node after every
change, and half of them are on each CA while it works — and it used to
check them with the bundle it was given, which holds the bootstrap CA. The
first swapped node then failed verification, and **a node the driver
cannot verify is indistinguishable from a node that did not come back**:

```text
ERROR: <node> is not healthy after the certificate swap — stopping.
```

…about a node serving the new certificate correctly, in a cluster with
every voter present. It builds a combined bundle for the run now, from the
CA it was given plus the PKI CA it already reads. Nothing on disk changes.

#### `--force` on bootstrap-pki.sh does not replace the root

It reconfigures the role, the issuing URLs and the policy. It used to fall
through to regenerating the root, which Vault refuses outright — *"issuer
name already in use"* — so the one documented way to widen an existing
role did not work at all. Making it succeed would have been worse:
replacing the root invalidates every certificate already issued from that
mount, including the ones the nodes are serving. A new root is a new
`--mount`.

#### What still runs from where you launch it

Every health check, the voter count, and the "is this node serving a PKI
certificate yet" test. Those are the gates, and **a gate that runs on the
node it is gating is not a gate**. So `--nodes` must carry addresses your
machine can reach — on a cloud profile, one forwarded port per node — and
the driver refuses to start if any of them does not answer.

That refusal is newer than it should be. An unreachable node used to read
as "not active" and "not on PKI", which are the two answers that make a
run *unsafe* rather than failed: the swap order's one guarantee is that
the leader is touched last, and with no node appearing active that order
is arbitrary.

#### What else trusts the bundle

Vault is not the only thing that reads the trust bundle, and the prune is
the step that invalidates every other copy of it. Anything verifying
Vault's TLS loaded that file once at startup: after the bootstrap CA is
dropped it is validating against a CA that no longer signs anything.

In the local profile that is Prometheus and the blackbox exporter, which
both mount `docker/dev/tls/ca.crt`:

```bash
docker compose -f docker/dev/docker-compose.yml \
    up -d --force-recreate prometheus blackbox
```

Recreate, not `restart`, and the difference is not cosmetic. The prune
replaces the bundle rather than editing it — `issue-node-cert.sh`
installs the new one with `install -m 0644`, so the path survives and the
inode does not — and both containers mount that path as a *single file*.
Docker Desktop's WSL backend resolves a single-file bind mount once, when
the container is created, into a content-addressed copy under
`docker-desktop-bind-mounts`. After the prune that copy is gone, and
`restart` reuses the reference to it:

```text
error mounting ".../docker-desktop-bind-mounts/..." to rootfs at
"/etc/blackbox/vault-ca.crt": no such file or directory
```

The container then does not come back at all: it dies with exit 127, so
the probe is not stale, it is absent — and so is every other metric
Prometheus was reporting.

The cache key is the host *path*, not the contents. Two runs against
different PKI roots produce the same dangling entry, so this is not
intermittent: it recurs on every run of the migration, on every machine
using the Docker Desktop WSL backend.

Native Linux Docker re-resolves the bind by path when the container
starts, so a plain `restart` works there and CI has never reproduced
this. That is worth naming as a hazard of its own: a green integration
run says nothing about whether this procedure works on the machine you
are about to run it on. It was found on a developer laptop, by a suite
that passes in CI on the same commit.

Mounting `docker/dev/tls` as a directory would sidestep all of it, since
a directory bind mount survives a file being replaced inside it. That is
deliberately not done — the directory holds every node's private key,
and Prometheus has no business being able to read them.

The failure mode is worth stating because it is quiet. The blackbox probe
does not error in a way anyone sees — it simply stops producing
`probe_ssl_earliest_cert_expiry`, and certificate expiry becomes
unmonitored while every dashboard still looks fine. That is the exact
shape the `absent()` alerts in [`docs/monitoring.md`](monitoring.md) exist
to catch, and it is why they are paired with every freshness rule.

`migrate-to-vault-pki.sh` prints this reminder after pruning. It does not
do the restart: which processes hold a copy of the bundle is deployment
knowledge the script does not have.

A production deployment would more likely make this PKI mount an
*intermediate* signed by an offline root, so that compromising this Vault
does not compromise the whole chain. `bootstrap-pki.sh` generates an
internal root instead, because an offline root is not something this
repository can provide — that is a real limitation, not a recommendation.

## Unsealing

- **Production**: cloud KMS auto-unseal (AWS KMS / Azure Key Vault). No
  human holds a usable key share in steady state.
  - Recovery keys (Shamir shares over the KMS-wrapped root key) are still
  generated at init time and must be distributed and stored per your
  organization's key-custodian policy.
- **Local/dev**: Vault Transit auto-unseal — the same `seal` stanza shape
  as production, backed by a standalone Vault instance instead of a cloud
  KMS. That instance is itself still unsealed with a single Shamir key
  share; see [`docs/auto-unseal.md`](auto-unseal.md).

## Authentication & policy

- **CI pipelines** authenticate with GitHub Actions OIDC via the JWT auth
  method — no stored credential at all. See
  [`docs/ci-authentication.md`](ci-authentication.md).
- **Other machine/workload access** uses AppRole, with `secret_id`s
  rotated on a cadence (see below), or the platform-native auth method
  (e.g. AWS IAM auth for EC2-hosted workloads).
- **Human access** goes through an OIDC auth method rather than tokens or
  userpass, with IdP group membership mapped to Vault policies. See
  [`docs/human-authentication.md`](human-authentication.md). Access is
  granted and revoked by changing group membership in the identity
  provider, not by provisioning anything per-person in Vault.
- Policies are least-privilege and scoped per application/environment;
  see `examples/policies/` for the starting set.

## The root token

`vault operator init` mints a root token because a new cluster has no
other way in. It answers to no policy, expires at no time, and ends up in
the shell history of everyone who exported it. Vault's guidance is to
revoke it once the auth methods are configured and generate a new one on
demand.

This repository used to say nothing about that. For a security reference
that is not neutral — silence reads as "keep it", which is a
recommendation nobody meant to make.

### Revoking it

```bash
# a token that proves there is still a way in
TOKEN=$(vault write -field=token auth/approle/login \
    role_id="$ROLE_ID" secret_id="$SECRET_ID")

./scripts/revoke-root-token.sh --verify-with "$TOKEN"
```

The `--verify-with` token is required, and the script checks two things
about it: that it is **not** itself a root token, and that it can read
`sys/health`. A token that merely exists proves nothing — `token
lookup-self` succeeds for a token with no policies at all. Revoking root
with nothing else able to administer the cluster is a lock-out whose only
remedy is a quorum of recovery-key holders in a room.

### Getting one back

```bash
./scripts/generate-root-token.sh --keys-file docker/dev/.recovery-keys.json
```

With a seal stanza the cluster unseals itself, so `operator init` returns
**recovery keys** rather than unseal keys. They exist for exactly this,
and for `operator rekey`. The ceremony is a nonce, a one-time password,
one call per share, and a decode step — fiddly enough that doing it from
memory during an incident is how people end up deciding to keep the root
token instead, which is why it is a script.

In a real deployment the shares are held by different people and passed
in one at a time with `--key`. `--keys-file` exists because the dev
profile has no second person.

### On the local profile

`bootstrap-dev-cluster.sh` writes the recovery keys to
`docker/dev/.recovery-keys.json`, mode 0600, gitignored, regenerated on
every bootstrap. It used to discard them, which made revoking the root
token a one-way door — and would have made the advice above destructive
to anyone who followed it.

Root stays on stdout and the keys do not: `ROOT_TOKEN=$(...)` still works.

### What is proven

[`tests/root-token`](../tests/root-token/run-tests.sh) runs the whole
lifecycle against a real cluster on every PR: the keys are kept at 0600
and gitignored, both refusals fire in the state where they should refuse,
the root token stops working, an AppRole token carries on administering
the cluster, and a new root token comes back from a quorum of shares and
is a different credential from the one revoked.

Not covered: doing this on a cloud profile, where the seal is KMS rather
than Transit. The ceremony is the same and the recovery keys come from
the same place. The 2026-09-17 AWS apply went as far as `operator init`
under a KMS seal, which returned the recovery keys this ceremony needs —
it did not revoke a root token or mint one from those shares.

## Rotating the keys

Two operations share a name and almost nothing else.

```bash
export VAULT_ADDR=https://127.0.0.1:8200
./scripts/rotate-keys.sh --barrier
./scripts/rotate-keys.sh --recovery-keys --keys-file docker/dev/.recovery-keys.json
```

**The barrier key** is what Vault encrypts storage with. Rotating it
creates a new version and uses it for new writes; every previous version
stays in the keyring, so existing data is still readable. It is online,
needs no shares, and cannot lock anyone out.

The reason it usually has never been run is that it sounds like the other
one. `tests/key-rotation` writes a secret, rotates, and reads it back
specifically to settle that.

**The recovery shares** are the other one. When a rekey completes the old
shares are dead, and if the new ones were not captured, nobody can
generate a root token or unseal by recovery again — discovered in the
emergency where you needed them.

### Recovery keys and unseal keys are the same ceremony

Which kind a Vault has depends only on how it is sealed. An auto-unsealed
cluster has recovery keys; a Shamir-sealed one has unseal keys;
`scripts/migrate-seal.sh` turns each into the other without changing
their values. So one script covers both, against two endpoints:

| Flag | Endpoint | CLI |
|---|---|---|
| `--recovery-keys` | `sys/rekey-recovery-key/*` | `vault operator rekey -target=recovery` |
| `--unseal-keys` | `sys/rekey/*` | `vault operator rekey` |

The CLI calls the second one *barrier* and makes it the default target,
which is worth knowing: `vault operator rekey` with no arguments, run
against an auto-unsealed cluster, addresses a set of keys that cluster
does not use.

```bash
export VAULT_ADDR=https://127.0.0.1:8300      # vault-unseal
export VAULT_TOKEN=$(jq -r .root_token docker/dev/.unseal-keys.json)

./scripts/rotate-keys.sh --unseal-keys \
    --keys-file docker/dev/.unseal-keys.json --shares 5 --threshold 3
```

### The local root of trust keeps its own key now

`vault-unseal` is a Shamir-sealed Vault holding the Transit key every
cluster node auto-unseals against. Its unseal key used to live in a shell
variable inside `bootstrap-dev-cluster.sh` and nowhere else.

That made a single `docker compose restart vault-unseal` unrecoverable,
which is not hypothetical — it is what a Docker Desktop restart or a host
reboot does. And the failure is not graceful. `vault-unseal` comes back
sealed, and a cluster node restarted after that does not come back
sealed; it fails to start:

```text
error parsing Seal configuration: ... 503  * Vault is sealed
```

with no key anywhere to fix it. The only way back was `make destroy`.

The bootstrap writes `docker/dev/.unseal-keys.json` (0600, gitignored)
now, holding the shares and the root token, and `tests/key-rotation`
restarts `vault-unseal` on every run to prove the kept keys open it and
that a cluster node auto-unseals against it afterwards.

It is also what makes a Shamir rekey testable at all: rekeying needs a
quorum of the current shares, and there were none.

### Why the rekey is scripted rather than documented

Vault has a verification phase for exactly this risk: the new shares are
issued but do not take effect until a threshold of them is handed back.
Fail it and the old shares still work.

`vault operator rekey` cannot ask for it. The CLI has `-verify` for the
second phase and no flag to require it at init — `require_verification`
is an API field — so the safe form of the ceremony is not reachable from
the command line. That asymmetry is most of the reason there is a script
here instead of a runbook.

Two more things the script exists to absorb, both found by running it:

| What Vault does | Why it matters |
|---|---|
| Returns the new shares as `keys_base64` | `operator init` calls the same thing `recovery_keys_b64`. Read the wrong name and you get an empty array from a rekey that reported success |
| Prints English, not JSON, on the final verify | Every share before the threshold returns a JSON progress object; the one that completes ignores `-format=json`. A loop watching `.complete` never sees it, submits again, and gets "no rekey configuration found" — an error that means the operation succeeded |

The second is how a set of recovery keys gets destroyed: the rekey takes
effect, the script reads failure, and the new shares are discarded. It
happened here, on a disposable cluster, which is why the new shares are
now written to `<keys-file>.new` **before** verification rather than held
in memory until after it.

## Secret rotation

AppRole `secret_id`s are treated as short-lived credentials, not
set-once config: `scripts/bootstrap-approle.sh` creates the role once,
and `scripts/rotate-secret-id.sh` is run on a recurring cadence to issue a
new `secret_id` and revoke the previous one. See
[`docs/secret-rotation.md`](secret-rotation.md) for setup, rotation
cadence, and rollback guidance.

## Audit

The file audit device is enabled by default in all profiles; production
deployments should also ship audit logs to a SIEM.

## Hardening baseline (applied via Ansible)

- Vault runs as a non-root user with a locked-down systemd unit
  (`NoNewPrivileges`, `ProtectSystem=strict`, memory locking enabled via
  `mlock`).
- Swap is disabled on Vault nodes to avoid secrets being paged to disk.
- The Vault API port is only reachable from the load balancer and other
  cluster nodes, not from the public internet.

## Automated scanning

CI runs two scanners on every PR (`security-scan` in
[`.github/workflows/ci.yml`](../.github/workflows/ci.yml)):

- **gitleaks** — committed secrets, over full history rather than just
  the tip, since a credential that was committed and later removed has
  still leaked.
- **Trivy config** — Terraform and Dockerfile misconfigurations, failing
  the build on HIGH and above.

Accepted findings live in `.trivyignore.yaml`, and each one records why
it is accepted rather than fixed. A suppression with no justification is
indistinguishable from never having run the scanner, so entries state the
risk being taken and what would remove it.

Adding the scanners found four real problems, all now fixed:

| Finding | Why it mattered |
|---|---|
| Vault containers ran as **root** | Replacing the base image's entrypoint skipped the `su-exec` that drops privileges — the containers had been running Vault as root since the auto-unseal work. |
| Azure Key Vault had **no purge protection** | Purging it would not just break unsealing; every Raft snapshot is encrypted under that key, so all backups become permanently undecryptable. |
| Azure Key Vault accepted traffic from **any network** | No default-deny ACL on the key that unseals Vault. |
| Node egress allowed **every protocol and port** | Now scoped to TCP 443 and 80. |

VPC flow logs were added at the same time: Vault's audit device records
requests it served, and flow logs record attempts it never saw.
