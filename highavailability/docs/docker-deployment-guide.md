# High availability data plane

Each server in this layout is a complete data plane host. Traefik on that server is what makes blue-green updates local: the idle container starts, becomes healthy, and the previous container stops, without touching the other servers. MongoDB on that server is one member of replica set `rs0`. The data plane on that server is one instance, identified by `instanceNumber` and by its own deployment token.

Redis is the only shared RequestRocket service. It carries credential and grant changes between instances. Without it, those changes still arrive on the next sync. With it, they arrive immediately.

The load balancer in front of the hosts is yours. Nothing in `host/` or `bus/` starts one.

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

On every data plane host, and on the Redis host:

- Docker and Docker Compose v2 (Docker 23.0 or later)
- `docker buildx` (bundled since Docker 23.0; used by `update.sh` for digest comparison)
- `jq`, `flock`, and `timeout` (present on a typical systemd Linux host)
- An RSA key pair you generate (see below)
- A deployment created in the RequestRocket app (see below)

| Resource | Minimum per data plane host | Recommended |
|---|---|---|
| CPU | 2 cores | 4 cores |
| RAM | 2 GB | 4 GB |
| Disk | 10 GB | 20 GB+ (scales with request history) |

MongoDB uses about half of available RAM for its cache. At 2 GB total it is functional but slow under load. At 4 GB it has a usable cache alongside the data plane and Traefik. During a blue-green swap two data plane images exist on disk at once (roughly 500 MB each). Redis needs little CPU and a few hundred MB of RAM.

---

## 2. Layout

| Piece | Where it runs | What it is |
|---|---|---|
| Traefik, mongod, data plane | Every data plane server, from `host/` | One instance. Port 80 is what your load balancer calls. Port 27017 is for the replica set |
| Redis, arbiter, poller | One private host, from `bus/` | Message bus on port 6379, a replica-set arbiter on port 27019, and a poller that checks both in to RequestRocket |
| Load balancer | Your infrastructure | Round-robin (or equivalent) to each host's port 80 |
| Control plane | RequestRocket | One deployment record, one token per instance, one bus token |

Do not run two copies of `host/` on the same Docker engine. The containers are named `traefik`, `mongo`, and `data-plane`.

Hostnames you choose for the replica set (`host-1.internal`, `host-2.internal` in the examples) must resolve from every data plane container, not only from your workstation. The MongoDB driver follows those names after the replica set is initialised. The Redis hostname must resolve the same way.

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
| `publicUrl` | The address of this host, the one your load balancer forwards to |
| `pollIntervalMs` | How often to sync configuration, in milliseconds. Default `30000` |
| `mongodbUri` | The same replica set URI on every host. Use the hostnames from section 2 |
| `port` | Port the data plane listens on inside the Docker network. Default `3000`. Callers do not use this port; Traefik does |
| `nodeEnv` | `production` |
| `imageTag` | `latest` for production. `qas` and `dev` are the other channels |

`imageTag` must match `controlPlaneBase`. A deployment talking to the production API tracks `latest`. A deployment talking to QAS tracks `qas`. A deployment talking to dev tracks `dev`.

Example URI:

```json
"mongodbUri": "mongodb://host-1.internal:27017,host-2.internal:27017/dataplane?replicaSet=rs0"
```

The private key and API key are mounted as Docker secrets (`/run/secrets/private_key` and `/run/secrets/api_key`). They are not copied into the image and they are not visible in `docker inspect`.

The `secrets/` directory is the simplest approach, but the private key file sits on the host filesystem in plain text. Two alternatives:

**Point at an external path.** Set `PRIVATE_KEY_FILE` and `API_KEY_FILE` on the data plane service to a path on an encrypted volume or a mount your secret store provides:

```yaml
environment:
  - PRIVATE_KEY_FILE=/mnt/vault/requestrocket/private_key.pem
  - API_KEY_FILE=/mnt/vault/requestrocket/api_key
```

Remove the `secrets:` entries from the compose file when you do this. The data plane reads the file once at startup.

**Use a Docker secrets backend.** Docker Swarm mode and some orchestrators support external secret providers. The secret appears at `/run/secrets/private_key` and `/run/secrets/api_key` without a plaintext file you manage yourself.

In all cases the private key is read into memory once at startup. It is never logged, never sent to the control plane, and never written to MongoDB. A new value in the vault is picked up the next time that host's data plane container starts.

Open TCP 27017 between the data plane hosts only. Open TCP 80 on each host to the load balancer.

---

## 5. Start the hosts

Traefik and MongoDB must be running on every host before the replica set is initialised, and the replica set must be ready before the data plane containers start.

### Step 1 — Start Traefik and MongoDB on each host

On each host, from `host/`:

```bash
docker compose up -d traefik mongo
```

### Step 2 — Initialise the replica set

On the first host, from `replica-set/`, pass every member. Use the same hostnames as `mongodbUri`:

```bash
chmod +x init-replica-set.sh add-member.sh
./init-replica-set.sh host-1.internal:27017 host-2.internal:27017
```

### Step 3 — Start the data plane on each host

```bash
export IMAGE_TAG="$(jq -r '.imageTag // "latest"' config.json)"
docker compose up -d
curl http://localhost/health
```

A healthy process responds with JSON whose `status` field is `ok`. A host where MongoDB is disconnected returns HTTP 503 with `"status": "degraded"`. The first container is the bootstrap slot. The next update on that host moves it to `data-plane-blue` or `data-plane-green`. Traefik and MongoDB on that host stay up.

`IMAGE_TAG` has to be set for this first Compose command, because Compose does not read `config.json` itself. Later runs of `deploy.sh` and `update.sh` read `imageTag` from `config.json`.

### Step 4 — Deploy the bus

Copy `bus/` onto one private host that every data plane can reach. That host needs outbound HTTPS to the control plane. Keep port 6379 on the private network. The arbiter is published on 27019.

1. Fill in the env file and the bus token before Compose starts. The poller and `register-bus.sh` both read these files. The token is mounted into the poller as a Docker secret at `/run/secrets/api_key`. It is not an environment variable.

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

2. Put that Redis hostname in DNS that the data plane containers use, then set the same name as `REDIS_URL`. A name that only resolves on the bus host is not enough. Section 2 already requires this for the replica set hostnames. The Redis hostname works the same way.

3. Start Redis, the arbiter, and the poller:

```bash
docker compose up -d
```

The poller retries until `bus.env` and the secret are present. Compose itself requires both files to exist before this command.

4. Add the arbiter to replica set `rs0`. Compose starts the process. It does not join the set. On the current primary, from `replica-set/`:

```bash
chmod +x add-arbiter.sh
./add-arbiter.sh bus-host.internal:27019
```

Use the hostname the data plane containers already use for that host, and port 27019.

### Step 5 — Register the bus

Still on the Redis host, from `bus/`:

```bash
chmod +x register-bus.sh
./register-bus.sh
```

That records the Redis URL. Run it again only when the Redis address changes. The poller keeps checking in after that.

Each data plane receives the URL on its next sync and connects. In the app, the Message Bus chip counts how many hosts are connected. A second chip shows the poller: Healthy, Unhealthy with the reason, or Not reporting when the poller has stopped checking in. The bus token is read from `bus/secrets/api_key`. It is not a data plane container secret.

---

## 6. Load balancer

Point your load balancer at port 80 on every data plane host. Health-check `GET /health`. A healthy host returns HTTP 200. A host where MongoDB is disconnected returns HTTP 503 with `"status": "degraded"`. When the data plane container is stopped, Traefik's fallback also returns 503. Configure the load balancer to retry on the next host when it receives a 502 or 503.

Callers use the load balancer. Set the **deployment URL** in the RequestRocket app to the HTTPS URL callers use. `publicUrl` on each host stays the address of that host.

A minimal Nginx upstream, for a load balancer you run yourself:

```nginx
upstream data_plane {
    server host-1.internal.example.com:80 max_fails=2 fail_timeout=10s;
    server host-2.internal.example.com:80 max_fails=2 fail_timeout=10s;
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

Terminate TLS on this load balancer before callers use it. The same upstream is in `testing/nginx.conf.example`. Nothing in `host/` or `bus/` starts it.

---

## 7. Updates

Updates are per host. Each host checks the registry on its own hour and blue-greens only its own data plane.

`update.sh` asks the registry for the manifest digest of `ghcr.io/requestrocket/data-plane:<imageTag>`. When the running container already has that digest, it exits. When it does not, it pulls the image and runs `deploy.sh`, which starts the idle slot, waits until it is healthy, then stops the old slot. Traefik follows the healthy container. MongoDB and Redis are not restarted. A failed health check removes the new container and leaves the previous one in place.

The script is limited to 10 minutes. A stuck pull or a stuck deploy is killed, and the next hour tries again.

| Step | Limit | If it expires |
|---|---|---|
| Registry digest check | up to 120 seconds | Exit. Current container keeps serving |
| Image download | 180 seconds | Exit. Current container keeps serving |
| New container health check | about 60 seconds | New container is removed. Previous container keeps serving |
| Whole script | 600 seconds | Process is killed and the lock releases |

The unit contract, including what each host has to match, is in [host/systemd/README.md](../host/systemd/README.md). Edit `host/systemd/requestrocket-update.service` if this host's directory is not `/opt/requestrocket/highavailability/host`. Then, on each data plane host, from `host/`:

```bash
sudo cp systemd/requestrocket-update.service /etc/systemd/system/
sudo cp systemd/requestrocket-update.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now requestrocket-update.timer
systemctl list-timers requestrocket-update.timer
```

To update one host immediately, from that host's `host/` directory:

```bash
chmod +x deploy.sh update.sh
./update.sh
```

`./deploy.sh` pulls and swaps without the digest check. A new data plane image does not require a replica set change.

---

## 8. What the timer updates, and what it does not

The timer replaces the data plane container image on that host. It does not change files on the host, Redis, or MongoDB. Pull this repository again and apply the new files when RequestRocket ships a change to any of:

- `docker-compose.yml`, `docker-compose.blue.yml`, or `docker-compose.green.yml`
- Traefik configuration
- new `config.json` fields
- `deploy.sh`, `update.sh`, or the systemd units

After the first blue-green swap, `docker compose up -d` with no service name would also start the bootstrap `data-plane` service again. To recreate only Traefik and MongoDB on a host:

```bash
export IMAGE_TAG="$(jq -r '.imageTag // "latest"' config.json)"
docker compose up -d traefik mongo
```

---

## 9. Add a host

1. Raise **Max instances** in the app and create a token for the new instance number.
2. Copy `host/` onto the new server. Set `instanceNumber`, `publicUrl`, and `secrets/api_key`. Use the same private key. Leave `mongodbUri` as the current member list until the new mongod has joined.
3. Start Traefik and MongoDB on the new host: `docker compose up -d traefik mongo`.
4. On the current primary, from `replica-set/`: `./add-member.sh host-3.internal:27017`.
5. Add the new hostname to `mongodbUri` on every host, including the new one. Restart the data plane on the hosts that were already serving, then start it on the new host.
6. Add the new host's port 80 to your load balancer.
7. Install the update timer on the new host, as in section 7.

The existing hosts keep serving through steps 1 to 5. The bus URL is already registered. The new instance picks it up on its first sync.

---

## 10. Troubleshooting

| What you see | What it means |
|---|---|
| Health check never returns | `docker logs data-plane`, or `data-plane-blue` / `data-plane-green` after the first update |
| Data plane exits before the replica set exists | Expected. `mongod --replSet` does not serve until `init-replica-set.sh` finishes. Start the data plane again after that |
| `init-replica-set.sh` says the set is already initialised | The volume was already initiated. Check `docker exec mongo mongosh --eval 'rs.status()'` |
| `add-member.sh` refuses to run | Run it on the primary, not a secondary |
| Data plane cannot reach MongoDB | The replica set hostnames do not resolve inside the container, or TCP 27017 is not open between the hosts. `docker logs mongo` |
| Only one instance appears in the app | The hosts are using the same token, or the second host has not completed a sync |
| Bus stays "not connected" | `REDIS_URL` does not resolve inside the data plane container, port 6379 is closed, or `register-bus.sh` has not been run since the address changed |
| Arbiter is running but the replica set still has two members | Compose started the process and `add-arbiter.sh` has not been run on the primary |
| Bus host chip says Unhealthy | The poller checked in. The reason names Redis, the arbiter, or both |
| Bus host chip says Not reporting | The poller or its host stopped checking in. Redis may still be up |
| Update log says the manifest could not be read | Check outbound access to `ghcr.io` |
| One host is down | The load balancer should skip it. The replica set still has the other member. Restore the host. Do not run `init-replica-set.sh` again |
| Two data plane containers are serving on one host | The bootstrap container is still up. `docker compose stop data-plane && docker compose rm -f data-plane` |

`docker compose ps` on a host shows which slot is running. After a successful update the name is `data-plane-blue` or `data-plane-green`.

---

## 11. Support

Contact RequestRocket support if a host cannot pull the image, the health check stays down, or a release note asks you to reinstall host files you do not have.
