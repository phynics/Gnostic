FROM swift:6.4.0-noble

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential \
        pkg-config \
        libssl-dev \
        libcurl4-openssl-dev \
        curl \
        perl \
        libdigest-sha-perl \
        git \
        mosquitto \
        mosquitto-clients \
        ca-certificates \
        unzip \
    && rm -rf /var/lib/apt/lists/*

ARG NODE_VERSION=22.18.0

RUN node_arch=$(dpkg --print-architecture) \
    && case "$node_arch" in \
        amd64) node_arch=x64 ;; \
        arm64) node_arch=arm64 ;; \
        armhf) node_arch=armv7l ;; \
        *) echo "Unsupported Node.js architecture: $node_arch" >&2; exit 1 ;; \
    esac \
    && curl --fail --location --silent --show-error \
        "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${node_arch}.tar.gz" \
        | tar --extract --gzip --strip-components=1 --directory /usr/local \
    && ln -s /usr/local/bin/node /usr/bin/node \
    && node --version \
    && npm --version

# The pinned Zenoh C SDK and router. Standard Linux builds link the SDK
# (ADR 0022); the smoke tests start the router.
COPY nix/zenoh-artifacts.json Scripts/install-zenoh.sh /tmp/gnostic-zenoh/
RUN bash /tmp/gnostic-zenoh/install-zenoh.sh /tmp/gnostic-zenoh/zenoh-artifacts.json \
    && rm -rf /tmp/gnostic-zenoh

RUN if ! id -u vscode >/dev/null 2>&1; then useradd --create-home --shell /bin/bash vscode; fi \
    && mkdir -p /workspace/.swiftpm-cache \
    && chown -R vscode:vscode /workspace

# The broker uses a fixed fixture credential. The container runner uses the
# caller UID, so the broker must be able to read it without running as root.
RUN printf '%s\n' \
        'per_listener_settings true' \
        '' \
        'listener 1883 127.0.0.1' \
        'allow_anonymous true' \
        '' \
        'listener 1884 127.0.0.1' \
        'allow_anonymous false' \
        'password_file /etc/mosquitto/gnostic.passwd' \
        '' \
        'persistence false' \
        'pid_file /tmp/gnostic-mosquitto.pid' \
        'log_dest stderr' \
        > /etc/mosquitto/gnostic.conf \
    && mosquitto_passwd -b -c /etc/mosquitto/gnostic.passwd gnostic-test gnostic-secret \
    && chown mosquitto:mosquitto /etc/mosquitto/gnostic.passwd \
    && chmod 0644 /etc/mosquitto/gnostic.passwd

WORKDIR /workspace
