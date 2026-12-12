# Prerequisite

this architecture needs at least:

- 1 master node (the control-plane count has to be **odd** — see
  [the control-plane endpoint](#the-control-plane-endpoint))
- 1 worker node

there is no load-balancer tier. clients reach the API servers through a multi-value DNS record,
described below.

for system level, you need to do:

- `pip install -r ansible/requirements.txt` — this installs `ansible-core` itself, pinned, plus
  jmespath (backs the `json_query` used when labelling nodes), netaddr (backs the CIDR overlap
  check in `playbooks/preflight.yaml`) and proxmoxer + requests (back the `community.proxmox`
  modules the molecule scenarios use). CI, the container image and the bastion molecule builds
  all install from this same file, so none of them can drift onto a different ansible-core.
- install the ansible collections, pinned in `ansible/requirements.yml` (CI installs from the
  same file, so keep the two in step):

```bash
ansible-galaxy collection install -r ansible/requirements.yml
```

ansible.posix                            2.2.2
ansible.utils                            6.0.3
community.general                        13.2.0
community.proxmox                        2.0.0
hetzner.hcloud                           6.11.0
kubernetes.core                          5.4.4

## Scenario # 1 (You have VMs)

create a folder `keys` in **the same level as ansible folder**. If you have already created VMs, copy the private keys into the `keys` folder and replace the `ansible_ssh_private_key_file` inside `hosts.yaml` with each VM private key.

here is an example of the `hosts.yaml` format:

```yaml

all:
  children:
    masters:
      hosts:
        master-node-1:
          ansible_host: IP
          ansible_user: cluster
          ip: PRIVATE_IP
          ansible_ssh_private_key_file: ../keys/master_node
          extra:
            taints:
              - node-role.kubernetes.io/control-plane:NoSchedule-
    workers:
      hosts:
        worker-node-1:
          ansible_host: IP
          ansible_user: cluster
          ip: PRIVATE_IP
          ansible_ssh_private_key_file: ../keys/worker_node
          extra:
            taints:
              - glueops.dev/role=glueops-platform:NoSchedule

```

then test if ansible can ssh into all the hosts using:

`ansible all -i inventory/hosts.yaml -m ping`

## Scenario # 2 (you need VMs)

There is no terraform in this repository — the modules that provision the VMs live in their own
repositories, and they are what generates `hosts.yaml`:

- `opentofu-module-GlueKube-AWS`
- `opentofu-module-GlueKube-Proxmox`

In the hosted flow you do not run either by hand: AutoGlue provisions the nodes and drops a
`platform.json` next to this Makefile, and `parser.py` turns it into `ansible/inventory/hosts.yaml`
and `.env` (`make .env`). See [how AutoGlue runs GlueKube](#how-autoglue-runs-gluekube) for what
drives that.

## How AutoGlue runs GlueKube

### bastion
the bastion(controller) is usally equiped with all the tools that gluekube needs, like docker, dig...etc

nothing in this repository is the entrypoint in the hosted flow. **AutoGlue** is: it SSHes into the
cluster's bastion host and runs GlueKube there as a container, mounting `platform.json` in as a
volume. the `Makefile` targets in this repository are what it calls inside that container —
`setup`, `sync`, `upgrade-cluster`, `rotate-master-nodes` and the rest are the interface between
the two tools, so renaming or removing one is an AutoGlue-visible change, not a local one.

the shape of the invocation:

```bash
# on the bastion, run by AutoGlue over ssh
docker run --rm \
  --volume /path/to/platform.json:/opt/gluekube/platform.json \
  <gluekube image> make setup
```

`/opt/gluekube` is not arbitrary — it is the `WORKDIR` in the `Dockerfile` and the default
`BASE_PATH` in `parser.py`, which is where `platform.json` is read from and where
`ansible/inventory/hosts.yaml` and `.env` are written. `make .env` runs `parser.py` before any
playbook, so a container started this way builds its own inventory and environment from the
mounted file.

running against a checkout on a workstation is the same thing without the container: set
`GLUEKUBE_BASE_PATH` to the checkout (the `.env` rule already does) so `parser.py` reads and writes
here instead of `/opt/gluekube`. that is the only difference between the two paths — everything
below this line is identical either way.

the SSH hop matters for a reason beyond convenience: the playbooks reach the nodes on their
**private** addresses, and the bastion is inside that network. the same run started from a
workstation outside it will fail at `ansible all -m ping` no matter what `hosts.yaml` says.

If you want throwaway VMs to try things on, the molecule scenarios under `ansible/molecule/`
build and destroy a whole cluster. All four — `test-cluster`, `scale-cluster`,
`rotate-master-nodes` and `upgrade-control-plane` — build on Proxmox, and each builds a **bastion** alongside the nodes and
runs the playbooks from it, for the reason in the paragraph above: the nodes have private
addresses only. See [ansible/molecule/readme.md](ansible/molecule/readme.md).

# Install Kubernetes

Now after you got `hosts.yaml`

move into the `ansible` folder and run the following commands

`export ANSIBLE_ROLES_PATH=$PWD/roles`
`export ANSIBLE_HOST_KEY_CHECKING=False`

create a file `.env` and add  the following secrets:

`RANDOM_TOKEN`: the format of token must be like the following: abcdef.abcdef0123456789

`CERTIFICATE_KEY`: The certificate key is a hex encoded string that is an AES key of size 32 bytes(AES 256 bit(HEX).

generate both locally — never with an online generator. the certificate key decrypts the
`kubeadm-certs` Secret, which holds the cluster CA private key, so anything that sees it owns the
cluster:

```bash
    kubeadm token generate                 # RANDOM_TOKEN
    kubeadm certs certificate-key          # CERTIFICATE_KEY
```

if you do not have `kubeadm` on your workstation, `openssl rand -hex 32` produces an equivalent
certificate key.

the `.env` also has to supply every variable `inventory/group_vars/` reads from the environment.
these have no default and no other producer — an unset one becomes an empty string and surfaces
much later as a broken cluster rather than an error:

```bash
export kubernetes_version=v1.34.11
export kubernetes_package_version=1.34.11-1.1
export containerd_package_version='2.4.2-4~*'    # glob over the per-distro suffix
export docker_package_version='5:29.10.0-1~*'    # docker-ce and docker-ce-cli, epoch included
export docker_buildx_plugin_version='0.39.0-1~*'
export docker_compose_plugin_version='5.7.2-1~*'
                                                 # all optional (empty = newest). the packages
                                                 # are held. new nodes get these at setup/sync;
                                                 # existing nodes only move on `make upgrade-cluster`
                                                 # -- see running `upgrade-cluster`
export loadbalancer_apiserver=ctrp.example.com   # the apiserver DNS record
export domain_name=example.com                   # kube-api.$domain_name goes in the certSANs,
                                                 # and the dex issuer is built from it
export network_service_cidr=192.168.0.0/16       # service_subnet
export calico_network_calico_cidr=172.16.0.0/16  # calico pod CIDR
export calico_nodeAddressAutodetectionV4=        # e.g. cidrs=10.0.0.0/8; leave empty for
                                                 # calico's firstFound, which picks the public
                                                 # interface on most cloud images
export calico_chart_version=v3.31.4
export calico_tigera_operator_version=v1.40.7

export AUTOGLUE_BASE_URL= AUTOGLUE_ORG_KEY= AUTOGLUE_ORG_SECRET=
export AUTOGLUE_ORG_ID= AUTOGLUE_RECORD_ID= AUTOGLUE_CLUSTER_ID=empty
```


in the container these come from `.env`, which `parser.py` writes from `platform.json`. the eight
version variables above (kubernetes, the four containerd/Docker pins, and calico) are the exception: `parser.py` only writes them when `platform.json`
carries them, and otherwise the pinned `ENV` defaults in the `Dockerfile` apply.

`playbooks/preflight.yaml` runs first on every `setup-cluster`, `sync-resources` and
`upgrade-cluster` run and names whichever of these is empty, before any node is touched.

then to allow ansible noticing the .env file, we need to export it like the following: `export $(grep -v '^#' .env | xargs)`

then test if ansible can ssh into all the hosts using:

`ansible all -i inventory/hosts.yaml -m ping`

to check the network before building anything:

`ansible-playbook -i inventory/hosts.yaml playbooks/check-network-connectivity.yaml`

it fails if a node is unreachable, if a node cannot reach the other nodes' private addresses, or
if the package mirrors are not reachable. it reports — without failing — whether the control-plane
endpoint resolves and which etcd/apiserver ports are open, both of which are expected to be
"not yet" before the first build.

if all the hosts pinged just fine, start creating the cluster by running:

`ansible-playbook -i inventory/hosts.yaml playbooks/setup-cluster.yaml`

after the playbook run successfully, you will see a kubeconfig file in `ansible/playbooks/.kube/config`

# The control-plane endpoint

`loadbalancer_apiserver` (`ctrp.<domain>`) is **not** a load balancer and there is no haproxy tier
in this repository. It is a single DNS A record holding the private address of **every** master,
created in AutoGlue and updated through its API by
`roles/master/tasks/master-node-rotation/update-dns-records.yaml` whenever the control plane
changes. `kubeadm`'s `controlPlaneEndpoint` points at it, so every joining node and every
kubeconfig resolves the API server through it.

What that means operationally:

- **Failover is client-side.** A client picks one of the returned addresses and, if it cannot
  connect, tries another. There is no health checking and no VIP, so a dead master keeps being
  handed out until DNS is updated.
- **DNS is only updated by a run.** `sync-resources.yaml` and `rotate-master-nodes.yaml` PATCH the
  record; nothing does it continuously. A master that dies unexpectedly stays in the record until
  you run one of them.
- **TTL bounds the recovery.** The record is written with a 60 second TTL, and the rotation path
  waits for at least two authoritative nameservers to agree before it continues.
- **The count must be odd.** etcd needs a quorum, so an even number of masters buys nothing over
  the odd number below it. `playbooks/preflight.yaml` refuses to run against an even count.

# Scale Nodes

we treat the `hosts.yaml` as the source of truth to our resources, so to **scale up or down** the nodes, it will be enough to modify the hosts.yaml file

Control-plane nodes are removed from etcd one at a time, after a health check, and transient etcd errors are retried. A node is deleted from Kubernetes only after its etcd member is gone, so if a removal still fails, sync fails and keeps that node; fix what the error points at (usually etcd health) and rerun sync to retry it.

example, the current `hosts.yaml` is:

```yaml

workers:
    hosts:
        worker-node-1:
            ansible_host: 138.199.157.195
            ansible_user: cluster
            ip: 10.0.0.21
            ansible_ssh_private_key_file: ../keys/worker_node
            extra:
              taints:
                  - glueops.dev/role=glueops-platform:NoSchedule

        worker-node-2:
            ansible_host: 138.199.163.163
            ansible_user: cluster
            ip: 10.0.0.22
            ansible_ssh_private_key_file: ../keys/worker_node
            extra:
              taints:
                  - glueops.dev/role=glueops-platform:NoSchedule

```

If we need to scale it up, we can just add another worker node

```yaml
workers:
  hosts:
    worker-node-1:
      ansible_host: 138.199.157.195
      ansible_user: cluster
      ip: 10.0.0.21
      ansible_ssh_private_key_file: ../keys/worker_node
      extra:
          taints:
              - glueops.dev/role=glueops-platform:NoSchedule

    worker-node-2:
      ansible_host: 138.199.163.163
      ansible_user: cluster
      ip: 10.0.0.22
      ansible_ssh_private_key_file: ../keys/worker_node
      extra:
          taints:
              - glueops.dev/role=glueops-platform:NoSchedule

    worker-node-3:
      ansible_host: 138.199.163.164
      ansible_user: cluster
      ip: 10.0.0.23
      ansible_ssh_private_key_file: ../keys/worker_node
      extra:
          taints:
              - glueops.dev/role=glueops-platform:NoSchedule

```

or to scale down we remove the desired worker node

```yaml

workers:
    hosts:
        worker-node-1:
            ansible_host: 138.199.157.195
            ansible_user: cluster
            ip: 10.0.0.21
            ansible_ssh_private_key_file: ../keys/worker_node
            extra:
              taints:
                  - glueops.dev/role=glueops-platform:NoSchedule

```

**Note:** you can both scale up and down at the same time, but if you do it, we will run the scale up first then scale down

**Note:** the number of control-plane nodes need to be odd number 

Now to run the syncing process, use the following command:

`ansible-playbook  -i inventory/hosts.yaml playbooks/sync-resources.yaml`

The cluster will scale up/down depending on your desired state. When the control plane changes,
the sync also **updates the `ctrp` DNS record** so it lists the masters that now exist — see
[the control-plane endpoint](#the-control-plane-endpoint).

to verify, run :

```bash
    export KUBECONFIG=$PWD/playbooks/.kube/config
    kubectl get nodes
```

# Firewalls

the two layers below only make sense against the normal topology, so start there: **every node
sits on a private subnet, except the load-balancer nodes, which are public.** masters and ordinary
workers have private addresses only and are reached through the bastion — which is why AutoGlue
SSHes into it to run anything, see [how AutoGlue runs GlueKube](#how-autoglue-runs-gluekube). the
nodes labelled `use-as-loadbalancer` are the deliberate exception: they hold the public addresses
and take ingress traffic on 80 and 443.

that split is what the firewalls are shaped around. a GlueKube cluster is normally protected by
**two independent firewalls**, and it is worth knowing which one covers what, because neither
covers everything and neither lives in this repository.

**1. the infrastructure firewall, in terraform/opentofu.** the cloud-level rules — security groups
on AWS, the Hetzner cloud firewall, the Proxmox per-VM firewall — are created by the same modules
that provision the VMs (`opentofu-module-GlueKube-AWS`, `opentofu-module-GlueKube-Proxmox`). this
is the layer that closes the node ports that must never be public: 2379/2380, 2381, 6443, 10250,
30000+. **there is no terraform in this repository**, so none of those rules are visible here and
nothing in `ansible/` will tell you if they are missing or wrong — check them in the module repo
for the cluster you are working on.

**2. Calico, on the load-balancer nodes only.** `roles/master/tasks/apply-calico-firewall.yaml`
selects the nodes labelled `use-as-loadbalancer`, reads the public interface each one persisted,
creates a Calico `HostEndpoint` per node for that interface, and applies the two policies in
`calico-global-network-policy.yaml.j2`: a `preDNAT` ingress policy allowing TCP 80 and 443 and
ICMP and denying everything else, plus an allow-all egress policy. the ingress half is what lets
ingress take public traffic on nodes that are deliberately exposed. the same file sets
`failsafeInboundHostPorts` on the `default` `FelixConfiguration` to UDP 68 only: Felix accepts its
failsafe ports ahead of every policy, and the defaults (TCP 22, 5473, 6443, ...) would otherwise
stay open on the public interface no matter what the deny rule says.

read the egress half carefully before relying on either: despite the name
(`allow-all-egress-lb-nodes`) it carries `selector: all()`, so it is **not** scoped to
load-balancer nodes — it is a cluster-wide allow-all egress `GlobalNetworkPolicy`, which outranks
Kubernetes `NetworkPolicy` and makes every egress NetworkPolicy in the cluster a no-op. that is
#480 and it is still open.

the gap between the two is the thing to hold onto: **Calico's policy applies to load-balancer nodes
and to nothing else.** masters and ordinary workers have no `HostEndpoint`, so no Calico policy is
enforced on their host interfaces. on the normal topology that is fine — those nodes have no public
address for anything to arrive on. it stops being fine the moment a master gets a public interface,
because then the infrastructure firewall is the only thing in front of the control-plane ports and
Calico will not catch a mistake there. treat "this master has a public IP" as the condition that
makes layer 1 load-bearing, and check it in the module repo rather than assuming.

the molecule scenarios do **not** stand in for layer 1.
`ansible/molecule/common/proxmox-provision.yml` builds no PVE firewall — neither NIC carries
`firewall=1` and no per-VM ruleset is written — so a scenario's nodes answer on 2381, 6443, 10250
and the NodePort range from their public address. that is a property of the test environment, not
of a deployed cluster, but it does mean the scenarios prove nothing about layer 1 and should only
run on a network where that exposure is acceptable.

# Running this against an existing cluster

`setup-cluster.yaml` builds a cluster; it is not what you point at one that already exists. the
three targets that do run against a live cluster are **`sync`**, **`upgrade-cluster`** and
**`rotate-certs-with-config`**, and this release changes something in each of them. what follows is
only about those three.

worth stating up front, because it is the difference that makes this list short: `install-addons`
and `install-calico` are reached only through the `master` role's `main.yaml`, which only
`setup-cluster.yaml` triggers. **none of the three targets below upgrades the Calico release or
touches the addons.** Ansible never runs a full package upgrade: that happens only in cloud-init on
first boot, which reboots afterwards. `sync` runs `prepare-nodes` only on a node it is adding.

## before `sync` or `upgrade-cluster`: regenerate `.env`

`playbooks/preflight.yaml` is new in this release and both of those import it. it stops the run on
an empty `certificate_key`, `random_token`, `service_subnet`, `calico_chart_version`,
`calico_tigera_operator_version`, `calico_network_calico_cidr`, or any of `autoglue_base_url`,
`autoglue_org_key`, `autoglue_org_secret`, `autoglue_record_id`. it also asserts Ubuntu, a full
`vX.Y.Z` `kubernetes_version` at 1.31 or newer, that `kubernetes_package_version` is the matching
minor, and that every host has a unique `ip`.

`parser.py` writes every one of those, so an `.env` regenerated with `make .env` from `platform.json`
passes. an `.env` hand-written before this release may not.

`rotate-certs-with-config.yaml` does **not** import preflight — it runs straight into the plays.

## waiting for cloud-init

`playbooks/wait-for-cloud-init.yaml` runs first in `make ping-servers` and is imported by
`preflight.yaml` and `rotate-master-nodes.yaml`, so any entry point that can meet a brand-new node
waits for it. On a settled node it takes a few seconds.

Nodes built from `opentofu-module-GlueKube-cloudinit` run `package_upgrade` and then always reboot
(`power_state`). After the reboot, `cloud-init status` only covers the new boot. It reports `done`
even when the first boot failed. So the module's `power_state.condition` saves the first boot's
`cloud-init status --format json`, together with that boot's `boot_id`, to
`/var/lib/cloud/instance/first-boot.json` before the reboot. `playbooks/files/cloud_init_state.py`
reads the marker and puts each node in one of these states:

| state | meaning | the wait |
| --- | --- | --- |
| `legacy` | the cloud-config doesn't mention the marker (built before it existed) | warns if cloud-init reported errors, never stops |
| `provisioning` | cloud-init still running | waits |
| `pending` | no marker yet, or the marker is from the current boot | waits for the reboot; fails if it never comes |
| `failed` | new boot, and the marker records errors, a first boot still `running` at reboot, or is unparsable | **stops the run** and prints the saved errors |
| `ready` | new boot, clean marker, current boot rc 0 or 2 | passes |

Warnings (`cloud-init status` rc 2: `WARNING`/`DEPRECATED`, usually a skipped key) don't stop a
node, but they are printed per node. A `failed` node can't be repaired in place. Inspect
`first-boot.json` and `/var/log/cloud-init-output.log`, then replace the node. The wait works
under `--check` too.

## running `sync`

the risk here is the node diff, and it is worth two minutes before every run.

`sync` computes what to add and what to remove as an **exact set difference** between the host keys
in `hosts.yaml` and the node names `kubectl get nodes` returns
(`roles/common/tasks/collect-node-lists.yaml`). nothing in this repository forces those two
namespaces to agree — there is no `nodeRegistration.name` and no `--hostname-override` anywhere.

so a single inventory key that does not match a kubelet node name character-for-character puts a
**live, healthy node** into `nodes_to_remove`, and the removal path cordons it, drains it,
`kubectl delete node`s it and removes its etcd member. confirm they match first:

```bash
# from ansible/ -- these two lists must be identical
ansible-inventory -i inventory/hosts.yaml --list \
  | jq -r '.masters.hosts[], .workers.hosts[]' | sort

kubectl get nodes -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | sort
```

what is *not* a risk: an existing node is never re-joined or reset — both `join-nodes.yaml` files
gate every task on the node not already appearing in `kubectl get nodes` — and `prepare-nodes` is
gated on `inventory_hostname in nodes_to_add`, so only a genuinely new node is prepared.

one fix in this release matters here: `sync` used to abort on every worker with an
`AnsibleUndefinedVariable`, because the orchestrator election published its result only to the
masters. adding a worker silently did nothing. that is fixed — the election now publishes an
`orchestrator` group, which is global, and every host adopts it.

## running `upgrade-cluster`

- **bump the version first.** change `kubernetes_version` and `kubernetes_package_version` in
  `.env`. `kubeadm upgrade apply` at the version already installed does not regenerate the
  static-pod manifests, so a same-version run does not do what it looks like it does.
- **watch the drains.** the cordon/drain steps in `playbooks/upgrade-cluster.yaml` carry no
  `--timeout`, and the uncordon is a separate task rather than an `always`. a blocking
  PodDisruptionBudget hangs the upgrade indefinitely, and a drain that fails leaves the node
  cordoned — recover with `kubectl uncordon <node>` by hand. this predates this release.
- **take your own etcd snapshot.** as noted under [Day-2 operations](#day-2-operations), there is
  no backup or restore path in this repository, so an upgrade is not recoverable from within this
  tooling.
- **it will not switch etcd to port 2381.** `kubeadm upgrade` re-renders the static pods from the
  cluster's `kubeadm-config` ConfigMap, and nothing on this path updates that ConfigMap. see
  [Etcd metrics](#etcd-metrics) and
  [running `rotate-certs-with-config`](#running-rotate-certs-with-config) below.
- **it moves containerd/Docker onto their pins and applies the node sysctls.** each node's
  installed `containerd.io`/`docker-ce*` versions are compared with the four pins in `.env`. a node
  that differs is drained (the orchestrator included), upgraded and re-held. this is the only path
  by which a pin change, including a containerd/runc security fix, reaches nodes that already exist:
  `prepare-node` runs only for nodes being added. nodes from before the packages were held get the
  hold here. the kernel modules and sysctls from `roles/common/tasks/kernel-tuning.yaml` are
  reapplied on every node, and the kube-proxy ConfigMap gets `conntrack.maxPerCore: 0`, so
  kube-proxy stops lowering `nf_conntrack_max`. `sync` and `rotate-master-nodes` set the same
  ConfigMap value before any new node joins, so the nodes they add keep 1048576. nodes they don't
  replace keep their current value until replaced or upgraded. under `upgrade-control-plane` the workers are
  skipped and pick these up only when they are replaced.
- **it switches the Ubuntu apt sources to the mirror.** every node's `ubuntu.sources` is replaced
  and `sources.list` emptied (see [Apt sources](#apt-sources)), so any custom mirror or backports
  line in them is dropped.

## running `upgrade-control-plane`

for clusters whose workers run jobs that can't be drained. it runs `playbooks/upgrade-cluster.yaml`
with `upgrade_workers=false`: preflight, the orchestrator and every master are upgraded exactly as
under `upgrade-cluster`, and the worker play matches no hosts, so no worker is even connected to. the old workers keep
their kubelet, which the apiserver accepts up to three minors behind it.

the workers are then replaced rather than upgraded:

1. bump `kubernetes_version` and `kubernetes_package_version` in `.env`, then
   `make upgrade-control-plane`.
2. add the new workers to `hosts.yaml` and `make sync`. they are prepared with the
   `kubernetes_package_version` from `.env`, so they join at the new version.
3. `kubectl cordon` the old workers by hand. running pods stay where they are; new ones land on the
   new workers.
4. once an old worker has nothing left but DaemonSet pods, remove it from `hosts.yaml` and
   `make sync`.

- **the masters are still drained.** this only spares workloads on the workers.
- **only remove workers that are already empty.** `sync`'s scale-down runs `kubectl drain`, which
  evicts whatever is still running there.
- **pods on local-path volumes can't move.** their PV is pinned to the old node and goes with it.

## running `rotate-certs-with-config`

**this playbook re-uploads the cluster's `kubeadm-config` ConfigMap on every run.** it sets
`allow_config_change: true` in its own play vars, so #450's drift guard is disabled by default here
and `kubeadm init phase upload-config kubeadm` runs unconditionally on the orchestrator.

that is deliberate — it is the only path in this repository that moves an existing cluster onto etcd
metrics on 2381, and every cluster built before that change would otherwise fail the guard on its
first run. but understand what it means: the ConfigMap is rewritten from **your current `.env`**, in
full, not just the etcd field. a stale `kubernetes_version`, `service_subnet`, `domain_name` or
`loadbalancer_apiserver` is uploaded along with everything else, and every later `kubeadm join` and
`kubeadm upgrade` reads it.

so before running: **regenerate `.env` from `platform.json`**, and read the `Report the
configuration difference` task in the output — it still prints `cluster:` against `rendered:`
whenever the two disagree, which is the only thing standing between a stale variable and a
cluster-wide change.

to put the guard back for one run:

```bash
ansible-playbook -i inventory/hosts.yaml playbooks/rotate-certs-with-config.yaml \
  -e allow_config_change=false
```

a `0.0.0.0` entry in `certSANs` is excluded from the comparison on both sides, so it never shows up
in that diff on an older cluster.

**what it renews.** `kubeadm certs renew all` — the whole PKI: apiserver, apiserver-etcd-client,
apiserver-kubelet-client, etcd/server, etcd/peer, etcd-healthcheck-client, front-proxy-client, and
the admin/controller-manager/scheduler kubeconfigs. up to this release the playbook regenerated
`apiserver.{crt,key}` and nothing else, so an operator who followed this section still had every
other certificate expiring on its original schedule. the apiserver certificate is then rebuilt a
second time from the rendered config, which is what applies a changed `certSANs` list.

the playbook runs `serial: 1` and parks the static pod manifests one master at a time to restart
them onto the new certificates — the apiserver first, then etcd, controller-manager and scheduler
once it is ready again. each park is wrapped in `block`/`always` with `creates:`/`removes:` guards,
so an interrupted run restores the manifests on the way out and re-running is safe. one master's
etcd member is down at a time, so a 3-node cluster keeps quorum throughout.

`/opt/kubernetes/.kube/config` is refreshed from the renewed `admin.conf` at the end, and the run
finishes by printing `kubeadm certs check-expiration` — read it, it is the confirmation that the
rotation did what you asked.

## `/opt/kubernetes` has to exist on the elected orchestrator

this one bites `sync` and `upgrade-cluster` both, and only in one situation.

both write scratch state into `/opt/kubernetes` on whichever master the orchestrator election picks
— `sync` writes its node lists and the taint/label script there, `upgrade-cluster` writes
`upgrade_plan.txt` — and neither playbook runs `prepare-nodes`, which is what creates the directory.
on a cluster built before this release it exists **only on the master that originally ran
`kubeadm init`**.

the election picks the first master whose apiserver answers `/readyz`, which is normally that same
node, so in the ordinary case this never comes up. it comes up when that node is down or excluded by
`--limit` — exactly when you most want `sync` to work — and the run then fails on a missing
directory rather than on anything meaningful.

this is fixed in this release — `collect-node-lists.yaml` and `first-node-upgrade.yaml` both create
the directory themselves now, so neither target depends on which master is elected. the note stays
because a cluster running an older checkout of this repo still has the gap; there,
`mkdir -p /opt/kubernetes` on the elected master and re-run.

## what happens to etcd metrics

the task that published the `etcd-client-certs` secret into the monitoring namespace is gone in this
release. the secret already in your cluster is **not** deleted, so existing monitoring keeps working
— but nothing refreshes it after a certificate rotation. moving to the 2381 listener is the
`rotate-certs-with-config -e allow_config_change=true` step described above, and the serviceMonitor
in glueops-core has to be repointed to match. see [Etcd metrics](#etcd-metrics) for the detail.

# Day-2 operations

Everything below runs from the `ansible/` directory with `.env` sourced. `preflight.yaml` runs
first on the starred ones and stops the run if a variable or the inventory shape is wrong.

> **pointing any of these at a cluster that already exists? read
> [Running this against an existing cluster](#running-this-against-an-existing-cluster) first.**
> `sync-resources.yaml` can remove a healthy node if the inventory names and the Kubernetes node
> names disagree, and `rotate-certs-with-config.yaml` re-uploads the cluster's `kubeadm-config`
> ConfigMap from your `.env` on every run.

| I want to | Run | |
|---|---|---|
| add or remove a worker or a master | edit `hosts.yaml`, then `playbooks/sync-resources.yaml` | ★ |
| replace every master with new machines | `playbooks/rotate-master-nodes.yaml` | |
| upgrade Kubernetes | bump the versions in `.env`, then `playbooks/upgrade-cluster.yaml` | ★ |
| upgrade the masters only and replace the workers instead of draining them | bump the versions in `.env`, then `make upgrade-control-plane` — see [running `upgrade-control-plane`](#running-upgrade-control-plane) | |
| rotate the control-plane certificates | `playbooks/rotate-certs-with-config.yaml` | |
| re-apply labels and taints only | `playbooks/setup-cluster.yaml --tags label_nodes` | |
| move local-path-provisioner to Helm — once per pre-existing cluster; until you do, `setup-cluster.yaml` skips the release and says so | `playbooks/migrate-local-path-provisioner.yaml` | |
| move Calico to the mirrored registries — once per cluster installed before the switch | `playbooks/migrate-calico-registry.yaml` | |
| reclaim etcd disk space (defragment) | `make defrag-etcd` — see [defragmenting etcd](#defragmenting-etcd) | |
| check the network before any of the above | `playbooks/check-network-connectivity.yaml` | |

**There is no etcd backup or restore path in this repository.** Nothing here snapshots etcd before
an upgrade and there is no playbook to restore one, so an upgrade is not recoverable from within
this tooling — take a snapshot yourself, or restore from the platform's own backups. Adding it is
tracked separately. (`make defrag-etcd` does take a snapshot, but only for its own run, and there
is still no restore playbook.)

## defragmenting etcd

etcd's auto-compaction (`auto-compaction-retention: 1h`) frees space inside the db file but never
shrinks the file, so `dbSize` keeps growing toward `quota-backend-bytes` (8GB). If it reaches that,
etcd raises a `NOSPACE` alarm and the cluster turns read-only: the apiserver can serve reads but
cannot write anything, not even node heartbeats. `make defrag-etcd` is the way back, following
etcd's own recovery order (compact, defrag, disarm):

1. checks that every member is reachable and that the etcd members match the inventory's masters.
   a member whose only error is the `NOSPACE` alarm counts as healthy; a `CORRUPT` alarm stops
   the run before anything is touched.
2. saves a snapshot on the orchestrator to `/var/lib/etcd-backup/etcd-<UTC timestamp>.db` and keeps
   the newest 3
3. with `NOSPACE` raised, compacts etcd to the current revision. that drops the history
   auto-compaction has not reached yet, which is the space the defrag can give back.
4. defragments one member at a time, followers first and the leader last, pinned to that host's own
   `127.0.0.1:2379` (never `--cluster`), and checks cluster health after each one. before the
   leader's turn it hands leadership to a member that is already done (`etcdctl move-leader`), so a
   long defrag cannot start an unplanned election.
5. disarms `NOSPACE`, then writes a test key to prove etcd accepts writes again. if it doesn't, the
   live data itself fills the quota, and the run fails saying so: no defrag can shrink live data.
   raise `quota-backend-bytes` or find what is filling etcd. it also fails if a member is still
   at 80% of the quota or more, since that would raise `NOSPACE` again soon.

a member blocks reads and writes while it defragments. with no alarm raised it is a routine defrag:
a member with less than 100MB to reclaim (`dbSize - dbSizeInUse`) is skipped. with `NOSPACE`
raised no member is skipped, because `dbSizeInUse` only refreshes on a write and `NOSPACE` rejects
writes. to see the sizes first, run `etcdctl endpoint status --cluster -w table` on a master.

| override | default | |
|---|---|---|
| `-e master_etcd_defrag_force=true` | `false` | defragment every member, even ones under the threshold |
| `-e master_etcd_defrag_min_free_mb=N` | `100` | the skip threshold |
| `-e etcd_defrag_snapshot=false` | `true` | skip the snapshot |
| `-e etcd_defrag_max_used_pct=N` | `80` | fail the run if a member is still at or above this share of the quota afterwards |
| `-e etcd_defrag_snapshot_dir=PATH` / `-e etcd_defrag_snapshot_keep=N` | `/var/lib/etcd-backup` / `3` | where snapshots go and how many to keep |

the make target takes no extra arguments, so to override any of these run the playbook directly:
`ansible-playbook -i ansible/inventory/hosts.yaml ansible/playbooks/defrag-etcd.yaml -e master_etcd_defrag_force=true`.

### when a defrag run fails

every command below runs as root on a master, with this helper:

```sh
sudo -i
export ETCDCTL_API=3
ectl() { etcdctl --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
                 --key=/etc/kubernetes/pki/etcd/server.key "$@"; }
ectl endpoint status --cluster -w table   # DB SIZE, IS LEADER and ERRORS for every member
ectl alarm list
grep -o -- '--quota-backend-bytes=[0-9]*' /etc/kubernetes/manifests/etcd.yaml
```

**a defrag timed out.** *Defragment the etcd member on &lt;host&gt;* failed with `context deadline
exceeded`. etcdctl gives up after 5 minutes, but the member keeps defragmenting. the run stops
there, and the members after it are untouched. don't restart etcd. wait, and on that host watch
`ectl --endpoints=https://127.0.0.1:2379 endpoint status -w table` until it answers again with a
smaller DB SIZE, and `ectl endpoint health --cluster` until every member is healthy. then re-run
with the snapshot off, since the first run already took one:
`ansible-playbook -i ansible/inventory/hosts.yaml ansible/playbooks/defrag-etcd.yaml -e etcd_defrag_snapshot=false`.
members already defragmented are skipped. if `NOSPACE` is still raised they are defragmented
again, which is quick on a small db, and compacting a second time is harmless.

**the run failed partway and `NOSPACE` is still raised.** the last play never ran, so the alarm is
still up and the cluster is still read-only. the simplest fix is to deal with whatever stopped the
run and run `make defrag-etcd` again. by hand, the same order:

1. compact to the current revision. `required revision has been compacted` means it already was:
   ```sh
   rev=$(ectl endpoint status -w json | jq '.[0].Status.header.revision')
   ectl compact "$rev" --physical
   ```
2. defragment every member whose DB SIZE is still large, **one at a time, leader last**, each on
   its own master: `ectl --endpoints=https://127.0.0.1:2379 --command-timeout=5m defrag`. before
   the leader's, hand leadership off from the leader's own master:
   `ectl --endpoints=https://127.0.0.1:2379 move-leader <hex id of a done member>` (`ectl member list`
   prints ids in hex).
3. once every member's DB SIZE is well under the quota, disarm and prove a write gets through:
   ```sh
   ectl alarm disarm
   ectl put /gluekube/defrag-etcd/write-check x && ectl del /gluekube/defrag-etcd/write-check
   ```

if the put fails, or `NOSPACE` comes straight back, the live data itself fills the quota (the run
fails at *Etcd is writable again, with room to spare* for the same reason). no defrag can fix
that: raise `quota-backend-bytes` in `kubeadm-stacked-config.yaml.j2` and roll it out, or find what
is filling etcd. never `alarm disarm` with a `CORRUPT` alarm raised; that member has to be removed
and re-added, or the cluster restored.

### the defrag snapshot, and restoring from it

**where it is.** the snapshot is taken on the orchestrator, which every run elects afresh: the first
master whose apiserver answers. so it is not always the same master. the run prints it under
*Report the snapshot* as `etcd snapshot saved on <host> at /var/lib/etcd-backup/etcd-<UTC>.db`.
without the log, run `ls -lt /var/lib/etcd-backup/` on every master. each master keeps only its own
newest 3, so older snapshots can be on other masters.

**restoring is a last resort.** it rolls the whole cluster back to the moment of the snapshot, and
everything written since is lost: deployments, secrets, leases, node registrations. a `NOSPACE` that
the steps above can clear is never a reason to restore. every master is restored from **the same
file in one go**. restoring one member on its own leaves it disagreeing with the other two.

1. copy the snapshot to every master, e.g. to `/root/etcd-restore.db`.
2. on every master, stop etcd and the apiserver by moving their static pod manifests out:
   ```sh
   mkdir -p /root/manifests-stopped
   mv /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests/kube-apiserver.yaml /root/manifests-stopped/
   ```
   wait until `pgrep -x 'etcd|kube-apiserver'` prints nothing.
3. on every master, read its own member name and peer URL:
   `grep -E -- '--(name|initial-advertise-peer-urls)=' /root/manifests-stopped/etcd.yaml`.
   build the full member list from all of them, as
   `<name1>=https://<ip1>:2380,<name2>=https://<ip2>:2380,<name3>=https://<ip3>:2380`. the
   manifest's own `--initial-cluster` can list fewer masters than there are now.
4. on every master, move the old data aside and restore into a fresh one:
   ```sh
   mv /var/lib/etcd /var/lib/etcd.before-restore
   ETCDCTL_API=3 etcdctl snapshot restore /root/etcd-restore.db \
     --name <this master's name> \
     --initial-advertise-peer-urls https://<this master's ip>:2380 \
     --initial-cluster '<the full list from step 3>' \
     --data-dir /var/lib/etcd
   ```
   etcdctl 3.5+ prints `Deprecated: Use etcdutl snapshot restore instead`. the command still
   works, and apt doesn't ship `etcdutl`.
5. on every master, put etcd back first, then the apiserver once `ectl endpoint health --cluster`
   reports every member healthy:
   ```sh
   mv /root/manifests-stopped/etcd.yaml /etc/kubernetes/manifests/
   mv /root/manifests-stopped/kube-apiserver.yaml /etc/kubernetes/manifests/
   ```
6. check `ectl member list`, `ectl endpoint health --cluster` and `kubectl get nodes`. delete
   `/var/lib/etcd.before-restore` only once the cluster has been fine for a while.

# Apt sources

after `prepare-node`, nodes fetch every apt package through the mirror, including the Ubuntu
suites: the `apt_sources` role replaces `ubuntu.sources` with the mirror's `ubuntu-<codename>`,
`-updates` and `-security` repositories and empties `sources.list`. it runs wherever
`prepare-node` does (`setup`, `rotate-master-nodes`, the nodes `sync` adds) and on every
`upgrade-cluster`. cloud-init's first boot still uses the image's own sources. apt gives up on the
first HTTP error for a file, so the apt install and download tasks retry, and each apt update is
killed after 5 minutes and retried (`roles/common/tasks/apt-update.yaml`): a stalled update
otherwise hangs until the run is killed.

# Renewing apt signing keys

nodes trust three apt signing keys: Kubernetes, Docker and Helm, plus the CRIU PPA's key on clusters
with [live migration](#live-migration-pod-migration) on. the `Dockerfile` fetches them into
`/opt/gluekube/apt-keys` and fails the build unless each matches its pinned fingerprint; the
`apt_keys` role copies them onto nodes before the first apt cache update.

- **a renewal** (same fingerprint, later expiry; the Kubernetes key expires 2026-12-29): once the
  vendor has renewed, cut a release and run `setup` or `upgrade-cluster` on every cluster with it
  before the old key expires. images built earlier carry the old key.
- **a new key** fails the build until its pin is changed in the `Dockerfile` and in
  `ansible/molecule/common/bastion-prepare.yml`.
- **from a checkout, not the image:** copy the keys out of a released image first:
  `id=$(docker create ghcr.io/glueops/gluekube:<tag>) && sudo docker cp "$id":/opt/gluekube/apt-keys /opt/gluekube/ && docker rm "$id"`

a key problem shows up as the *Update the apt package lists* task failing, with `EXPKEYSIG`,
`NO_PUBKEY`, `Missing key` or `not readable by user '_apt'` in its output.

# Live migration (pod-migration)

opt-in node preparation for the pod live-migration controller, which checkpoints a pod with CRIU
through containerd and restores it on another node. with `live_migration_enabled` set,
`roles/common/tasks/live-migration.yaml` runs inside `prepare-node` on every node it prepares and:

- installs `criu` from Launchpad's `criu/ppa`, directly (not through the `repo.gpkg.io` mirror), signed by
  `/etc/apt/keyrings/criu.gpg` (key `4E2A48715C45AEEC077B48169B29EEC9246B6CE2`, pinned in the
  `Dockerfile` and `ansible/molecule/common/bastion-prepare.yml` like the other keys). it goes in
  before containerd is restarted: containerd caches a missing `criu`.
- writes `/etc/criu/runc.conf` with `tcp-established`, `skip-in-flight` and `file-locks`, the CRIU
  options runc applies to every dump and restore.
- turns on `enable_experimental_restore_via_create` in `/etc/containerd/config.toml`, and points
  the CRI registry `config_path` at `/etc/containerd/certs.d`.
- writes `/etc/containerd/certs.d/<host:port>/hosts.toml` for each plain-HTTP registry listed.
- pins and holds `containerd.io` when `containerd_package_version` is set, and fails the run if the
  installed containerd is 2.4 or newer.

containerd is restarted when its config, `criu` or `runc.conf` changed. without the flag none of
this runs, and `config.toml` comes out exactly as before.

| variable (env / `.env`) | default | |
|---|---|---|
| `live_migration_enabled` | `false` | `true` to turn it on |
| `containerd_package_version` | empty: not pinned | full `containerd.io` version, e.g. `2.3.6-1~ubuntu.24.04~noble` (`apt-cache madison containerd.io`) |
| `live_migration_insecure_registries` | empty | comma-separated `host:port` list, e.g. `10.0.0.5:5000` |
| `criu_apt_repo` | `https://ppa.launchpadcontent.net/criu/ppa/ubuntu` | where CRIU comes from; point it at a mirror if you add one |

in the container, `parser.py` writes these to `.env` from `platform.json`'s `metadata`
(`live_migration_enabled: true`, and the other three, a list for the registries) — only when
`live_migration_enabled` is true.

**containerd must stay below 2.4**: 2.4 removed restore via CreateContainer. it has been tested with
`containerd.io` 2.3.6 from Docker's repository. Docker's repository already ships 2.4, so a
node built without a pin gets 2.4 and the run stops at *Refuse containerd 2.4 or newer* — set
`containerd_package_version`. the pin is held with dpkg so neither the dist-upgrade in
`prepare-node` nor unattended-upgrades moves it; clearing the variable later does **not** release
the hold (`apt-mark unhold containerd.io` on each node). removing a registry from
`live_migration_insecure_registries` does not delete its `hosts.toml` either.

**nodes need egress to `ppa.launchpadcontent.net`.** unlike every other package source, CRIU is
not mirrored through `repo.gpkg.io` yet, so a node that can only reach the mirror fails at the
*Update the apt package lists* task after *Add the CRIU repository*. the PPA publishes jammy, noble
and resolute, and each node uses its own codename. to move it behind a mirror later, create an apt
proxy of `https://ppa.launchpadcontent.net/criu/ppa/ubuntu` (a Nexus apt proxy serves one
distribution, so one per codename) and set `criu_apt_repo` to it.

**where it applies.** `prepare-node` is reached by `make setup` (every node) and, through `make sync`,
only by the nodes `sync` adds — `sync` never re-prepares an existing node, so turning the flag on
and running `sync` changes nothing on the nodes already in the cluster. to apply it to existing
nodes, run `make setup` with the flag set. on a live cluster that is more than this feature: the
whole `prepare-node` on every node, including the `apt upgrade: dist`, plus `install-addons` and
`install-calico` (see [Running this against an existing cluster](#running-this-against-an-existing-cluster)).
it also **restarts containerd** on every node whose config changed, in parallel across the play's
hosts rather than one node at a time. running containers survive a containerd restart (their shims
stay up), but kubelet loses the runtime for those seconds.

# Upgrade Cluster

## Rotate Certs

`ansible-playbook  -i inventory/hosts.yaml playbooks/rotate-certs-with-config.yaml`


## Upgrade Version

this will update the whole cluster versions

first you need to change the `kubernetes_version` and `kubernetes_package_version` to the desired version, then apply:

`ansible-playbook  -i inventory/hosts.yaml playbooks/upgrade-cluster.yaml`

## Etcd metrics

etcd exposes a metrics/health-only listener on **port 2381** over plain HTTP. it serves `/metrics`
and `/health` and nothing else — no key data and no write path — so Prometheus can scrape it without
holding an etcd client certificate.

that port is **unauthenticated**, so it must not be reachable from outside the cluster. it binds to
`0.0.0.0`, and that is not a choice this repo can make differently: kubeadm uploads
`ClusterConfiguration` to the `kubeadm-config` ConfigMap and replays it verbatim on every
control-plane node, so it cannot carry a per-node bind address. **nothing in `ansible/` closes
2381**: of the two firewalls described under [Firewalls](#firewalls), the Calico layer covers
load-balancer nodes only, so masters are protected by the terraform/opentofu layer alone. if your
control-plane nodes have public IPs, that is where 2381 has to be blocked.

binding to every interface is an accepted trade, not an oversight, and it rests on an assumption
worth stating: **masters are expected to be on private addresses, and any master that does have a
public interface must be firewalled.** if that stops being true for a cluster, 2381 is on the
internet. watch for the case where the infrastructure firewall is attached per server rather than
per project — on Hetzner it is — because a master added by a scale-up, or rebuilt, can come up
attached to nothing and serve `/metrics` publicly from the moment etcd starts. the alternative considered was binding each node
to its own LAN address by rewriting the rendered `etcd.yaml` after every kubeadm command that
writes it; it was dropped as more moving parts than the firewall requirement is worth.

**existing clusters do not pick this up by upgrading.** the listener is an `extraArgs` entry in
`ClusterConfiguration`, and a cluster built before this change has a `kubeadm-config` ConfigMap
without it. `kubeadm upgrade apply` runs with no `--config`, so it re-renders the etcd static pod
from that ConfigMap and etcd comes back on kubeadm's own default, `http://127.0.0.1:2381`. joining
or rotating a master does not help either — `kubeadm join` takes a `JoinConfiguration` and reads
its etcd settings from the same ConfigMap.

the ConfigMap has to be updated first, which in this repo means one playbook:

```
ansible-playbook -i inventory/hosts.yaml playbooks/rotate-certs-with-config.yaml
```

that runs `kubeadm init phase upload-config kubeadm --config`. the playbook sets
`allow_config_change: true` in its play vars, so no flag is needed — but that also means it
re-uploads the *whole* rendered ClusterConfiguration from your current `.env`, not just the etcd
field. regenerate `.env` first and read the `Report the configuration difference` task in the
output before letting a run through. see
[running `rotate-certs-with-config`](#running-rotate-certs-with-config).

the listener then appears the next time the etcd manifest is regenerated, which in practice means
**the next real version upgrade** — `kubeadm upgrade apply` with the version the cluster is already
on does not work, so it cannot be triggered on demand, and a master rotation does not cover the
orchestrator (`rotate-nodes.yaml` excludes it from the remove list). nothing is broken while
waiting: a cluster built before this change is still scraping `https://<node>:2379` with its
existing `etcd-client-certs` secret. verify on the node (`curl -sS http://<master ip>:2381/health`)

the cluster no longer publishes an `etcd-client-certs` secret into the monitoring namespace: the
task that minted it is gone, because `http://<node>:2381` is all Prometheus needs. the
kube-prometheus-stack serviceMonitor in glueops-core has to be pointed there — a serviceMonitor
still scraping `https://<node>:2379` with `etcd-client-certs` will find neither the secret nor a
reason to hold one.

### migrating an existing cluster, in order

no single step does this on its own — 2 uploads the config and 3 is what actually re-renders the
etcd static pod. run them in this order:


1. **`rotate-certs-with-config.yaml`** — this uploads the `kubeadm-config`
   ConfigMap with `listen-metrics-urls`; it does **not** change the running etcd, which is parked
   and restored from the same manifest.
2. **the next real version upgrade** (`upgrade-cluster.yaml`). `kubeadm upgrade apply` re-renders
   `etcd.yaml` from the ConfigMap uploaded in 3, and the listener comes up. a same-version upgrade
   does not work, so this cannot be forced — the cluster keeps scraping 2379 until then.
3. **verify on each master**: `curl -sS http://<master ip>:2381/health`.
4. **repoint the glueops-core serviceMonitor** to `http://<node>:2381`.
5. **delete the leftover `etcd-client-certs` secret** from the monitoring namespace.

running 3 without 2 is the failure case worth naming: the upgrade re-renders from the old ConfigMap
and etcd comes back on kubeadm's default `http://127.0.0.1:2381`, which Prometheus cannot reach.

## Migrate local-path-provisioner to Helm

local-path-provisioner is now installed with its Helm chart. clusters that were provisioned before
that change still carry the resources created with `kubectl apply`, and Helm refuses to take them
over, so run once per cluster:

```bash
make migrate-local-path-provisioner            # from the repo root, loads .env for you
ansible-playbook -i inventory/hosts.yaml \
  playbooks/migrate-local-path-provisioner.yaml    # from ansible/, with .env already sourced
```

the playbook keeps the `local-path` storage class in place and recreates the provisioner itself with
Helm. existing volumes and their data are not touched, only the provisioning of new volumes pauses
for a few seconds. re-running is safe because it reads the `meta.helm.sh/release-name` annotation
off the deployment first and skips the migration entirely once Helm owns it — the annotation, not a
guess. it ends by waiting on the rollout, so a run that leaves the cluster without a provisioner
fails loudly instead of silently.

**run it, but `setup-cluster.yaml` no longer breaks if you have not.** `install-local-path-provisioner.yaml`
reads `app.kubernetes.io/managed-by` off the `local-path` storage class first: anything other than
`Helm` means the manifest install is still there, and the Helm release is **skipped with a message
pointing here** instead of aborting on `invalid ownership metadata … missing key "meta.helm.sh/release-name"`.
that abort used to remove the orchestrator from the run, which silently took the **Taint Nodes** and
**Apply Calico Firewall rules** plays down with it — both are `hosts: orchestrator` and were skipped
without a word.

skipping, not adopting, is the deliberate choice: the storage class can be adopted with an annotate
and a label, but the Deployment cannot — `spec.selector` is immutable and the chart uses different
labels — so a genuine adoption has to delete the running provisioner first. that is destructive, and
it belongs in a playbook you ran on purpose rather than in a routine `make setup`. until you run the
migration your cluster keeps the manifest install and stays on the old provisioner. this only affects
`setup-cluster.yaml`; `sync`, `upgrade-cluster` and `rotate-certs-with-config` never install addons.

to check which state a cluster is in, read the annotation rather than guessing:

```bash
kubectl -n local-path-storage get deploy local-path-provisioner \
  -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}'
```

an empty result on a deployment that exists means the manifest install — migrate. `local-path-provisioner`
means Helm already owns it and there is nothing to do.

## Migrate Calico to the mirrored registries

`calico.yaml.j2` now pulls the operator and every calico-system image through the Nexus mirrors
(`quay.repo.gpkg.io`, `dockerhub.repo.gpkg.io`). the registries are Helm values of the `calico`
release, which the tigera-operator chart turns into the `Installation` CR, and no playbook after
`setup-cluster.yaml` re-applies that release, so clusters installed earlier keep the old registries
until you run once per cluster:

```bash
make migrate-calico-registry            # from the repo root, loads .env for you
ansible-playbook -i inventory/hosts.yaml \
  playbooks/migrate-calico-registry.yaml    # from ansible/, with .env already sourced
```

keep `calico_chart_version` and `calico_tigera_operator_version` at what the cluster already runs,
otherwise this is also a Calico upgrade, and make sure the mirrors serve those tags first. the
operator restarts, then calico-node rolls one node at a time: running pods keep their traffic, new
pods on a node wait a few seconds while its calico-node restarts. do not `kubectl edit` the
Installation instead — Helm owns it and the next upgrade reverts the change.

the playbook waits until every deployment and daemonset in `tigera-operator`, `calico-system` and
`calico-apiserver` references a `*.repo.gpkg.io` image, then for the calico-node rollout, so a
release Helm did not actually upgrade fails loudly. re-running it is a no-op.
