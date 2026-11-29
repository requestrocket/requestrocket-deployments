# RequestRocket data plane

This repository is the install kit for a self-hosted RequestRocket data plane. The container image is not in this repository. Docker Compose pulls `ghcr.io/requestrocket/data-plane` from the RequestRocket registry.

Pick one layout. Both use the same image, the same private key, and the same blue-green update on each host.

| Layout | When to use it | Start here |
|---|---|---|
| [Standalone](standalone/README.md) | One server. Traefik, MongoDB, and the data plane run together. | [Docker](standalone/docs/docker-deployment-guide.md) or [Podman](standalone/docs/podman-deployment-guide.md) |
| [High availability](highavailability/README.md) | One data plane per server, a MongoDB replica set, and a Redis bus. You provide the load balancer. | [Docker](highavailability/docs/docker-deployment-guide.md) or [Podman](highavailability/docs/podman-deployment-guide.md) |

An existing install that was cloned from the repository root now lives in `standalone/`. Move `config.json` and `secrets/` with those files, and point the update timer at `standalone/`.

## License

Use of these files is covered by [LICENSE](LICENSE). The grant is limited to operating a RequestRocket data plane under a current deployment license. The container image is licensed separately.
