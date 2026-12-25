# SonarQube Community Build

SonarQube only, connected to an external PostgreSQL database. "Community Build"
is the current name of what used to be called Community Edition.

## Requirements

- 4 GB RAM at minimum, 8 GB recommended, and 2 CPU cores.
- PostgreSQL 15 to 18.
- `vm.max_map_count` of at least 524288 on the Docker host, for the embedded
  Elasticsearch. Check it with `sysctl vm.max_map_count`. If it is lower:

  ```sh
  echo "vm.max_map_count=524288" | sudo tee /etc/sysctl.d/99-sonarqube.conf
  sudo sysctl --system
  ```

## 1. Create the database

Run this as an administrator on the PostgreSQL server. SonarQube creates its own
tables, so its user must own the database.

```sql
CREATE USER sonarqube WITH PASSWORD 'change-me';
CREATE DATABASE sonarqube OWNER sonarqube ENCODING 'UTF8' TEMPLATE template0;
```

## 2. Deploy

### Coolify

1. Create the resource as described in the [parent README](../README.md#usage).
2. Turn on **Connect To Predefined Network** for the resource. The database must
   be on the same server and destination for this to work.
3. Set the environment variables:

   | Variable | Value |
   | --- | --- |
   | `SONAR_JDBC_URL` | `jdbc:postgresql://<database-host>:5432/sonarqube` |
   | `SONAR_JDBC_USERNAME` | `sonarqube` |
   | `SONAR_JDBC_PASSWORD` | The password from step 1 |

   `<database-host>` is the host name in the database's **Internal URL** in
   Coolify. Do not paste the whole URL: SonarQube needs the `jdbc:postgresql://`
   format, without the user name and password.
4. Check the domain. It should point to port 9000, for example
   `https://sonarqube.example.com:9000`. The port only tells the proxy where to
   send traffic, and visitors use the normal HTTPS address.
5. Make sure that the
   [proxy is running](../README.md#coolify-check-that-the-proxy-is-running) on
   the server.
6. Deploy. The first start takes a few minutes.

### Plain Docker

1. Copy `.env.example` to `.env` and fill it in, including
   `SERVICE_REALBASE64_SONARQUBE`.
2. Uncomment `ports` in `docker-compose.yaml` unless you use a reverse proxy.
3. Run `docker compose up -d`.

`localhost` in `SONAR_JDBC_URL` means the SonarQube container itself. Use the
database server's IP address or DNS name.

## 3. After the first start

1. Log in with `admin` / `admin` and change the password right away.
2. Set **Administration > Configuration > General > Server base URL** to the
   public address, so that links from SonarQube are correct.

## Upgrade

1. Back up the database.
2. Change the image tag in `docker-compose.yaml` and redeploy.
3. Open `https://<your-domain>/setup` and start the database migration.

Versions within the same year can be upgraded directly. To move to a new year,
upgrade to the December release first, for example 26.9 > 26.12 > 27.3. See the
[update path](https://docs.sonarsource.com/sonarqube-community-build/server-update-and-maintenance/update/determine-path)
for exceptions.

## Backup

Back up the PostgreSQL database. It holds projects, issues, history and
settings. The `sonarqube_data` volume contains search indexes that SonarQube can
rebuild. If you install plugins, back up `sonarqube_extensions` too.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `max virtual memory areas vm.max_map_count is too low` | See [Requirements](#requirements) |
| `UnknownHostException` or connection refused to the database | Wrong host name, or the predefined network is not turned on |
| `permission denied for schema public` | The SonarQube user does not own the database |
| Bad gateway (502), or the domain does not respond | [Coolify's proxy is not running](../README.md#coolify-check-that-the-proxy-is-running), or the domain does not point to port 9000 |
| The container restarts with exit code 137 | Out of memory: raise `SONARQUBE_MEMORY_LIMIT` |
