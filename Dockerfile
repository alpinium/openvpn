ARG DEBIAN_CODENAME=trixie
FROM debian:${DEBIAN_CODENAME}-slim

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      openvpn \
      easy-rsa \
      openssl \
      iptables \
      iproute2 \
      dnsmasq-base \
      ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ENV EASYRSA=/usr/share/easy-rsa \
    EASYRSA_PKI=/etc/openvpn/pki \
    EASYRSA_BATCH=1 \
    EASYRSA_CRL_DAYS=3650 \
    EASYRSA_CA_EXPIRE=7300 \
    EASYRSA_CERT_EXPIRE=3650 \
    PATH="/usr/share/easy-rsa:${PATH}" \
    OVPN_SERVER=vpn.example.com \
    OVPN_PROTOS="udp tcp" \
    OVPN_UDP_PORT=1194 \
    OVPN_TCP_PORT=1194 \
    OVPN_UDP_NETWORK=10.8.0.0 \
    OVPN_TCP_NETWORK=10.9.0.0 \
    OVPN_NETMASK=255.255.255.0 \
    OVPN_DNS=docker \
    OVPN_DNS_SEARCH="" \
    OVPN_NAT=1

COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=0755 bin/ /usr/local/bin/

VOLUME ["/etc/openvpn"]
EXPOSE 1194/udp 1194/tcp

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
