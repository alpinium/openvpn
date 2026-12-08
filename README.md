# OpenVPN in Docker

OpenVPN server on `debian:trixie-slim` that runs over **UDP and TCP** at the same time.
Certificates (easy-rsa) and server configs are created automatically on the first start.
GitHub Actions builds the image for **amd64** and **arm64**.

Run all commands below from the project directory (where `docker-compose.yml` is).

## Getting started

```bash
cp .env.template .env
nano .env        # fill in OPENVPN_DATA_DIR, OVPN_SERVER, OPENVPN_EXTERNAL_NETWORK and check OPENVPN_NETWORK_*

# the data directory (certificates and private keys!) must exist
OPENVPN_DATA_DIR=$(sed -n 's/^OPENVPN_DATA_DIR=//p' .env)
mkdir -p "$OPENVPN_DATA_DIR"
chmod 700 "$OPENVPN_DATA_DIR"

docker compose up -d --build
docker compose logs -f        # wait for "Initialization Sequence Completed" twice (UDP + TCP)
```

All variables are described in [`.env.template`](.env.template).

## What goes through the VPN

By default only traffic to the Docker networks the OpenVPN container is in (the
`openvpn` network with the host and `OPENVPN_EXTERNAL_NETWORK`) and DNS go through
the VPN. The server detects their subnets on every start and pushes routes to the
clients (`>> Pushing to clients: route …` in the log). Internet traffic goes
directly from the client.

To send all client traffic through the VPN, internet included, create the profile
with `--gateway` (see [Creating a user](#creating-a-user)).

- **DNS:** always goes to the server, with or without `--gateway`
  (see [DNS: container names over the VPN](#dns-container-names-over-the-vpn)).
  With `OVPN_DNS=docker` the DNS server is the server's tunnel address. With a custom
  `OVPN_DNS=<IP>` the clients also get a route to that IP through the VPN.
- **Overlapping networks:** if a Docker network subnet overlaps with the client's
  local network (e.g. `192.168.1.0/24`), the client cannot reach those addresses
  over the VPN.

## VPN client access to the host

The container runs in the Docker network `openvpn` with an explicit subnet and gateway
(`OPENVPN_NETWORK_SUBNET`, `OPENVPN_NETWORK_GATEWAY` in `.env`). The gateway is the
host's address in that network, so VPN clients reach services running on the host there:

```bash
# from a computer connected over the VPN (default OPENVPN_NETWORK_GATEWAY=172.30.0.1)
ssh user@172.30.0.1
curl http://172.30.0.1:8080/
```

Requirements:

- The service on the host must listen on `172.30.0.1` or `0.0.0.0`.
  **`127.0.0.1` is not enough**: loopback is reachable only from the host itself,
  VPN traffic arrives over the Docker bridge at `172.30.0.1`.
  When binding directly to `172.30.0.1`, the service must start after Docker (the address
  appears with the Docker network), or use `sysctl net.ipv4.ip_nonlocal_bind=1`.
- The host firewall must allow traffic from the `OPENVPN_NETWORK_SUBNET` subnet.
  Because of NAT in the container, the host sees all VPN clients as the OpenVPN
  container's address (e.g. `172.30.0.2`), not as `10.8.x.x` or `10.9.x.x`.
- The subnet must not overlap with other networks on the host (`docker network ls`, `ip route`)
  nor with the VPN subnets `OVPN_UDP_NETWORK` and `OVPN_TCP_NETWORK`.

## Access to another compose project's network

The container is also attached to an existing Docker network of another project
(`OPENVPN_EXTERNAL_NETWORK` in `.env`), so VPN clients reach its containers.

```bash
# network name of the other project (compose names it <project>_<network>, usually <project>_default)
docker network ls

# the network must exist before OpenVPN starts (i.e. run "up" of the other project first)
nano .env        # OPENVPN_EXTERNAL_NETWORK=myapp_default
docker compose up -d

# IP addresses of the containers in that network
docker network inspect myapp_default \
  --format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

Notes:

- **Names or addresses:** with `OVPN_DNS=docker` (default) clients resolve container
  names (see [DNS](#dns-container-names-over-the-vpn)). Addresses may change when
  a container is recreated; `ipv4_address` in the other project's compose file gives a
  fixed one (the network needs an explicit `ipam` subnet).
- **Container's default route:** internet and host traffic leaves the container through
  the `openvpn` network (`gw_priority: 1`).
- **Source address:** containers of the other project see VPN clients as the OpenVPN
  container's address in their network (NAT).
- **Restart of the other project:** if the other project deletes and recreates its
  network (`docker compose down` + `up`), restart OpenVPN too (`docker compose up -d`)
  so it joins the new network and pushes its current subnet.

## DNS: container names over the VPN

VPN clients resolve container names from the networks the OpenVPN container is in
(e.g. `http://web`). The server sets its tunnel address as the clients' DNS
(`10.8.0.1` for UDP, `10.9.0.1` for TCP), where `dnsmasq` forwards queries to the
Docker DNS. Internet names resolve as usual, also through the server.

In `.env`:

```bash
OVPN_DNS=docker                     # default
OVPN_DNS_SEARCH=openvpn-shared      # name of the shared Docker network
```

- **Search domain:** with `OVPN_DNS_SEARCH` the client expands `web` to
  `web.openvpn-shared`, which the Docker DNS resolves. Without it some clients
  (e.g. Linux with systemd-resolved) do not resolve single-label names like `web` at all.
- **Windows:** the server also pushes `block-outside-dns`. Otherwise Windows asks the DNS
  servers of all network adapters at once and a "not found" answer from the local
  network wins over the VPN DNS. While connected, all DNS goes through the VPN.
  Check in PowerShell: `Resolve-DnsName web` and `ipconfig /all` (the VPN adapter
  must show DNS `10.9.0.1` / `10.8.0.1` and "Connection-specific DNS Suffix" = network name).
- **The client must apply the pushed DNS:** OpenVPN Connect, Windows, Tunnelblick
  and NetworkManager do it on their own. Plain `openvpn --config` on Linux only
  with the `update-systemd-resolved` or `update-resolv-conf` script.
- **Changes on an existing installation:** DNS settings are part of the server config,
  which is created only on the first start. After changing `OVPN_DNS` or `OVPN_DNS_SEARCH`
  regenerate the config:

  ```bash
  OPENVPN_DATA_DIR=$(sed -n 's/^OPENVPN_DATA_DIR=//p' .env)
  rm "$OPENVPN_DATA_DIR"/server/udp.conf "$OPENVPN_DATA_DIR"/server/tcp.conf
  docker compose up -d --build --force-recreate
  ```

  Certificates and users are kept, clients are disconnected only briefly.

## User management

Every user has their own certificate. The `.ovpn` profile contains everything needed
(CA, certificate, key, tls-crypt); just import it into a client
(OpenVPN Connect, `openvpn --config`, NetworkManager, Tunnelblick …).

> `-T` in `docker compose exec` makes sure only the profile ends up in the `.ovpn` file
> (no terminal, no easy-rsa output).

### Creating a user

```bash
VPN_USER=jan.novak

docker compose exec -T openvpn ovpn-client "$VPN_USER" > "$VPN_USER.ovpn"
chmod 600 "$VPN_USER.ovpn"
```

The default protocol of a profile is **TCP**. Pass another one as the second argument:

```bash
# UDP only (faster, but blocked in some places)
docker compose exec -T openvpn ovpn-client "$VPN_USER" udp > "$VPN_USER.ovpn"

# UDP first; when it is blocked, the client switches to TCP after 10 s
docker compose exec -T openvpn ovpn-client "$VPN_USER" "udp tcp" > "$VPN_USER.ovpn"
```

By default a profile sends only traffic to the server's Docker networks and DNS
through the VPN (see [What goes through the VPN](#what-goes-through-the-vpn)).
To send **all traffic through the VPN** (internet included), add `--gateway` before the name:

```bash
docker compose exec -T openvpn ovpn-client --gateway "$VPN_USER" > "$VPN_USER.ovpn"
docker compose exec -T openvpn ovpn-client --gateway "$VPN_USER" "udp tcp" > "$VPN_USER.ovpn"
```

For an existing user the command does not create a new certificate, it just prints the
profile again. Useful when a user loses the profile, needs another protocol or wants
`--gateway` turned on or off.

The `.ovpn` file contains the private key. Hand it over securely and delete it afterwards.

### Listing users

```bash
docker compose exec -T openvpn ovpn-list
```

```
NAME                           STATUS   EXPIRES     REVOKED
eva                            revoked  2036-12-04  2026-12-07
jan.novak                      valid    2036-12-04  -
```

### Revoking a user

```bash
VPN_USER=jan.novak

docker compose exec -T openvpn ovpn-revoke "$VPN_USER"
```

- **New connections:** rejected immediately, no server restart needed.
- **Already connected user:** the connection ends at the next key renegotiation (within 1 hour).
  To disconnect them right away, restart the server. Everyone is disconnected briefly
  and the others reconnect automatically:

  ```bash
  docker compose restart openvpn
  ```

- **Same name:** after revocation a new certificate can be issued under the same name
  (`ovpn-client jan.novak`). The old one stays revoked.

## Certificate validity

- **Users and server:** 10 years (`EASYRSA_CERT_EXPIRE=3650`)
- **CA:** 20 years (`EASYRSA_CA_EXPIRE=7300`)

The values can be changed in `.env`. They apply only to newly issued certificates.

## Data and backup

All data is in the `OPENVPN_DATA_DIR` directory:

| Path | Content |
|---|---|
| `pki/` | CA, certificates and **private keys** (easy-rsa) |
| `server/udp.conf`, `server/tcp.conf` | server configs, created on the first start |
| `server/crl.pem` | certificate revocation list |

Backup:

```bash
OPENVPN_DATA_DIR=$(sed -n 's/^OPENVPN_DATA_DIR=//p' .env)
tar -czf "openvpn-backup-$(date +%F).tar.gz" -C "$OPENVPN_DATA_DIR" .
```

Without `pki/` users cannot be issued or revoked and everyone would need new profiles.

## Development and build

```bash
./debug_script.sh                  # build + smoke test locally (native platform)
./debug_script.sh linux/arm64      # foreign platform (needs QEMU/binfmt)
```

[`smoke_test.sh`](smoke_test.sh) starts the server, connects a TCP and a UDP client, checks
routing, DNS, revocation and a graceful stop. The same test runs in CI
([`.github/workflows/build.yml`](.github/workflows/build.yml)):

- **pull request:** build and test for amd64 and arm64
- **push to `main`:** also pushes the multi-arch image to GHCR and Docker Hub
