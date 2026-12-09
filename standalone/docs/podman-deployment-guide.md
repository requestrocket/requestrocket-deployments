# RequestRocket edge data plane with Podman

This guide installs the RequestRocket data plane on one server you operate, using rootless Podman. This directory contains the Compose files, Traefik configuration, and the update scripts. The data plane itself is a container image pulled from `ghcr.io/requestrocket/data-plane`. No application source is included.

These instructions were tested on Oracle Linux 9 (x86_64) with Podman 4.x and `podman-compose`. They apply to any RHEL 9 derivative (AlmaLinux, Rocky Linux) and Fedora with minor path differences. Every Podman command runs as a regular user. No `sudo` is needed for Podman itself.

Every connection to RequestRocket is outbound from your host. The control plane does not open a connection to the data plane, and it does not need to know the host's address.

### Outbound network access

The host needs outbound HTTPS (port 443) to the following:

| Destination | Purpose |
|---|---|
| `api.requestrocket.com` | Control plane -- configuration sync and telemetry forwarding |
| `ghcr.io` | Container registry -- image pulls and digest checks |
| `*.requestrocket.com` | MCP discovery endpoints (e.g. `mcp.requestrocket.com`) |
| Your upstream APIs | The third-party APIs your proxies call on behalf of callers |

If your network uses an allowlist, add all of the above. The data plane does not require any inbound connections from RequestRocket.

---

## 1. Prerequisites

Install the packages (this step does require `sudo`):

```bash
sudo dnf install -y podman podman-compose skopeo aardvark-dns jq util-linux openssl
```

`flock` and `timeout` are in `util-linux`. `aardvark-dns` provides DNS between containers on a user-defined network. Without it, the data plane cannot find MongoDB by hostname. The default `podman` network does not have DNS. Only a named network does.

`skopeo` is what `update.sh` uses to read the registry digest. Podman has no `docker buildx`.

The image is public. No registry login is required. If a previous login left stale credentials:

```bash
podman logout ghcr.io
```

Rootless containers stop when the user logs out unless linger is enabled:

```bash
loginctl enable-linger $(whoami)
loginctl show-user $(whoami) --property=Linger
```

The output should be `Linger=yes`.

Traefik discovers containers through a Docker-compatible socket. Enable the per-user socket:

```bash
systemctl --user enable --now podman.socket
ls -la /run/user/$(id -u)/podman/podman.sock
```

You also need an RSA key pair and a deployment created in the RequestRocket app. Both are in the next section.

| Resource | Minimum | Recommended |
|---|---|---|
| CPU | 2 cores | 4 cores |
| RAM | 2 GB | 4 GB |
| Disk | 10 GB | 20 GB+ (scales with request history) |
| Network | Outbound HTTPS to `ghcr.io` and the control plane | Same |

MongoDB uses about half of available RAM for its cache. At 2 GB total it is functional but slow under load. At 4 GB it has a usable cache alongside the data plane and Traefik. During a blue-green swap two data plane images exist on disk at once (roughly 500 MB each). The `mongo:7` image needs a CPU with AVX. If `podman logs mongo` shows it exiting on a VM without AVX, use `mongo:5` instead.

---

## 2. Generate a key pair and create a deployment

The data plane holds a private key that only it can read. The control plane holds the matching public key. Credential secrets synced to the data plane are encrypted with the public key so only the data plane can decrypt them.

The key must be RSA, at least 2048 bits:

```bash
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out private_key.pem
openssl rsa -in private_key.pem -pubout -out public_key.pem
chmod 600 private_key.pem
```

**The private key cannot be recovered.** RequestRocket stores only the public half. If the private key is lost:

- The data plane cannot decrypt credential secrets synced from the control plane. Proxies that inject credentials into upstream calls will stop working.
- A replacement deployment on new infrastructure cannot use the same key pair. You would need to create a new deployment, generate a new key pair, and reconfigure all proxies, credentials, and rules that referenced the old deployment.
- Request history and telemetry stored locally in MongoDB cannot be re-associated with the new deployment.

Store `private_key.pem` in a secure, backed-up location (a secrets manager, an encrypted vault, or offline media) in addition to the `secrets/` directory on the host. Treat it with the same care as a TLS private key or a database master password.

You will place a copy of `private_key.pem` in the `secrets/` directory in section 3. The `public_key.pem` file is submitted to RequestRocket in the next step and can be discarded after that.

Create the deployment in the RequestRocket app:

1. Log in to the RequestRocket app.
2. Navigate to **Deployments** under your client.
3. Click **Create Deployment**.
4. Give the deployment a name and paste the contents of `public_key.pem` into the public key field.
5. After creation, note the **deployment ID** and the **control plane API key** shown on the deployment page. You will need both for `config.json` and the `secrets/` directory.

---

## 3. Configure the deployment

From this directory:

```bash
cp config.example.json config.json
```

| Field | What to put |
|---|---|
| `controlPlaneBase` | Base URL RequestRocket gave you, such as `https://api.requestrocket.com` |
| `clientId` | Your RequestRocket client ID |
| `deploymentId` | The deployment ID from the RequestRocket app |
| `publicUrl` | The URL your callers use to reach this host, including port 8080 unless you kept port 80. The data plane reports it to the control plane |
| `pollIntervalMs` | How often to sync configuration, in milliseconds. Default `30000` |
| `mongodbUri` | MongoDB connection string. Default `mongodb://mongo:27017/dataplane` uses the bundled database |
| `port` | Port the data plane listens on inside the Podman network. Default `3000`. Callers do not use this port; Traefik does |
| `nodeEnv` | `production` |
| `imageTag` | Which published image to track. `latest` is production. `qas` and `dev` are the other channels. Default `latest` |

`imageTag` must match the control plane you set in `controlPlaneBase`. A deployment talking to the production API tracks `latest`. A deployment talking to QAS tracks `qas`. A deployment talking to dev tracks `dev`.

Create the secrets directory using the private key from section 2 and the API key shown on the deployment page:

```bash
mkdir -p secrets
cp /path/to/your/private_key.pem secrets/private_key.pem
echo -n "your-control-plane-api-key" > secrets/api_key
chmod 600 secrets/private_key.pem secrets/api_key
```

### Podman edits to the compose files

The shipped compose files are written for Docker. Edit the copies on this host.

Rootless Podman cannot bind to port 80. In `docker-compose.yml`, publish Traefik on 8080:

```yaml
ports:
  - "8080:80"
```

To keep port 80, lower the unprivileged port floor instead, and leave the published port at 80:

```bash
sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80
echo "net.ipv4.ip_unprivileged_port_start=80" | sudo tee /etc/sysctl.d/99-unprivileged-ports.conf
```

Mount the user socket and add the SELinux shared label. In `docker-compose.yml`, the Traefik volumes become:

```yaml
volumes:
  - /run/user/1000/podman/podman.sock:/var/run/docker.sock:ro,z
  - ./traefik/traefik.yml:/etc/traefik/traefik.yml:ro,z
```

Replace `1000` with the output of `id -u`. The data plane volume in `docker-compose.yml`, `docker-compose.blue.yml`, and `docker-compose.green.yml` becomes:

```yaml
volumes:
  - ./config.json:/app/config.json:ro,z
```

Use lowercase `z`. That label is shared, so the blue and green containers can both read `config.json` during a swap. Uppercase `Z` is private and blocks the second container.

Relabel the files before the first start. Secrets are mounted at `/run/secrets/` and do not always pick up the compose label:

```bash
chcon -t container_file_t config.json
chcon -t container_file_t secrets/private_key.pem secrets/api_key traefik/traefik.yml
```

The private key and API key are mounted as secrets (`/run/secrets/private_key` and `/run/secrets/api_key`). They are not copied into the image.

The `secrets/` directory is the simplest approach, but the private key file sits on the host filesystem in plain text. To read from a vault mount instead, set `PRIVATE_KEY_FILE` and `API_KEY_FILE` on the data plane service and remove the `secrets:` entries:

```yaml
environment:
  - PRIVATE_KEY_FILE=/mnt/vault/requestrocket/private_key.pem
  - API_KEY_FILE=/mnt/vault/requestrocket/api_key
```

A Podman secret or an OCI Vault secret that appears at `/run/secrets/private_key` and `/run/secrets/api_key` needs no environment variables. The names have to be `private_key` and `api_key`. The process reads each file once at startup. A new vault version is picked up the next time the data plane container starts. The key is never logged, never sent to the control plane, and never written to MongoDB.

### Script edits

`update.sh` and `deploy.sh` call Docker. In your copy of `update.sh`:

- Replace the `docker buildx` check with a check that `skopeo` is installed.
- Replace the `docker buildx imagetools inspect` and `docker manifest inspect` digest lookup with:

```bash
REMOTE_DIGEST="$(timeout 60 skopeo inspect --format '{{.Digest}}' "docker://${IMAGE}" 2>/dev/null || true)"
if [ -z "$REMOTE_DIGEST" ] || [ "$REMOTE_DIGEST" = "null" ]; then
  echo "ERROR: could not read a registry digest for ${IMAGE}"
  exit 1
fi
REMOTE_DIGESTS="$REMOTE_DIGEST"
```

- Replace the remaining `docker` commands with `podman` (`podman ps`, `podman inspect`, `podman image inspect`, `podman pull`).

In your copy of `deploy.sh`, replace `docker inspect` and `docker ps` with `podman`, and `docker compose` with `podman-compose`. Set `HEALTH_RETRIES=30`. Podman can take longer than Docker to move a container from `starting` to `healthy`.

---

## 4. Ports and TLS

By default, after the edit above, the host publishes port 8080 and Traefik routes it to the data plane. Callers authenticate with a bearer credential, so do not expose plain HTTP on an untrusted network.

### Option A: terminate TLS upstream (default)

Place a load balancer or reverse proxy in front of the host that terminates TLS and forwards to port 8080. Set `publicUrl` in `config.json` to the HTTPS URL callers actually use.

No further changes to Traefik are needed.

### Option B: terminate TLS on Traefik

If you want Traefik itself to serve HTTPS:

1. Add your certificate and key:

```bash
mkdir -p traefik/certs traefik/dynamic
cp /path/to/certificate.crt traefik/certs/server.crt
cp /path/to/private.key     traefik/certs/server.key
```

2. Create `traefik/dynamic/certificate.yml`:

```yaml
tls:
  certificates:
    - certFile: /etc/traefik/certs/server.crt
      keyFile: /etc/traefik/certs/server.key
```

3. Replace `traefik/traefik.yml` with a TLS-enabled config:

```yaml
entryPoints:
  web:
    address: ":80"
    http:
      redirections:
        entryPoint:
          to: websecure
          scheme: https
          permanent: true
  websecure:
    address: ":443"

providers:
  docker:
    exposedByDefault: false
    network: dataplane-net
  file:
    directory: /etc/traefik/dynamic
    watch: true

log:
  level: INFO

accessLog: {}
```

4. Publish the high ports and mount the extra directories. Rootless Podman cannot bind 80 or 443 unless you lowered the unprivileged port floor. A typical rootless mapping is host 8080 to Traefik 80, and host 8443 to Traefik 443:

```yaml
traefik:
  ports:
    - "8080:80"
    - "8443:443"
  volumes:
    - /run/user/1000/podman/podman.sock:/var/run/docker.sock:ro,z
    - ./traefik/traefik.yml:/etc/traefik/traefik.yml:ro,z
    - ./traefik/dynamic:/etc/traefik/dynamic:ro,z
    - ./traefik/certs:/etc/traefik/certs:ro,z
```

Replace `1000` with the output of `id -u`.

5. Update the Traefik labels in `docker-compose.blue.yml` and `docker-compose.green.yml` to use the `websecure` entrypoint:

```yaml
labels:
  - "traefik.http.routers.data-plane.entrypoints=websecure"
  - "traefik.http.routers.data-plane.tls=true"
```

6. Apply:

```bash
export IMAGE_TAG="$(jq -r '.imageTag // "latest"' config.json)"
podman-compose up -d traefik
```

Set `publicUrl` to the HTTPS URL callers use.

---

## 5. First start

```bash
podman network create dataplane-net
export IMAGE_TAG="$(jq -r '.imageTag // "latest"' config.json)"
podman-compose up -d
curl http://localhost:8080/health
```

Use port 80 in the curl command if you lowered the unprivileged port floor and left Traefik on 80.

A healthy process responds with JSON whose `status` field is `ok`. `podman ps` should show `traefik`, `mongo`, and `data-plane`.

`podman-compose up -d` starts those three containers. The first data plane container is the bootstrap slot. The next update moves traffic onto `data-plane-blue` or `data-plane-green` and removes the bootstrap container. Traefik and MongoDB stay running.

`IMAGE_TAG` has to be set for this first command, because Compose does not read `config.json` itself. If you omit it, Compose pulls `latest`. Later runs of `deploy.sh` and `update.sh` read `imageTag` from `config.json`.

`podman-compose` sometimes attaches containers to the default `podman` network, which has no DNS. Creating `dataplane-net` first avoids that. If the containers still land on the default network, run `podman-compose down`, create the network, and start again.

Podman can report the container as `starting` while it is already serving. If curl succeeds, the process is healthy. The status catches up after the probe cycle, which can take about 45 seconds.

---

## 6. Automatic updates

`update.sh` is the hourly check. It has to run as the user that owns the containers.

1. It takes a non-blocking lock so a second run exits immediately if the first is still going.
2. It asks the registry, through `skopeo`, for the digest of `ghcr.io/requestrocket/data-plane:<imageTag>`. That request does not download the image.
3. It compares that digest with the image the running container was started from.
4. When they match, it exits.
5. When they differ, it pulls the image (3 minute limit) and runs `./deploy.sh --no-pull`.

`deploy.sh` starts the idle slot beside the one that is serving, waits until the new container is healthy, then stops the old one. Traefik follows the healthy container. MongoDB is not restarted.

If the new container does not become healthy, `deploy.sh` removes it and leaves the previous container in place. There is no traffic cut-over on a failed health check.

The whole script is limited to 10 minutes. A stuck pull or a stuck deploy is killed, and the lock releases when the process exits. The next hour tries again.

| Step | Limit | If it expires |
|---|---|---|
| Registry digest check | up to 60 seconds | Exit. Current container keeps serving |
| Image download | 180 seconds | Exit. Current container keeps serving |
| New container health check | about 90 seconds | New container is removed. Previous container keeps serving |
| Whole script | 600 seconds | Process is killed and the lock releases |

### Enable it with systemd

Because the data plane runs rootless, the timer is a **user** unit. The shipped files and the host assumptions behind them are in [systemd/README.md](../systemd/README.md).

In `systemd/requestrocket-update.service`, change `After=` and `Requires=` from `docker.service` to `podman.socket`. Replace `/opt/requestrocket/standalone` if this package lives somewhere else. Then:

```bash
mkdir -p ~/.config/systemd/user
cp systemd/requestrocket-update.service ~/.config/systemd/user/
cp systemd/requestrocket-update.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now requestrocket-update.timer
systemctl --user list-timers requestrocket-update.timer
```

These units survive logout because linger is enabled.

### Enable it with cron

The job has to run as the same user and set `XDG_RUNTIME_DIR`:

```bash
0 * * * * XDG_RUNTIME_DIR=/run/user/$(id -u) cd /opt/requestrocket/standalone && timeout 600 ./update.sh >> /var/log/requestrocket-update.log 2>&1
```

---

## 7. Update immediately

You do not have to wait for the hour. From this directory:

```bash
chmod +x deploy.sh update.sh
./update.sh
```

`./update.sh` still checks the digest first. To pull and swap even without that check:

```bash
./deploy.sh
```

`deploy.sh` on its own pulls the tag from `config.json` unless you pass `--no-pull`.

---

## 8. What the timer updates, and what it does not

The timer replaces the data plane container image. That covers application code: proxy behaviour, authenticators, sync, and dependency updates inside the image.

It does not change files on the host. Pull this repository again and re-apply the Podman edits in section 3 when RequestRocket ships a change to any of:

- `docker-compose.yml`, `docker-compose.blue.yml`, or `docker-compose.green.yml`
- Traefik configuration
- new `config.json` fields
- `deploy.sh`, `update.sh`, or the systemd units

After the first blue-green swap, `podman-compose up -d` with no service name would also start the bootstrap `data-plane` service again. To recreate only Traefik and MongoDB:

```bash
export IMAGE_TAG="$(jq -r '.imageTag // "latest"' config.json)"
podman-compose up -d traefik mongo
```

---

## 9. More than one host

This directory runs one data plane on one host. Several hosts, a MongoDB replica set, and a Redis bus are a different install, under `highavailability/`, with its own Podman guide.

A single host can use a database you already run. Set `mongodbUri` and remove the `mongo` service from `docker-compose.yml`. Atlas, Amazon DocumentDB, and any other MongoDB-compatible endpoint works. Example:

```json
"mongodbUri": "mongodb+srv://user:pass@cluster.example.net/dataplane?retryWrites=true"
```

---

## 10. Troubleshooting

| What you see | What it means |
|---|---|
| `EACCES` on `/app/config.json` | SELinux is denying the bind mount. The volume needs `:z`, or run `chcon -t container_file_t config.json` |
| `ENOTFOUND` for `mongo` | The containers are not on `dataplane-net`, or `aardvark-dns` is missing. Create the network and start again |
| `statfs /run/docker.sock: no such file` | The user socket is not enabled, or the mount path is wrong. `systemctl --user enable --now podman.socket` |
| Traefik starts but does not route | Traefik cannot see containers via the socket. `systemctl --user status podman.socket` |
| `rootlessport cannot expose privileged port 80` | Publish `8080:80`, or lower `net.ipv4.ip_unprivileged_port_start` |
| Health check stays at `starting` | Podman counts several successful probes before it says healthy. `podman exec data-plane wget -qO- http://localhost:3000/health` |
| `update.sh` fails at the buildx check | The local copy still calls `docker buildx`. Use the `skopeo` lookup in section 3 |
| Containers stop after SSH logout | Linger is not enabled. `loginctl enable-linger $(whoami)` |
| Timer does not fire after logout | The timer was installed as a system unit. Move it to `~/.config/systemd/user/` and enable it with `systemctl --user` |
| `mongo` exits immediately | The CPU has no AVX. Use the `mongo:5` image |
| Two data plane containers are serving | The bootstrap container is still up. `podman-compose stop data-plane && podman-compose rm -f data-plane` |

`podman ps` shows which slot is running. After a successful update the name is `data-plane-blue` or `data-plane-green`.

The control plane record for the deployment shows the version the running image was built with (`deploymentReportedVersion`) after the new container syncs. That field confirms a roll-out. It does not start one.

---

## 11. Support

Contact RequestRocket support if the host cannot pull the image, the health check stays down, or a release note asks you to reinstall host files you do not have.
