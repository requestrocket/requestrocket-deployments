# High availability data plane with Podman

Each server in this layout is a complete data plane host. Traefik on that server is what makes blue-green updates local: the idle container starts, becomes healthy, and the previous container stops, without touching the other servers. MongoDB on that server is one member of replica set `rs0`. The data plane on that server is one instance, identified by `instanceNumber` and by its own deployment token.

Redis is the only shared RequestRocket service. It carries credential and grant changes between instances. Without it, those changes still arrive on the next sync. With it, they arrive immediately.

The load balancer in front of the hosts is yours. Nothing in `host/` or `bus/` starts one.

These instructions were tested on Oracle Linux 9 (x86_64) with Podman 4.x and `podman-compose`. They apply to any RHEL 9 derivative (AlmaLinux, Rocky Linux) and Fedora with minor path differences. They assume **rootless Podman**: every command runs as a regular user, one user per host. Do not run two copies of `host/` on one Podman engine.

Every connection to RequestRocket is outbound from your hosts. The control plane does not open a connection to the data plane.

### Outbound network access

Each data plane host needs outbound HTTPS (port 443) to:

| Destination | Purpose |
|---|---|
| `api.requestrocket.com` | Control plane -- configuration sync and telemetry forwarding |
| `ghcr.io` | Container registry -- image pulls and digest checks |
| `*.requestrocket.com` | MCP discovery endpoints (e.g. `mcp.requestrocket.com`) |
| Your upstream APIs | The third-party APIs your proxies call on behalf of callers |

The Redis host needs outbound HTTPS to `api.requestrocket.com` so it can register the bus URL. Data plane hosts also need to reach each other on TCP 27017, and every data plane container needs to reach Redis on TCP 6379. Those are private-network ports. Do not publish them to the internet.

---

## 1. Prerequisites

On every data plane host, and on the Redis host, install the packages (this step does require `sudo`):

```bash
sudo dnf install -y podman podman-compose skopeo aardvark-dns jq util-linux openssl
```

`flock` and `timeout` are in `util-linux`. `aardvark-dns` provides DNS between containers on a user-defined network on that host. Without it, the data plane on a host cannot find MongoDB or Traefik by hostname. It does not provide names across hosts. Those names are in section 2.

`skopeo` is what `update.sh` uses to read the registry digest. Podman has no `docker buildx`.

The `ghcr.io/requestrocket/data-plane` image is public. No registry login is required. If a previous login left stale credentials:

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

| Resource | Minimum per data plane host | Recommended |
|---|---|---|
| CPU | 2 cores | 4 cores |
| RAM | 2 GB | 4 GB |
| Disk | 10 GB | 20 GB+ (scales with request history) |

MongoDB uses about half of available RAM for its cache. At 2 GB total it is functional but slow under load. At 4 GB it has a usable cache alongside the data plane and Traefik. During a blue-green swap two data plane images exist on disk at once (roughly 500 MB each). Redis needs little CPU and a few hundred MB of RAM. The `mongo:7` image needs a CPU with AVX. If `podman logs mongo` shows it exiting on a VM without AVX, use `mongo:5` instead.

---

## 2. Layout

| Piece | Where it runs | What it is |
|---|---|---|
| Traefik, mongod, data plane | Every data plane server, from `host/` | One instance. Port 8080 is what your load balancer calls. Port 27017 is for the replica set |
| Redis, arbiter, poller | One private host, from `bus/` | Message bus on port 6379, a replica-set arbiter on port 27019, and a poller that checks both in to RequestRocket |
| Load balancer | Your infrastructure | Round-robin (or equivalent) to each host's port 8080 |
| Control plane | RequestRocket | One deployment record, one token per instance, one bus token |

Rootless Podman cannot bind to port 80. Traefik is published on 8080. MongoDB stays on 27017 and Redis on 6379. Both are already above 1024. To keep Traefik on port 80, lower the unprivileged port floor once per host and use 80 everywhere this guide says 8080:

```bash
sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80
echo "net.ipv4.ip_unprivileged_port_start=80" | sudo tee /etc/sysctl.d/99-unprivileged-ports.conf
```

`aardvark-dns` only answers names of containers on the same host. It does not make `host-2.internal` or a Redis hostname visible to another server. Before you initialise the replica set, put these names in DNS that every data plane container uses:

| Name | Resolves to |
|---|---|
| Each data plane host | That server's address, ports 27017 and 8080 |
| The Redis host | That server's address, port 6379 |

The MongoDB driver follows the replica set hostnames after the set is initialised. A Podman network alias on one machine is not enough.

---

## 3. One deployment, one key pair, several tokens

The data plane holds a private key that only it can read. The control plane holds the matching public key. Credential secrets synced to the data plane are encrypted with the public key so only the data plane can decrypt them.

Generate one key pair. Copy that same `private_key.pem` onto every data plane host. Do not generate a new key per host.

```bash
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out private_key.pem
openssl rsa -in private_key.pem -pubout -out public_key.pem
chmod 600 private_key.pem
```

The key must be RSA, at least 2048 bits. **The private key cannot be recovered.** RequestRocket stores only the public half. If the private key is lost, the data plane cannot decrypt credential secrets, and a replacement deployment needs a new key pair. Store `private_key.pem` in a secure, backed-up location (a secrets manager, an encrypted vault, or offline media) as well as on each host.

Create the deployment in the RequestRocket app:

1. Log in to the RequestRocket app.
2. Navigate to **Deployments** under your client.
3. Click **Create Deployment**.
4. Give the deployment a name and paste the contents of `public_key.pem` into the public key field.
5. Set **Max instances** to the number of data plane servers. The bus token does not count toward this.
6. Note the **deployment ID** and your **client ID**.

Then create the API keys on that deployment:

1. One API key per instance. Instance 0 for the first host, instance 1 for the second, and so on.
2. One API key whose instance is **Message bus**.

A host authenticates as the instance number stored on its token. Two hosts that share a token are both reported as that one instance. `public_key.pem` can be discarded after the deployment is created.

---

## 4. Configure each host

On each data plane server, from `host/`:

```bash
cp config.example.json config.json
mkdir -p secrets
cp /path/to/your/private_key.pem secrets/private_key.pem
echo -n "the-token-for-this-instance" > secrets/api_key
chmod 600 secrets/private_key.pem secrets/api_key
```

| Field | What to put |
|---|---|
| `controlPlaneBase` | Base URL RequestRocket gave you, such as `https://api.requestrocket.com` |
| `clientId` | Your RequestRocket client ID |
| `deploymentId` | The deployment ID from the RequestRocket app |
| `instanceNumber` | `0` on the first host, `1` on the second, matching that host's token |
| `publicUrl` | The address of this host, including `:8080`, the one your load balancer forwards to |
| `pollIntervalMs` | How often to sync configuration, in milliseconds. Default `30000` |
| `mongodbUri` | The same replica set URI on every host. Use the hostnames from section 2 |
| `port` | Port the data plane listens on inside the Podman network. Default `3000`. Callers do not use this port; Traefik does |
| `nodeEnv` | `production` |
| `imageTag` | `latest` for production. `qas` and `dev` are the other channels |

`imageTag` must match `controlPlaneBase`. A deployment talking to the production API tracks `latest`. A deployment talking to QAS tracks `qas`. A deployment talking to dev tracks `dev`.

Example URI:

```json
"mongodbUri": "mongodb://host-1.internal:27017,host-2.internal:27017/dataplane?replicaSet=rs0"
```

Publish Traefik on 8080 by writing `host/.env`:

```bash
TRAEFIK_PORT=8080
```

`podman-compose` reads that file. MongoDB stays on 27017.

The shipped compose files mount the Docker socket and omit the SELinux label Podman needs. Edit the copies on the host.

In `docker-compose.yml`, the Traefik volumes become:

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

A Podman secret or an OCI Vault secret that appears at `/run/secrets/private_key` and `/run/secrets/api_key` needs no environment variables. The names have to be `private_key` and `api_key`. The process reads each file once at startup. A new vault version is picked up the next time that host's data plane container starts. The key is never logged, never sent to the control plane, and never written to MongoDB.

Open TCP 27017 between the data plane hosts only. Open TCP 8080 on each host to the load balancer. Rootless Podman does not open host firewall ports for you.

The replica set scripts call `docker`. In your copies of `replica-set/init-replica-set.sh` and `replica-set/add-member.sh`, replace every `docker` command with `podman`.

`update.sh` and `deploy.sh` also call Docker. In your copy of `update.sh`:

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

In `systemd/requestrocket-update.service`, change `After=` and `Requires=` from `docker.service` to `podman.socket`. The shipped paths already point at `/opt/requestrocket/highavailability/host`. Change them if this host uses a different directory.

---

## 5. Start the hosts

Traefik and MongoDB must be running on every host before the replica set is initialised, and the replica set must be ready before the data plane containers start.

### Step 1 — Start Traefik and MongoDB on each host

On each host, from `host/`:

```bash
podman network create dataplane-net
podman-compose up -d traefik mongo
```

`podman-compose` sometimes attaches containers to the default `podman` network, which has no DNS. Creating `dataplane-net` first avoids that. If the containers still land on the default network, run `podman-compose down`, create the network, and start again.

### Step 2 — Initialise the replica set

On the first host, from `replica-set/`, after the `docker` to `podman` edit. Pass every member, using the same hostnames as `mongodbUri`:

```bash
chmod +x init-replica-set.sh add-member.sh
./init-replica-set.sh host-1.internal:27017 host-2.internal:27017
```

### Step 3 — Start the data plane on each host

```bash
export IMAGE_TAG="$(jq -r '.imageTag // "latest"' config.json)"
podman-compose up -d
curl http://localhost:8080/health
```

A healthy process responds with JSON whose `status` field is `ok`. A host where MongoDB is disconnected returns HTTP 503 with `"status": "degraded"`. The first container is the bootstrap slot. The next update on that host moves it to `data-plane-blue` or `data-plane-green`. Traefik and MongoDB on that host stay up.

`IMAGE_TAG` has to be set for this first command, because Compose does not read `config.json` itself. Later runs of `deploy.sh` and `update.sh` read `imageTag` from `config.json`.

Podman can report the container as `starting` while it is already serving. If curl succeeds, the process is healthy. The status catches up after the probe cycle, which can take about 45 seconds.

### Step 4 — Deploy the bus

Copy `bus/` onto one private host that every data plane can reach. That host needs outbound HTTPS to the control plane. Keep port 6379 on the private network. The arbiter is published on 27019.

1. Fill in the env file and the bus token before Compose starts. The poller and `register-bus.sh` both read these files. The token is mounted into the poller at `/run/secrets/api_key`. It is not an environment variable.

```bash
cd bus
cp bus.env.example bus.env
mkdir -p secrets
echo -n "the-bus-token" > secrets/api_key
chmod 600 secrets/api_key bus.env
```

`bus.env` needs:

| Variable | What to put |
|---|---|
| `CONTROL_PLANE` | Same base URL as `controlPlaneBase`, such as `https://api.requestrocket.com` |
| `CLIENT_ID` | Your RequestRocket client ID |
| `DEPLOYMENT_ID` | The deployment ID |
| `REDIS_URL` | A Redis URL the data plane containers can resolve, such as `redis://redis.internal.example.com:6379` |

2. Put that Redis hostname in DNS that the data plane containers use, then set the same name as `REDIS_URL`. A name that only resolves on the bus host is not enough. `aardvark-dns` does not supply it. Section 2 already requires real DNS for the replica set hostnames. The Redis hostname works the same way.

3. Start Redis, the arbiter, and the poller:

```bash
podman-compose up -d
```

The poller retries until `bus.env` and the secret are present. Compose itself requires both files to exist before this command.

4. Add the arbiter to replica set `rs0`. Compose starts the process. It does not join the set. `add-arbiter.sh` calls `docker`, the same way the other replica set scripts do. In your copy, replace `docker` with `podman`, then run it on the current primary from `replica-set/`:

```bash
chmod +x add-arbiter.sh
./add-arbiter.sh bus-host.internal:27019
```

Use the hostname the data plane containers already use for that host, and port 27019.

### Step 5 — Register the bus

Still on the Redis host, from `bus/`. This script uses curl. It does not call Podman or Docker.

```bash
chmod +x register-bus.sh
./register-bus.sh
```

That records the Redis URL. Run it again only when the Redis address changes. The poller keeps checking in after that.

Each data plane receives the URL on its next sync and connects. In the app, the Message Bus chip counts how many hosts are connected. A second chip shows the poller: Healthy, Unhealthy with the reason, or Not reporting when the poller has stopped checking in. The bus token is read from `bus/secrets/api_key`. A container secret on the data plane does not cover it.

---

## 6. Load balancer

Point your load balancer at port 8080 on every data plane host. Health-check `GET /health`. A healthy host returns HTTP 200. A host where MongoDB is disconnected returns HTTP 503 with `"status": "degraded"`. When the data plane container is stopped, Traefik's fallback also returns 503. Configure the load balancer to retry on the next host when it receives a 502 or 503.

Callers use the load balancer. Set the **deployment URL** in the RequestRocket app to the HTTPS URL callers use. `publicUrl` on each host stays the address of that host, including port 8080.

A minimal Nginx upstream, for a load balancer you run yourself:

```nginx
upstream data_plane {
    server host-1.internal.example.com:8080 max_fails=2 fail_timeout=10s;
    server host-2.internal.example.com:8080 max_fails=2 fail_timeout=10s;
}

server {
    listen 80;

    proxy_connect_timeout 5s;
    proxy_read_timeout 10s;
    proxy_next_upstream error timeout http_502 http_503;
    proxy_next_upstream_tries 2;

    location / {
        proxy_pass http://data_plane;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }
}
```

Terminate TLS on this load balancer before callers use it. Nothing in `host/` or `bus/` starts it.

---

## 7. Updates

Updates are per host. Each host checks the registry on its own hour and blue-greens only its own data plane. The timer has to be a **user** unit so it runs as the user that owns the containers. The shipped files and the host assumptions behind them are in [host/systemd/README.md](../host/systemd/README.md).

`update.sh` asks the registry, through `skopeo`, for the digest of `ghcr.io/requestrocket/data-plane:<imageTag>`. When the running container already has that digest, it exits. When it does not, it pulls the image and runs `deploy.sh`, which starts the idle slot, waits until it is healthy, then stops the old slot. Traefik follows the healthy container. MongoDB and Redis are not restarted. A failed health check removes the new container and leaves the previous one in place.

The script is limited to 10 minutes. A stuck pull or a stuck deploy is killed, and the next hour tries again.

| Step | Limit | If it expires |
|---|---|---|
| Registry digest check | up to 60 seconds | Exit. Current container keeps serving |
| Image download | 180 seconds | Exit. Current container keeps serving |
| New container health check | about 90 seconds | New container is removed. Previous container keeps serving |
| Whole script | 600 seconds | Process is killed and the lock releases |

On each data plane host, after the service unit uses `podman.socket`:

```bash
mkdir -p ~/.config/systemd/user
cp systemd/requestrocket-update.service ~/.config/systemd/user/
cp systemd/requestrocket-update.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now requestrocket-update.timer
systemctl --user list-timers requestrocket-update.timer
```

These units survive logout because linger is enabled. To update one host immediately, from that host's `host/` directory:

```bash
chmod +x deploy.sh update.sh
./update.sh
```

`./deploy.sh` pulls and swaps without the digest check. A new data plane image does not require a replica set change.

A cron job, if you use one instead of the timer, has to run as the same user and set `XDG_RUNTIME_DIR`:

```bash
0 * * * * XDG_RUNTIME_DIR=/run/user/$(id -u) cd /opt/requestrocket/highavailability/host && timeout 600 ./update.sh >> /var/log/requestrocket-update.log 2>&1
```

---

## 8. What the timer updates, and what it does not

The timer replaces the data plane container image on that host. It does not change files on the host, Redis, or MongoDB. Pull this repository again and re-apply the Podman edits in section 4 when RequestRocket ships a change to any of:

- `docker-compose.yml`, `docker-compose.blue.yml`, or `docker-compose.green.yml`
- Traefik configuration
- new `config.json` fields
- `deploy.sh`, `update.sh`, the replica set scripts, or the systemd units

After the first blue-green swap, `podman-compose up -d` with no service name would also start the bootstrap `data-plane` service again. To recreate only Traefik and MongoDB on a host:

```bash
export IMAGE_TAG="$(jq -r '.imageTag // "latest"' config.json)"
podman-compose up -d traefik mongo
```

---

## 9. Add a host

1. Raise **Max instances** in the app and create a token for the new instance number.
2. Copy `host/` onto the new server. Set `instanceNumber`, `publicUrl` (including port 8080), and `secrets/api_key`. Use the same private key. Leave `mongodbUri` as the current member list until the new mongod has joined.
3. Apply section 4 on the new host: `.env`, socket mount, `:z` labels, `chcon`, and the script edits.
4. `podman network create dataplane-net`, then `podman-compose up -d traefik mongo`.
5. On the current primary, from `replica-set/`: `./add-member.sh host-3.internal:27017`.
6. Add the new hostname to `mongodbUri` on every host, including the new one. Restart the data plane on the hosts that were already serving with `podman-compose`, then start it on the new host.
7. Add the new host's port 8080 to your load balancer.
8. Install the user timer on the new host, as in section 7.

The existing hosts keep serving through steps 1 to 6. The bus URL is already registered. The new instance picks it up on its first sync. Add the new hostname to DNS before step 5.

---

## 10. Troubleshooting

| What you see | What it means |
|---|---|
| `EACCES` on `/app/config.json` or the Traefik config | SELinux is denying the bind mount. The volume needs `:z`, or run `chcon -t container_file_t` on the file |
| `ENOTFOUND` for `mongo` on the same host | The containers are on the default network, or `aardvark-dns` is missing. Create `dataplane-net` and start again |
| `ENOTFOUND` for another host, or replica set members never become healthy | That hostname is not in DNS the container uses. Container DNS on one host does not supply it |
| Data plane cannot reach its own replica set member | The member hostname points at a container address, or port 27017 is not published on the host address |
| Data plane exits before the replica set exists | Expected. `mongod --replSet` does not serve until `init-replica-set.sh` finishes. Start the data plane again after that |
| `init-replica-set.sh` says the set is already initialised | The volume was already initiated. Check `podman exec mongo mongosh --eval 'rs.status()'` |
| `docker: command not found` from a replica set script | The local copy still calls Docker. Replace `docker` with `podman` |
| `add-member.sh` refuses to run | Run it on the primary, not a secondary |
| `statfs /run/docker.sock: no such file` | The user socket is not enabled, or the mount path is wrong. `systemctl --user enable --now podman.socket` |
| `rootlessport cannot expose privileged port 80` | Publish 8080, or lower `net.ipv4.ip_unprivileged_port_start` |
| Health check stays at `starting` | Podman counts several successful probes before it says healthy. `podman exec data-plane wget -qO- http://localhost:3000/health` |
| Load balancer marks every host down | It is still checking port 80. Check port 8080 and `GET /health` |
| Only one instance appears in the app | The hosts are using the same token, or the second host has not completed a sync |
| Bus stays "not connected" | `REDIS_URL` does not resolve from the data plane containers, port 6379 is closed, or `register-bus.sh` has not been run since the address changed |
| Arbiter is running but the replica set still has two members | Compose started the process and `add-arbiter.sh` has not been run on the primary |
| Bus host chip says Unhealthy | The poller checked in. The reason names Redis, the arbiter, or both |
| Bus host chip says Not reporting | The poller or its host stopped checking in. Redis may still be up |
| `update.sh` fails at the buildx check | The local copy still calls `docker buildx`. Use the `skopeo` lookup in section 4 |
| Containers stop after SSH logout | Linger is not enabled. `loginctl enable-linger $(whoami)` |
| Timer does not fire after logout | The timer was installed as a system unit. Move it to `~/.config/systemd/user/` and enable it with `systemctl --user` |
| One host is down | The load balancer should skip it. The replica set still has the other member. Restore the host. Do not run `init-replica-set.sh` again |
| `mongo` exits immediately | The CPU has no AVX. Use the `mongo:5` image |

`podman ps` on a host shows which slot is running. After a successful update the name is `data-plane-blue` or `data-plane-green`.

---

## 11. Support

Contact RequestRocket support if a host cannot pull the image, the health check stays down, or a release note asks you to reinstall host files you do not have.
