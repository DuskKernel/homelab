# Homelab stacks

Compose files for services on `*.local.kosuiroom.com`. Copy the folder you need
to the server and start it with `docker compose up -d`.

All of them follow the same rules:

- Traefik is the only way in. Services do not publish their web ports.
- Everything is LAN only by default, including services added later. The allowed
  range is `default-whitelist` in [config.yml](traefik/data/config.yml).
- One wildcard certificate covers everything, through Cloudflare DNS.
- Secrets live in `.env`, which Git ignores. Copy it from `.env.example`.
- Image versions are pinned. Dependabot opens a pull request for new ones.

## Start with Traefik

```sh
docker network create proxy
cd traefik
cp .env.example .env                          # then fill in the dashboard login
printf '%s' '<cloudflare token>' > cf_api_token.txt
touch data/acme.json
chmod 600 .env cf_api_token.txt data/acme.json
docker compose up -d
```

The Cloudflare token needs **Zone > DNS > Edit** and **Zone > Zone > Read** for
the domain. While testing, switch to the staging `caServer` in
[traefik.yml](traefik/data/traefik.yml) to avoid the Let's Encrypt rate limits.

## Then add services

| Folder | Before the first start |
|---|---|
| `ArrStack` | Nothing. Afterwards, put the API keys from the apps in `.env` for Unpackerr and run `docker compose up -d` again. |
| `crowdsec` | `.env`: bouncer key. Traefik must be running. See below. |
| `dockerRegistry` | Create `auth/htpasswd`, see the top of the Compose file. |
| `forgejo-runner` | See the top of the Compose file. |
| `ghost` | `.env`: password for an existing MySQL database. |
| `giteaRunner` | `.env`: registration token. Create `data`, see the top of the Compose file. |
| `Jellyfin`, `pihole`, `portainer`, `qbittorrent`, `watchtower` | Nothing. |

Check the paths under `volumes:` as well, they differ between servers.

## Traefik on another host

Labels only work on the host Traefik runs on. For a service elsewhere, uncomment
`ports:` in its Compose file and add a router and a service in
[config.yml](traefik/data/config.yml). Use one method per hostname, not both.
Docker publishes ports past UFW, so a published port is open to the whole
network.

## Blocking with CrowdSec

Only needed if you open Traefik to the internet. On its own the `crowdsec` stack
detects but does not block. To block as well:

1. Put the key from `crowdsec/.env` in `traefik/data/crowdsec_bouncer_key.txt`.
2. Uncomment `experimental` in `traefik.yml`, and `- crowdsec` and the `crowdsec`
   middleware in `config.yml`.
3. Restart Traefik.
