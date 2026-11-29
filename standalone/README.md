# RequestRocket data plane — standalone

This directory is the single-host install. Traefik, MongoDB, and one data plane container run on the same server. For a data plane on each of several hosts, use the [high availability layout](../highavailability/README.md).

Clone the repository onto the host, work from this directory, and follow the deployment guide.

The data plane authenticates callers, syncs configuration from the RequestRocket control plane, and proxies requests to upstream APIs. The container image is not in this repository. Docker Compose pulls `ghcr.io/requestrocket/data-plane` from the RequestRocket registry. RequestRocket sends the registry username and token separately.

You need a deployment license, a deployment created in the RequestRocket app, and an RSA key pair before the first start. Every connection to RequestRocket is outbound from your host. The control plane does not open a connection to the data plane.

## Start here

Follow one guide from start to finish. Each one contains the full install for that runtime.

| Runtime | Guide |
|---|---|
| Docker | [docs/docker-deployment-guide.md](docs/docker-deployment-guide.md) |
| Podman | [docs/podman-deployment-guide.md](docs/podman-deployment-guide.md) |

Copy [config.example.json](config.example.json) to `config.json` and fill in the values from the deployment page. The same template is repeated at [docs/config.example.json](docs/config.example.json). `config.json` and the `secrets/` directory stay on the host. Both are listed in `.gitignore`.

## What is in this repository

| Path | Purpose |
|---|---|
| [docs/docker-deployment-guide.md](docs/docker-deployment-guide.md) | Installation and operations with Docker |
| [docs/podman-deployment-guide.md](docs/podman-deployment-guide.md) | Installation and operations with rootless Podman |
| [config.example.json](config.example.json) | Template for `config.json` |
| [docker-compose.yml](docker-compose.yml) | Traefik, MongoDB, and the first data plane container |
| [docker-compose.blue.yml](docker-compose.blue.yml), [docker-compose.green.yml](docker-compose.green.yml) | Blue-green slots used by updates |
| [traefik/traefik.yml](traefik/traefik.yml) | Ingress configuration. Port 80 by default; put TLS in front before production |
| [deploy.sh](deploy.sh) | Starts the idle slot and cuts over after it is healthy |
| [update.sh](update.sh) | Compares the registry digest and runs `deploy.sh` only when the image has changed |
| [systemd/](systemd/) | Hourly timer for `update.sh`. Edit the paths in the service file before installing it |

`update.sh` replaces the data plane image. It does not replace the Compose files, Traefik configuration, or the scripts. The guide you followed says which of those to re-apply after a pull.

## License

Use of these files is covered by [LICENSE](LICENSE). The grant is limited to operating a RequestRocket data plane under a current deployment license. The container image is licensed separately.
