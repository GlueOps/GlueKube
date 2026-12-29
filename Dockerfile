FROM python:3.14-slim@sha256:38252129834048ebaf378a26f982717f92dc6328708291e8638eb3d9c5940e58



# Set environment variables
ENV DEBIAN_FRONTEND=noninteractive
ENV kubernetes_version="v1.35.9"
ENV kubernetes_package_version="1.35.9-1.1"
# containerd/Docker pins (roles/common/tasks/install-container-runtime.yaml). Tracked by the
# regex manager in renovate.json; a bump reaches existing nodes through `make upgrade`.
# renovate: datasource=deb depName=containerd.io registryUrl=https://download.docker.com/linux/ubuntu?suite=noble&components=stable&binaryArch=amd64
ENV containerd_package_version="2.4.2-4~*"
# renovate: datasource=deb depName=docker-ce registryUrl=https://download.docker.com/linux/ubuntu?suite=noble&components=stable&binaryArch=amd64
ENV docker_package_version="5:29.10.0-1~*"
# renovate: datasource=deb depName=docker-buildx-plugin registryUrl=https://download.docker.com/linux/ubuntu?suite=noble&components=stable&binaryArch=amd64
ENV docker_buildx_plugin_version="0.39.0-1~*"
# renovate: datasource=deb depName=docker-compose-plugin registryUrl=https://download.docker.com/linux/ubuntu?suite=noble&components=stable&binaryArch=amd64
ENV docker_compose_plugin_version="5.7.2-1~*"
ENV calico_tigera_operator_version="v1.40.7"
ENV calico_chart_version="v3.31.4"
ENV ANSIBLE_ROLES_PATH=/opt/gluekube/ansible/roles
ENV ANSIBLE_LOG_PATH=/opt/gluekube/ansible/ansible.log
ENV ANSIBLE_HOST_KEY_CHECKING=False
# Ansible's defaults plus a keepalive (as in ansible/molecule/common/bastion-env.j2). Without it, a node that
# reboots or drops off the network mid-task can hang the run for hours.
ENV ANSIBLE_SSH_ARGS="-C -o ControlMaster=auto -o ControlPersist=60s -o ServerAliveInterval=30 -o ServerAliveCountMax=10"


# The pinned controller dependencies, copied before the rest of the tree so a change anywhere
# else in the repo does not invalidate the install layer.
COPY ansible/requirements.txt ansible/requirements.yml /tmp/gluekube-deps/

# Install system dependencies, install Python packages, and clean up in a single layer
RUN apt-get update && apt-get upgrade -y && \
    # Install build-essential for pip packages that need compilation
    apt-get install -y build-essential && \
    # ansible-core at the version in requirements.txt, NOT the batteries-included `ansible`
    # distribution this used to install unpinned. There are three machines that run these
    # playbooks -- this container, the CI runner, and the per-scenario bastion molecule builds --
    # and all three now install from the same two files. The old line pulled whatever collections
    # `ansible` happened to bundle, which meant the versions pinned in requirements.yml were the
    # one thing the container did not get.
    pip install --no-cache-dir -r /tmp/gluekube-deps/requirements.txt && \
    ansible-galaxy collection install -r /tmp/gluekube-deps/requirements.yml && \
    rm -rf /tmp/gluekube-deps && \
    apt-get install openssh-client -y && \
    # dnsutils supplies `dig`. master-node-rotation/update-dns-records.yaml shells out to it to
    # find the zone's authoritative nameservers and to confirm the ctrp record propagated before
    # the rotation drains and deletes the outgoing master -- and those tasks inherit
    # `delegate_to: localhost` from roles/master/tasks/rotate-master-nodes.yaml, so they run on
    # the Ansible controller, which in the hosted flow is THIS container and not the bastion.
    # (In a molecule run the controller IS a bastion, and molecule/common/bastion-prepare.yml
    # installs dnsutils there for exactly the same reason.)
    # Without dig the lookup returns nothing and the rotation deletes a master having verified
    # no propagation at all. CI never caught it because GitHub runners ship dig.
    apt-get install jq curl dnsutils gnupg -y

# Set working directory
WORKDIR /opt/gluekube

# Copy application files
COPY . /opt/gluekube

# Apt signing keys for the nodes, checked against pinned fingerprints (also in
# molecule/common/bastion-prepare.yml). APT_KEYS_CACHE_BUST makes each build refetch them.
# pkgs.k8s.io renews the one Kubernetes key per minor repo, some later than others, so a newer
# minor's copy is merged in: the latest self-signature sets the expiry. An expired key
# fails the build, and so does a key with signing subkeys (Docker, Helm) that have all expired.
# The pin is checked again on the exported keyring: import turns a secret-key block, which the first
# check does not see, into a trusted key.
ARG APT_KEYS_CACHE_BUST=
RUN mkdir -p /opt/gluekube/apt-keys && cd /opt/gluekube/apt-keys && \
    export GNUPGHOME="$(mktemp -d)" && \
    check_pin() { \
      fpr="$(gpg --show-keys --with-colons "$1" | awk -F: '/^pub/{p=1;next} /^fpr/&&p{print $10;p=0}')"; \
      [ "$fpr" = "$2" ] || { echo "apt key $1: got '$fpr', pinned $2" >&2; return 1; }; \
    } && \
    for k in \
      "kubernetes https://pkgs.k8s.io/core:/stable:/${kubernetes_version%.*}/deb/Release.key DE15B14486CD377B9E876E1A234654DA9A296436" \
      "kubernetes https://pkgs.k8s.io/core:/stable:/v1.38/deb/Release.key DE15B14486CD377B9E876E1A234654DA9A296436" \
      "docker https://download.docker.com/linux/ubuntu/gpg 9DC858229FC7DD38854AE2D88D81803C0EBFCD88" \
      "helm https://packages.buildkite.com/helm-linux/helm-debian/gpgkey DDF78C3E6EBB2D2CC223C95C62BA89D07698DBC6" \
    ; do \
      set -- $k && \
      { curl -fsSL --proto '=https' --retry 5 -o "$1.asc" "$2" || { echo "apt key $1: fetching $2 failed" >&2; exit 1; }; } && \
      check_pin "$1.asc" "$3" && \
      gpg --batch --import "$1.asc" && rm "$1.asc" && \
      gpg --batch --yes -o "$1.gpg" --export "$3" && \
      check_pin "$1.gpg" "$3" || exit 1; \
    done && \
    for f in *.gpg; do \
      gpg --show-keys --with-colons "$f" | awk -F: '/^pub/{p=$2} /^sub/&&$12~/s/{n++; if($2!~/[er]/)ok++} END{exit !(p!=""&&p!~/[er]/&&(!n||ok))}' || \
        { echo "apt key $f: expired, revoked or unreadable" >&2; exit 1; }; \
    done && \
    rm -rf "$GNUPGHOME"

# GlueKube release this image was built from, passed in by container_image.yaml as the git tag.
# Kept last so a new version does not invalidate the layers above.
ARG GLUEKUBE_VERSION=dev
ENV GLUEKUBE_VERSION=${GLUEKUBE_VERSION}

# Define default command
CMD ["bash"]
