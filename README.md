# Kanban Dashboard: Docker + Jenkins CI/CD on AWS EC2

A React + TypeScript + Vite Kanban board, shipped through a fully automated pipeline:

```
git push ─► GitHub webhook ─► Jenkins (EC2) ─► docker build + test ─► Docker Hub (<build>-<sha> tag)
                                                    │
                                                    ▼
                    EC2:  kanban-proxy :80 ──► kanban-blue  :3000   (live)
                                          └──► kanban-green :3000   (next release)
                                                    │
                            health check passes ─► switch traffic ─► verify ─► remove old
                            health check fails  ─► keep / restore old container (rollback)
```

| Item | Value |
|---|---|
| GitHub repo | https://github.com/sivaphotogenicbug-eng/kanban-dashboard |
| Docker Hub repo | https://hub.docker.com/r/devsivaops/kanban-dashboard |
| Application URL | http://13.49.221.223/ (version: http://13.49.221.223/version.txt) |
| Jenkins | http://13.49.221.223:8080 |

---

## 1. Application setup (local)

| | |
|---|---|
| Runtime | Node 22 (build only); production is static files served by nginx |
| Install | `npm ci` |
| Dev server | `npm run dev` → http://localhost:5173 |
| Production build | `npm run build` → `dist/` |
| Preview build | `npm run preview` → http://localhost:4173 |
| Container port | **3000** |
| Environment variables | **None.** It is a static SPA, and tasks are saved in the browser's `localStorage` (key `kanbanTasksV1`), so there is no backend or database. |

Proof: `curl -s http://localhost:5173 | grep 'id="root"'` plus a browser screenshot.

## 2. Docker image

`Dockerfile` is multi-stage:

1. **build**: `node:22-alpine` runs `npm ci` and `npm run build`. The dependency layer is cached until `package*.json` changes.
2. **runtime**: `alpine:3.25` with the `nginx` package only. Only `dist/` is copied in.

Security:
- Minimal base image. The final image is about **17 MB**, with no Node, npm, curl or bash.
- A dedicated **non-root user `app`** is created and set with `USER app`. nginx listens on unprivileged port 3000.
- **`EXPOSE 3000` only.** The official nginx images also `EXPOSE 80`, which can't be removed, so plain Alpine is used instead.
- `HEALTHCHECK` fetches `/` and requires the real app shell (`id="root"`), so "nginx is up but the site is broken" counts as unhealthy.
- No secrets in the image. `.dockerignore` excludes `.env*`, `*.pem`, `*.key`, `.git`, `node_modules` and `dist`. Registry credentials only exist in the Jenkins credentials store.
- At runtime the container uses `--read-only`, `--cap-drop ALL`, `no-new-privileges` and `--pids-limit`.
- `/version.txt` contains the build tag, which lets the pipeline prove which release is live.

```bash
docker build --build-arg APP_VERSION=local -t kanban:local .
docker run -d --name k -p 3000:3000 --read-only --tmpfs /tmp kanban:local
docker inspect -f '{{.Config.User}} {{.Config.ExposedPorts}}' kanban:local   # app map[3000/tcp:{}]
docker inspect -f '{{.State.Health.Status}}' k                               # healthy
curl http://localhost:3000/version.txt                                       # local
```

## 3. Registry and versioning

- Images are tagged **`<BUILD_NUMBER>-<git short SHA>`** (e.g. `14-3f2a9c1`). `latest` is pushed too, but the deploy never uses it.
- The deploy script removes the local tag and **pulls the pushed tag from Docker Hub**, so what runs is exactly what's in the registry.
- Any older release can be redeployed by tag: `./deploy/bluegreen.sh deploy <repo> 12-ab12cd3`.

## 4. AWS infrastructure

**Instance:** Ubuntu 24.04, **t3.small (2 vCPU / 2 GiB) minimum**, which the setup script gives 2 GB swap. A t3.medium (4 GiB) is smoother. A t3.micro (1 GiB) is too small for Jenkins plus an npm build. Use a 20 GB gp3 disk.

```bash
git clone https://github.com/sivaphotogenicbug-eng/kanban-dashboard.git && cd kanban-dashboard
sudo bash infra/ec2-setup.sh       # Docker, Java 21, Jenkins LTS, docker group, /opt/kanban, swap
```

**Security group (inbound only):**

| Port | Source | Purpose |
|---|---|---|
| 22 | My IP | SSH |
| 8080 | My IP + [GitHub hook IPs](https://api.github.com/meta) (`hooks`) | Jenkins UI + webhook |
| 80 | 0.0.0.0/0 | Application (through `kanban-proxy`) |

The app containers' port 3000 is **not** published on the host. Only the proxy can reach them, over the private Docker network `kanban-net`.

## 5. Jenkins configuration

1. Open `http://13.49.221.223:8080` and unlock it with `sudo cat /var/lib/jenkins/secrets/initialAdminPassword`. Install the suggested plugins and create an admin user.
2. **Plugins** (Manage Jenkins → Plugins): *Git*, *GitHub*, *Pipeline*, *Docker Pipeline*, *Credentials Binding*, *Timestamper*.
3. **Credentials** (Manage Jenkins → Credentials → Global → Add):
   - `dockerhub-creds`: *Username with password*. Use your Docker Hub username and a **Docker Hub access token** (Account settings → Personal access tokens), not your password.
   - (Optional) `aws-creds`: only needed if you extend the pipeline to call AWS APIs (e.g. ECR). This deploy runs on the same host, so it needs none. Never put AWS keys in code.
4. Edit `IMAGE_REPO` at the top of `Jenkinsfile` to `devsivaops/kanban-dashboard`.
5. **New Item → Pipeline** `kanban-dashboard`:
   - *Pipeline script from SCM* → Git → your fork's URL → branch `*/main` → script path `Jenkinsfile`.
   - Tick *GitHub hook trigger for GITScm polling*.
6. Click **Build Now** once. The first run also registers the webhook trigger.

## 6. Pipeline stages (`Jenkinsfile`)

| Stage | What it does | Fails when |
|---|---|---|
| Checkout | `checkout scm`, computes `IMAGE_TAG=<build>-<sha>` | repo unreachable |
| Build image | `docker build --pull --build-arg APP_VERSION=$IMAGE_TAG` | compile/build error |
| Test image | checks the image user isn't root; runs it and waits for `healthy` | image runs as root or is unhealthy (nothing is pushed) |
| Push to registry | `docker login --password-stdin` with Jenkins credentials, push tag + latest | bad credentials |
| Deploy (blue-green) | pull tag, start as idle colour with limits, wait for HEALTHCHECK, check `/version.txt`, switch proxy | new container unhealthy (live one untouched) |
| Health check | `docker` state = running/healthy **and** `curl :80/version.txt` = this tag **and** `/` returns the app | anything wrong after the switch |
| Finalize | drain and remove the old colour | — |
| post → failure | `bluegreen.sh rollback` switches traffic back to the old colour, which is still running | — |

Secrets: the registry token is only used inside `withCredentials` in a single-quoted `sh` block, so Jenkins masks it as `****` and it never appears in the Jenkinsfile or console.

## 7. GitHub webhook

Your fork → **Settings → Webhooks → Add webhook**
- Payload URL: `http://13.49.221.223:8080/github-webhook/` (the trailing slash matters)
- Content type: `application/json`
- Events: *Just the push event*

Proof: push a commit (e.g. change a heading in `src/App.tsx`). A build starts with no click ("Started by GitHub push by …"), and the new tag shows at `http://13.49.221.223/version.txt`.

## 8. Health check and validation (on EC2)

```bash
./deploy/bluegreen.sh status                                         # active colour, containers, history
docker ps --filter label=app=kanban
docker inspect -f '{{.State.Health.Status}}' kanban-blue              # or kanban-green
docker inspect -f '{{json .State.Health.Log}}' kanban-blue | head -c 600
curl -s http://localhost/version.txt                                 # == Jenkins build's IMAGE_TAG
curl -sI http://localhost/ | grep X-Served-By                        # which colour is live
```

A deploy is marked successful only when the container is running, Docker reports it `healthy`, and the public endpoint serves the expected version.

## 9. Logging and monitoring

- **Jenkins:** Build History shows green and red builds with per-stage results. Open *Console Output* of each.
- **Producing a failed run for evidence:** *Build with Parameters* → tick `SIMULATE_FAILED_HEALTHCHECK`. The Health check stage fails with `live version mismatch`, `post` rolls back, and the console ends with `rolled back; live colour: …`. The app stays up throughout.
- **Containers:** `docker logs kanban-blue`, `docker logs kanban-proxy`, `docker inspect kanban-blue`.
- **Deploy history:** `/opt/kanban/history`. Logs of a rolled-back container are saved to `/opt/kanban/failed-<colour>-<time>.log`.
- Docker logs are rotated (10 MB × 3 per container).

## 10. Resource limits

| Container | `--memory` | `--cpus` | Why |
|---|---|---|---|
| kanban-blue / green | 128m (no swap) | 0.25 | nginx serving about 300 KB of static files idles at about 4 MiB. 128 MiB leaves a big margin for spikes and caps a runaway process. |
| kanban-proxy | 64m | 0.25 | A small reverse proxy with no caching. |

On a 2 GiB t3.small, the worst case during a switch (2 app containers + proxy) is 320 MiB, capped. That leaves about 1.5 GiB plus swap for Jenkins (about 0.5–1 GiB) and the Node build. The CPU limits keep a traffic spike from starving Jenkins, and vice versa. `--pids-limit 100` prevents fork bombs. The values can be overridden with `APP_MEMORY` and `APP_CPUS`.

## 11. Zero-downtime deployment (blue-green)

1. The new release starts as the idle colour **next to** the live one. Users still hit the old one.
2. The pipeline waits for Docker `HEALTHCHECK` = healthy and checks `/version.txt` inside it. If either fails, the new container is deleted and nobody ever saw it.
3. The proxy config is rewritten to point at the new colour and `nginx -s reload` is run. The reload is graceful: old workers finish in-flight requests, and new requests go to the new colour.
4. The public endpoint is verified. On failure, traffic switches straight back, since the old container is still running.
5. Only then is the old container drained and removed.

Tested: 400 requests fired during an upgrade all returned HTTP 200, and an image with a broken page never received traffic.

## 12. Evidence checklist

- [ ] Local app running (browser screenshot + `curl`)
- [ ] `docker build` output + `docker images` size
- [ ] `docker inspect` showing `User: app` and only `3000/tcp` exposed
- [ ] Docker Hub page showing versioned tags (`12-…`, `13-…`)
- [ ] EC2 instance + security group inbound rules
- [ ] Jenkins credentials page (IDs only) + pipeline job config
- [ ] Stage view of a green run and a red run (`SIMULATE_FAILED_HEALTHCHECK`), plus console output of both
- [ ] GitHub webhook "Recent deliveries" (200) + build "Started by GitHub push"
- [ ] `docker ps`, `docker inspect …Health…`, `docker logs`, `docker stats --no-stream` (shows limits)
- [ ] App in browser at `http://13.49.221.223/` and `/version.txt` matching the build

## Repository layout

```
Dockerfile              multi-stage build (node -> alpine+nginx, non-root, HEALTHCHECK)
.dockerignore
nginx/nginx.conf        nginx for non-root / read-only use, SPA fallback, /version.txt
Jenkinsfile             CI/CD pipeline
deploy/bluegreen.sh     deploy | verify | finalize | rollback | status
infra/ec2-setup.sh      one-time EC2 bootstrap (Docker, Jenkins, swap)
src/                    the React app
```
