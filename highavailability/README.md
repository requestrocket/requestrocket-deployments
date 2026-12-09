# RequestRocket data plane — high availability

One data plane container per server. Each server runs Traefik (so that host can still blue-green its own container), a MongoDB replica set member, and the data plane. Redis is shared, so a credential learned by one instance reaches the others immediately. Your load balancer sends callers to the hosts. RequestRocket does not ship that load balancer.

For a single server, use the [standalone layout](../standalone/README.md).

## Start here

Follow one guide from start to finish. Each one contains the full install for that runtime.

| Runtime | Guide |
|---|---|
| Docker | [docs/docker-deployment-guide.md](docs/docker-deployment-guide.md) |
| Podman | [docs/podman-deployment-guide.md](docs/podman-deployment-guide.md) |

## What is in this directory

| Path | Purpose |
|---|---|
| [host/](host/) | Copy onto every data plane server. Traefik, mongod, the data plane, and the blue-green scripts |
| [host/systemd/](host/systemd/README.md) | Hourly timer for that host's `update.sh`, and the host assumptions those units make |
| [bus/](bus/) | Redis, the replica-set arbiter, and the health poller, run once where every data plane can reach them |
| [replica-set/](replica-set/) | `init-replica-set.sh` for the first start, `add-member.sh` when a host is added |
| [docs/docker-deployment-guide.md](docs/docker-deployment-guide.md) | Installation and operations with Docker |
| [docs/podman-deployment-guide.md](docs/podman-deployment-guide.md) | Installation and operations with rootless Podman |
| [testing/](testing/) | An example Nginx config. Not started by the host or bus compose files |

`update.sh` on a host replaces that host's data plane image. It does not update the other hosts, Redis, or MongoDB.
