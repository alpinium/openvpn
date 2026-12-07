# OpenVPN v Dockeru

OpenVPN server na `debian:trixie-slim`, který běží současně přes **UDP i TCP**.
Certifikáty (easy-rsa) i konfigurace serveru se vytvoří automaticky při prvním startu.
Image se v GitHub Actions sestavuje pro **amd64** i **arm64**.

Všechny příkazy níže se spouští z adresáře projektu (tam, kde je `docker-compose.yml`).

## Spuštění

```bash
cp .env.template .env
nano .env        # vyplnit OPENVPN_DATA_DIR, OVPN_SERVER, OPENVPN_EXTERNAL_NETWORK a zkontrolovat OPENVPN_NETWORK_*

# adresář pro data (certifikáty a soukromé klíče!) musí existovat
OPENVPN_DATA_DIR=$(sed -n 's/^OPENVPN_DATA_DIR=//p' .env)
mkdir -p "$OPENVPN_DATA_DIR"
chmod 700 "$OPENVPN_DATA_DIR"

docker compose up -d --build
docker compose logs -f        # čekat na 2× "Initialization Sequence Completed" (UDP + TCP)
```

Popis všech proměnných je v [`.env.template`](.env.template).

## Přístup VPN klientů na host

Kontejner běží v Docker síti `openvpn` s explicitně zadaným subnetem a bránou
(`OPENVPN_NETWORK_SUBNET`, `OPENVPN_NETWORK_GATEWAY` v `.env`). Brána je adresa hostu
v této síti, takže na ni VPN klienti dosáhnou službami běžícími na hostu:

```bash
# z počítače připojeného přes VPN (výchozí OPENVPN_NETWORK_GATEWAY=172.30.0.1)
ssh uzivatel@172.30.0.1
curl http://172.30.0.1:8080/
```

Podmínky:

- Služba na hostu musí poslouchat na `172.30.0.1` nebo na `0.0.0.0`.
  **`127.0.0.1` nestačí**: loopback je dostupný jen z hostu samotného, provoz z VPN
  přichází přes Docker bridge na adresu `172.30.0.1`.
  Při bindu přímo na `172.30.0.1` musí služba startovat až po Dockeru (adresa vzniká
  s Docker sítí), případně pomůže `sysctl net.ipv4.ip_nonlocal_bind=1`.
- Firewall hostu musí povolit provoz ze subnetu `OPENVPN_NETWORK_SUBNET`.
  Kvůli NAT v kontejneru vidí host všechny VPN klienty jako adresu OpenVPN kontejneru
  (např. `172.30.0.2`), ne jako `10.8.x.x` nebo `10.9.x.x`.
- Subnet se nesmí překrývat s jinými sítěmi na hostu (`docker network ls`, `ip route`)
  ani s VPN podsítěmi `OVPN_UDP_NETWORK` a `OVPN_TCP_NETWORK`.

## Přístup do sítě jiného compose projektu

Kontejner je připojený i do existující Docker sítě jiného projektu
(`OPENVPN_EXTERNAL_NETWORK` v `.env`), takže VPN klienti dosáhnou na jeho kontejnery.

```bash
# název sítě druhého projektu (compose ji pojmenuje <projekt>_<síť>, typicky <projekt>_default)
docker network ls

# síť musí existovat dřív, než se spustí OpenVPN (tj. nejdřív "up" druhého projektu)
nano .env        # OPENVPN_EXTERNAL_NETWORK=myapp_default
docker compose up -d

# IP adresy kontejnerů v té síti
docker network inspect myapp_default \
  --format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

Poznámky:

- **Adresy, ne jména:** VPN klienti se ke kontejnerům připojují přes IP adresu.
  Jména kontejnerů zná jen Docker DNS uvnitř sítě, VPN klienti dostávají `OVPN_DNS`.
  Adresy se po přestavění kontejneru můžou změnit. Pevnou adresu dá
  `ipv4_address` v compose druhého projektu (síť musí mít explicitní `ipam` subnet).
- **Výchozí cesta:** internet a host jdou dál přes síť `openvpn` (`gw_priority: 1`).
- **Zdrojová adresa:** kontejnery druhého projektu vidí VPN klienty jako adresu
  OpenVPN kontejneru v jejich síti (NAT).
- **Restart druhého projektu:** pokud druhý projekt síť smaže a vytvoří znovu
  (`docker compose down` + `up`), restartujte i OpenVPN (`docker compose up -d`),
  aby se do nové sítě znovu připojil.

## DNS: jména kontejnerů z VPN

VPN klienti překládají jména kontejnerů ze sítí, ve kterých je OpenVPN kontejner
(např. `http://web`). Server klientům nastaví jako DNS svou adresu v tunelu
(`10.8.0.1` pro UDP, `10.9.0.1` pro TCP), kde běží `dnsmasq` přeposílající dotazy
do Docker DNS. Internetová jména se překládají normálně.

V `.env`:

```bash
OVPN_DNS=docker                     # výchozí
OVPN_DNS_SEARCH=openvpn-shared      # název sdílené Docker sítě
```

- **Search doména:** podle `OVPN_DNS_SEARCH` si klient doplní `web` na
  `web.openvpn-shared`, což Docker DNS přeloží. Bez ní některé klienty
  (např. Linux se systemd-resolved) jednoslovná jména jako `web` vůbec nepřeloží.
- **Windows:** server posílá i `block-outside-dns`. Windows se jinak ptá DNS všech
  síťových adaptérů najednou a odpověď „neexistuje“ z lokální sítě vyhraje nad VPN DNS.
  Po dobu připojení tedy jde veškeré DNS přes VPN.
  Kontrola v PowerShellu: `Resolve-DnsName web` a `ipconfig /all` (u VPN adaptéru
  musí být DNS `10.9.0.1` / `10.8.0.1` a „Connection-specific DNS Suffix“ = název sítě).
- **Klient musí pushnuté DNS převzít:** OpenVPN Connect, Windows, Tunnelblick
  a NetworkManager to dělají samy. Holý `openvpn --config` na Linuxu jen
  se skriptem `update-systemd-resolved` nebo `update-resolv-conf`.
- **Změna u existující instalace:** DNS nastavení je součástí konfigurace serveru,
  která vzniká jen při prvním startu. Po změně `OVPN_DNS` nebo `OVPN_DNS_SEARCH`
  (i po aktualizaci na tuto verzi) je potřeba konfiguraci vygenerovat znovu:

  ```bash
  OPENVPN_DATA_DIR=$(sed -n 's/^OPENVPN_DATA_DIR=//p' .env)
  rm "$OPENVPN_DATA_DIR"/server/udp.conf "$OPENVPN_DATA_DIR"/server/tcp.conf
  docker compose up -d --build --force-recreate
  ```

  Certifikáty i uživatelé zůstanou, klienti se jen krátce odpojí.

## Správa uživatelů

Každý uživatel má vlastní certifikát. Profil `.ovpn` obsahuje vše potřebné
(CA, certifikát, klíč, tls-crypt) a stačí ho naimportovat do klienta
(OpenVPN Connect, `openvpn --config`, NetworkManager, Tunnelblick …).

> `-T` u `docker compose exec` zajistí, že se do souboru `.ovpn` dostane jen profil
> (bez terminálu a bez výpisu easy-rsa).

### Vytvoření uživatele

```bash
VPN_USER=jan.novak

docker compose exec -T openvpn ovpn-client "$VPN_USER" > "$VPN_USER.ovpn"
chmod 600 "$VPN_USER.ovpn"
```

Výchozí protokol profilu je **TCP**. Jiný protokol se zadá druhým parametrem:

```bash
# jen UDP (rychlejší, ale někde blokované)
docker compose exec -T openvpn ovpn-client "$VPN_USER" udp > "$VPN_USER.ovpn"

# nejdřív UDP, při jeho blokaci se klient po 10 s přepne na TCP
docker compose exec -T openvpn ovpn-client "$VPN_USER" "udp tcp" > "$VPN_USER.ovpn"
```

Pro existujícího uživatele příkaz nevytváří nový certifikát, jen znovu vypíše profil.
Hodí se, když uživatel profil ztratí nebo potřebuje jiný protokol.

Soubor `.ovpn` obsahuje soukromý klíč. Předávejte ho bezpečnou cestou a po předání ho smažte.

### Seznam uživatelů

```bash
docker compose exec -T openvpn ovpn-list
```

```
NAME                           STATUS   EXPIRES     REVOKED
eva                            revoked  2036-12-04  2026-12-07
jan.novak                      valid    2036-12-04  -
```

### Revokace uživatele

```bash
VPN_USER=jan.novak

docker compose exec -T openvpn ovpn-revoke "$VPN_USER"
```

- **Nové připojení:** server odmítne okamžitě, restart serveru není potřeba.
- **Už připojený uživatel:** spojení skončí při nejbližší výměně klíčů (nejpozději do 1 hodiny).
  Pokud ho potřebujete odpojit hned, restartujte server. Tím se na chvíli odpojí všichni
  a ostatní se automaticky připojí zpět:

  ```bash
  docker compose restart openvpn
  ```

- **Stejné jméno:** po revokaci lze uživateli vydat nový certifikát pod stejným jménem
  (`ovpn-client jan.novak`). Starý zůstane revokovaný.

## Platnost certifikátů

- **Uživatelé a server:** 10 let (`EASYRSA_CERT_EXPIRE=3650`)
- **CA:** 20 let (`EASYRSA_CA_EXPIRE=7300`)

Hodnoty lze změnit v `.env`. Platí jen pro nově vydané certifikáty.

## Data a záloha

Všechna data jsou v adresáři `OPENVPN_DATA_DIR`:

| Cesta | Obsah |
|---|---|
| `pki/` | CA, certifikáty a **soukromé klíče** (easy-rsa) |
| `server/udp.conf`, `server/tcp.conf` | konfigurace serveru, vytvořené při prvním startu |
| `server/crl.pem` | seznam revokovaných certifikátů |

Záloha:

```bash
OPENVPN_DATA_DIR=$(sed -n 's/^OPENVPN_DATA_DIR=//p' .env)
tar -czf "openvpn-backup-$(date +%F).tar.gz" -C "$OPENVPN_DATA_DIR" .
```

Bez `pki/` nejde vydávat ani revokovat uživatele a všichni by potřebovali nové profily.

## Vývoj a build

```bash
./debug_script.sh                  # build + smoke test lokálně (nativní platforma)
./debug_script.sh linux/arm64      # cizí platforma (potřebuje QEMU/binfmt)
```

[`smoke_test.sh`](smoke_test.sh) spustí server, připojí TCP i UDP klienta, otestuje revokaci
a korektní zastavení. Stejný test běží v CI ([`.github/workflows/build.yml`](.github/workflows/build.yml)):

- **pull request:** build a test pro amd64 i arm64
- **push do `main`:** navíc push multi-arch image do GHCR a Docker Hubu
