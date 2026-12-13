# Example load balancer

This directory is not part of a data plane host and it is not started by `bus/docker compose up`.

[nginx.conf.example](nginx.conf.example) is a minimal Nginx upstream for a local check or as a starting point for the load balancer you run. Replace the server names with the addresses of your data plane hosts. Health-check `GET /health`. The example retries on the next host when it receives a 502 or 503, which covers both a degraded data plane (MongoDB disconnected) and a stopped container (Traefik fallback).

RequestRocket does not operate this process. In production it is your ALB, Nginx, HAProxy, or equivalent, on a network path in front of each host's Traefik.
