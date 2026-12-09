# Systemd setup — data plane host

These two files are the hourly data plane image check for one high-availability host. Each data plane server has its own timer. The timer on one host updates that host's data plane container. It does not update the other hosts, Redis, or MongoDB.

Docker (or Podman) keeps Traefik, MongoDB, and the data plane running. The timer only starts `update.sh`. The Redis host in `bus/` has no timer.

The files are written for a host that matches them. A different init system, a different Docker install, a different user, or a different directory makes the timer fail or update the wrong containers. The [Docker deployment guide](../../docs/docker-deployment-guide.md) and the [Podman deployment guide](../../docs/podman-deployment-guide.md) install this timer as one step of a full deploy. This page is the unit contract.

## The units

`requestrocket-update.timer` is the unit you enable. `requestrocket-update.service` is what that timer starts. The service file has no `[Install]` section, so `systemctl enable requestrocket-update.service` has nothing to install.

| | Timer | Service |
|---|---|---|
| File | `requestrocket-update.timer` | `requestrocket-update.service` |
| Type | `OnCalendar=hourly` | `Type=oneshot` |
| Enabled by | `WantedBy=timers.target` | Started by the timer (`Unit=requestrocket-update.service`) |
| Process | none | `/usr/bin/timeout 600` around `update.sh`, then exit |

`OnCalendar=hourly` is the same clock hour on every host. Each host still checks and swaps only its own container.

`Persistent=true` means a host that was off at the hour runs the job once when the timer is active again. It does not replay every missed hour.

`Type=oneshot` has no systemd start timeout. The 600 second limit in `ExecStart` is what stops a stuck pull or a stuck deploy. `update.sh` holds `/tmp/requestrocket-update.lock` with `flock`. A second start while that lock is held exits 0, so `systemctl start` during a run reports success and does no work. The lock is per host, in that host's `/tmp`.

stdout and stderr go to the journal. The unit does not write a log file.

## What the service assumes

The shipped service is a system unit. It runs as root. It names `docker.service` in both `After=` and `Requires=`.

```ini
After=docker.service
Requires=docker.service
WorkingDirectory=/opt/requestrocket/highavailability/host
ExecStart=/usr/bin/timeout 600 /opt/requestrocket/highavailability/host/update.sh
```

`Requires=` means this job does not run unless that Docker unit is up. The name `docker.service` is Docker Engine from Docker's packages. The job runs `docker` and `docker buildx` as root, and it looks for containers named `data-plane`, `data-plane-blue`, and `data-plane-green` on root's daemon.

For that to see the stack you started on this host:

- systemd is the init system.
- Docker Engine is installed as `docker.service`, and the compose stack was started as root against that daemon.
- `jq`, `flock`, `timeout`, `docker`, and `docker buildx` are on the default system-service PATH. That PATH includes `/usr/bin`. It does not include `/snap/bin`.
- This `host/` directory is at `/opt/requestrocket/highavailability/host`, which is both `WorkingDirectory` and the path in `ExecStart`. `update.sh` changes to its own directory, so the `ExecStart` path is the one that has to point at this host's copy.
- `config.json` for this instance is in that directory. `update.sh` reads `imageTag` from it.

Change both paths in the service file before installing it when `host/` lives somewhere else. Leave the timer file as it is. It only names the service. Install the edited pair on every data plane host. A host added later needs the same install. The deployment guide's "Add a host" steps include that.

### Rootless Podman

A rootless Podman host does not have `docker.service`, and root cannot see that user's containers. On that host the same two files are a user unit:

- In the service file, set `After=` and `Requires=` to `podman.socket`.
- Keep the `WorkingDirectory` and `ExecStart` paths pointed at this host's `host/` directory.
- Install the copies under `~/.config/systemd/user/` and enable the timer with `systemctl --user`.
- Linger has to be on for that user (`loginctl enable-linger`), or the timer stops at logout.

The [Podman deployment guide](../../docs/podman-deployment-guide.md) has the install commands and the script edits that host also needs. A copy installed under `/etc/systemd/system/` still runs as root and still waits for `docker.service`.

### Snap Docker and other package layouts

Snap's Docker unit is `snap.docker.dockerd.service`, and the `docker` binary is in `/snap/bin`. The service PATH does not include that directory, and the unit name in `Requires=` does not match. The timer fails on that host even when `docker` works in an SSH session. Use Docker Engine's `docker.service`, with `docker` on the system PATH.

## Install the system unit

From this directory, on each data plane host, after the paths in `requestrocket-update.service` match that host:

```bash
sudo cp requestrocket-update.service /etc/systemd/system/
sudo cp requestrocket-update.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now requestrocket-update.timer
systemctl list-timers requestrocket-update.timer
```

`enable --now` starts the timer. The first image check waits until the next hour, unless the timer was persistent and a run was missed while the host was off. To run the check on this host immediately:

```bash
sudo systemctl start requestrocket-update.service
```

A host without systemd can use the cron line in the [Podman deployment guide](../../docs/podman-deployment-guide.md) (set `XDG_RUNTIME_DIR`) or the same schedule from the standalone Docker guide, pointed at this `host/` directory. Cron is the same script with no unit file.

## Check a run

On the host you care about:

```bash
systemctl list-timers requestrocket-update.timer
systemctl status requestrocket-update.service
journalctl -u requestrocket-update.service
```

A failed run stays failed until the next start. The timer still schedules the following hour. A failed health check inside `deploy.sh` leaves the previous container on this host in place. The other hosts are unchanged. The deployment guide has the per-step time limits.

## What the timer replaces

The timer replaces the data plane container image on this host. It leaves these files on disk, and it leaves Redis and the replica set alone:

- `docker-compose.yml`, `docker-compose.blue.yml`, and `docker-compose.green.yml`
- Traefik configuration
- `config.json`
- `deploy.sh`, `update.sh`, and these unit files

When RequestRocket ships a new unit file, copy it to `/etc/systemd/system/` on each data plane host and run `systemctl daemon-reload` there. A running timer keeps the previous unit until that reload.
