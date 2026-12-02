# Zero-downtime deploy

A small API, a non-root image, and a blue/green cutover. Nginx keeps serving the live color while the new color starts. Traffic moves only after `/health` succeeds. If the new color fails, it is removed and the previous color stays where it was.

`make test` proves that decision without Docker. Docker is required to run the stack on a Linux host.

## Pipeline

```mermaid
flowchart TD
  pr[Pull request] --> lint[shellcheck and compile]
  lint --> unit[unit tests and cutover tests]
  unit --> secrets[gitleaks]
  secrets --> fs[Trivy filesystem scan]
  fs --> build[multi-stage image build]
  build --> imageScan[Trivy image scan]
  imageScan --> gate{merge to main?}
  gate -->|no| stop[stop]
  gate -->|yes| ghcr["GHCR tag sha-commit"]
  ghcr --> enabled{DEPLOY_ENABLED?}
  enabled -->|no| published[image is published]
  enabled -->|yes| vps[SSH deploy.sh on the VPS]
```

Pull requests never push an image and never deploy. A merge to `main` publishes `ghcr.io/<owner>/<repo>:sha-<commit>` and does not move a `latest` tag. The VPS job runs only when the repository variable `DEPLOY_ENABLED` is `true`, so a fork cannot deploy and a new repository stays green until a host exists.

## Failure recovery

```mermaid
flowchart TD
  start[deploy.sh] --> backup[backup must be non-empty]
  backup -->|fail| abort[exit 1, nothing started]
  backup -->|ok| boot[start the idle color]
  boot --> health[poll /health]
  health -->|timeout| drop[remove the new color]
  drop --> keep[previous color keeps the traffic]
  health -->|ok| write[rewrite nginx upstream]
  write --> reload[nginx -s reload]
  reload -->|fail| revert[restore the previous upstream and remove the new color]
  reload -->|ok| record[record the new color and image]
  record --> drain[stop the old color after the drain wait]
```

The active color is the one Nginx is using. A health failure never rewrites `nginx/upstream.conf`. The rewrite goes into the existing file, because replacing it leaves Nginx mounted on the old copy. After the reload, the script requests `/health` through the proxy. A timeout or a failed reload puts the previous upstream back and removes the container that just booted, before the old container is drained.

`scripts/rollback.sh` reads `.deploy-state/previous-image` and runs the same script. The old release has to pass `/health` again before it receives traffic.

## Security checklist

- The app image runs as uid 10001. The final stage does not need a package install at runtime.
- `requirements.txt` is its own layer, so a code change does not reinstall dependencies.
- `.dockerignore` keeps `.git`, `.env`, tests, and the compose files out of the build context.
- Compose binds the app ports and Nginx to `127.0.0.1`. Put a public proxy or a firewall in front of port 8091 if the host is reachable.
- Both app services drop all capabilities, set `no-new-privileges`, and use a read-only root filesystem.
- Deploy tags are `sha-<commit>`. The script rejects an image reference with spaces or shell metacharacters.
- Trivy fails the pull request on unfixed-ignored HIGH and CRITICAL findings in the filesystem and the image. Gitleaks runs on the same pull request.
- `GITHUB_TOKEN` is used only to push to GHCR. The workflow grants `packages: write` on the publish job, not on pull requests.
- The VPS SSH key is a GitHub secret. Host checking uses `DEPLOY_KNOWN_HOSTS`; the workflow does not set `StrictHostKeyChecking=no`.
- The sample Postgres password in `.env.example` is for a laptop. Change it before the compose file is used on a shared machine.
- Before production, pin each GitHub Action to a commit SHA and review the Trivy ignore policy.

## Local setup

```bash
cp .env.example .env
docker compose up -d postgres
docker compose build app-blue
./scripts/deploy.sh zero-downtime-deploy:local
curl -fsS http://127.0.0.1:8091/health
curl -fsS http://127.0.0.1:8091/version
```

The first deploy starts `app-blue`, dumps the sample database, and points Nginx at blue. A second deploy with a new tag starts `app-green` beside it. Direct checks, bypassing Nginx, use `127.0.0.1:18081/health` and `127.0.0.1:18082/health`.

`COMPOSE_BACKUP=1` in `.env` makes `scripts/pre-deploy-backup.sh` run `pg_dump` through the compose Postgres service. Without `BACKUP_HOOK`, `DATABASE_URL`, or `COMPOSE_BACKUP=1`, the deploy exits before it starts a container.

To roll back the last successful image:

```bash
./scripts/rollback.sh
```

## GitHub Actions

Repository variable:

| Name | Purpose |
| --- | --- |
| `DEPLOY_ENABLED` | Set to `true` to SSH a merge onto the VPS |
| `DEPLOY_PATH` | Optional. Defaults to `/opt/zero-downtime-deploy` |

Secrets for that job:

| Name | Purpose |
| --- | --- |
| `DEPLOY_HOST` | VPS address |
| `DEPLOY_USER` | SSH user that can run Docker |
| `DEPLOY_SSH_KEY` | Private key |
| `DEPLOY_KNOWN_HOSTS` | One line from `ssh-keyscan` |

On the VPS, clone this repository to `/opt/zero-downtime-deploy`, install Docker, and `docker login ghcr.io` so the host can pull the private package. The deploy command sets `PULL_POLICY=always`.

## Layout

```
app/server.py                         /health /ready /version
Dockerfile                            multi-stage, non-root
docker-compose.yml                    postgres, blue, green, nginx
nginx/nginx.conf                      proxy
nginx/upstream.conf                   rewritten by the deploy
scripts/deploy.sh                     backup, boot, health, reload, drain
scripts/pre-deploy-backup.sh          fail closed unless a dump exists
scripts/rollback.sh                   redeploy the previous image
.github/workflows/ci-cd.yml           verify, publish, deploy
tests/                                service tests and cutover decisions
```

## Tests

```bash
make test
```

The cutover tests stub `docker` and `curl`. They cover a first deploy, a switch from blue to green, a health timeout, a backup refusal, a failed Nginx reload, and a rejected image reference.
