# Backlog

Noted ideas, not scheduled.

- **Access from outside the LAN.** Icecast speaks plain HTTP, so audio and passwords are readable on the way.
  Options: a VPN (eg. WireGuard), or a reverse proxy with TLS in front of port 8000 (long-lived responses,
  no buffering, `/admin/` not reachable from outside). Until then, do not forward port 8000 to the internet.
