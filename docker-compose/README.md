# Docker Compose

Compose files that can be pasted into [Coolify](https://coolify.io) or run with
plain Docker Compose. Each service has its own folder with a
`docker-compose.yaml`, an `.env.example` and a README.

Databases are not included in the stacks. They run in a separate project, and
each service connects to them through environment variables.

## Services

- [SonarQube Community Build](sonarqube/README.md): code quality and security
  analysis. Needs PostgreSQL.

## Usage

- **Coolify, copy and paste:** choose **+ New > Docker Compose Empty** and paste
  the contents of `docker-compose.yaml`.
- **Coolify, from Git:** add this repository, select **Compose** as the build
  strategy, and set **Base Directory** to the service folder, for example
  `/docker-compose/sonarqube`.
- **Plain Docker:** copy `.env.example` to `.env`, fill it in, and run
  `docker compose up -d` in the service folder.

## Coolify: check that the proxy is running

Coolify's proxy receives the traffic on ports 80 and 443 and forwards it to the
right container. If it is stopped, no domain on that server works, even when the
service itself is healthy.

1. In Coolify, open **Servers**, select the server the service runs on, and open
   **Proxy**. Each server has its own proxy.
2. If it is not running, select **Start Proxy**. If no proxy has been chosen,
   choose Traefik first.
3. Check it on that server, with your own domain:

   ```sh
   sudo docker ps -a --filter name=coolify-proxy --format '{{.Names}}  {{.Status}}  {{.Ports}}'
   curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: app.example.com' http://localhost:80
   ```

   The first command should show `coolify-proxy` as `Up`, with port 80
   published. If the second one prints `000`, nothing is listening on port 80.

If the proxy does not stay up, see `sudo docker logs --tail 30 coolify-proxy`.

With a Cloudflare Tunnel to `http://localhost:80`, a stopped proxy shows up as
Cloudflare's **Bad gateway (502)** page, and the cloudflared log says
`dial tcp 127.0.0.1:80: connect: connection refused`.
