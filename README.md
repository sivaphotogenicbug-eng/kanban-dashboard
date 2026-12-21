# Project-02: Deploy Your Code on a Docker Container using Jenkins on AWS

A React + TypeScript + Vite **Kanban dashboard** shipped through a fully automated **CI/CD pipeline**: every `git push` to `main` triggers Jenkins on an AWS EC2 instance, which builds a hardened Docker image, pushes a versioned tag to Docker Hub, and deploys it with a **blue-green (zero-downtime) strategy** and automatic rollback.

| | |
|---|---|
| **Application URL** | http://13.49.221.223/ (current version: http://13.49.221.223/version.txt) |
| **Docker Hub** | https://hub.docker.com/r/devsivaops/kanban-dashboard |
| **Jenkins** | http://13.49.221.223:8080 |
| **Report** | Step-by-step Word report with all screenshots (submitted separately) |

![Architecture diagram](Project-02-screenshots/architecture.png)

---

## Pipeline flow

```
Developer (Mac)
   │  git push → main
   ▼
GitHub ── webhook (push event) ──►  Jenkins :8080 on EC2
                                      │
                                      ├─ 1. Checkout          tag = <BUILD_NUMBER>-<git sha>
                                      ├─ 2. Build image       multi-stage Dockerfile
                                      ├─ 3. Test image        refuse root user, must become "healthy"
                                      ├─ 4. Push              Docker Hub (credentials from Jenkins store)
                                      ├─ 5. Deploy            blue-green: start new colour, health-check, switch proxy
                                      ├─ 6. Health check      container healthy + /version.txt == this tag
                                      └─ 7. Finalize          remove old colour   (on failure → automatic rollback)
                                      
Browser ── HTTP :80 ──► kanban-proxy (nginx) ──► kanban-blue  :3000  (live)
                                              └► kanban-green :3000  (next release)
```

---

## Tools and services used

| Tool / service | Purpose |
|---|---|
| Amazon EC2 (t3.small, Ubuntu 24.04, 20 GiB gp3) | Hosts Jenkins and the running containers (region eu-north-1) |
| Security Group | Only ports 22 (my IP), 8080 (Jenkins + GitHub webhook) and 80 (app) are open |
| Docker Engine 29.10 | Builds and runs the containers |
| Jenkins 2.580.3 LTS | CI/CD pipeline defined in `Jenkinsfile` |
| Docker Hub | Image registry with versioned tags |
| GitHub webhook | Triggers Jenkins on every push, no manual clicks |
| nginx | Serves the static app inside the container, and acts as the blue-green proxy on port 80 |

---

## Implementation summary

### 1. Application setup
- Static single-page app (React 18 + Vite 8 + Tailwind 4); no backend, no environment variables. Tasks are saved in the browser's `localStorage`.
- Run locally: `npm ci && npm run dev` → http://localhost:5173 (needs Node 20.19+ or 22.12+).
- Production build: `npm run build` → `dist/`. In the container it is served on port **3000**.

### 2. Docker image (`Dockerfile`)
Multi-stage build; only the built files reach the final image:

```dockerfile
FROM node:22-alpine AS build          # stage 1: npm ci + npm run build
...
FROM alpine:3.25 AS runtime           # stage 2: nginx only
RUN apk add --no-cache nginx && addgroup -S app && adduser -S -G app -H app ...
COPY --from=build --chown=app:app /app/dist /usr/share/nginx/html
USER app
EXPOSE 3000
HEALTHCHECK --interval=10s --timeout=3s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/ | grep -q 'id="root"' || exit 1
```

### 3. Docker security
| Requirement | How it is met |
|---|---|
| Minimal base image | `alpine:3.25` + nginx only; final image ~17 MB (4.63 MB compressed) |
| Non-root user | `adduser app` + `USER app`; `docker inspect` shows `user=app` |
| Only the app port | Plain Alpine instead of the official nginx image (which also exposes 80) → only `3000/tcp` |
| No secrets in image | Docker Hub token lives only in the Jenkins credentials store |
| `.dockerignore` | Excludes `node_modules`, `dist`, `.git`, `.env*`, `*.pem`, `*.key`, CI/deploy files, screenshots |
| Runtime hardening | `--read-only`, `--tmpfs /tmp`, `--cap-drop ALL`, `no-new-privileges`, `--pids-limit 100` |

### 4. Registry and versioning
- Every build pushes `devsivaops/kanban-dashboard:<BUILD_NUMBER>-<git short sha>` (e.g. `6-4f384b2`) plus `latest`.
- Deployments always use the exact versioned tag, pulled fresh from Docker Hub.

### 5. AWS infrastructure
```bash
ssh -i kanban-key.pem ubuntu@13.49.221.223
git clone https://github.com/sivaphotogenicbug-eng/kanban-dashboard.git
cd kanban-dashboard && sudo bash infra/ec2-setup.sh   # Docker, Java 21, Jenkins, swap, docker group
```

| Port | Source | Purpose |
|---|---|---|
| 22 | My IP | SSH |
| 8080 | My IP + 0.0.0.0/0 | Jenkins UI and GitHub webhook (Jenkins requires login) |
| 80 | 0.0.0.0/0 | Application (via `kanban-proxy`) |

App containers' port 3000 is **not** published on the host; only the proxy can reach them over the private Docker network `kanban-net`.

### 6. Jenkins configuration
- Plugins: Git, GitHub, Pipeline, Docker Pipeline, Credentials Binding, Timestamper.
- Credential `dockerhub-creds` (Docker Hub username + access token, Read & Write). Never in code.
- Pipeline job: *Pipeline script from SCM* → this repo → `*/main` → `Jenkinsfile`, with **GitHub hook trigger for GITScm polling**.

### 7. CI/CD pipeline (`Jenkinsfile`)
| Stage | What it does | Fails when |
|---|---|---|
| Checkout | `checkout scm`, `IMAGE_TAG=<build>-<sha>` | Repo unreachable |
| Build image | `docker build --pull --build-arg APP_VERSION=$IMAGE_TAG` | Build error |
| Test image | Refuses a root image; runs it and waits for `healthy` | Root user or unhealthy (nothing pushed) |
| Push to registry | `docker login --password-stdin` inside `withCredentials`; push tag + latest | Bad credentials |
| Deploy (blue-green) | Pull tag, start idle colour, wait for HEALTHCHECK, check version, switch proxy | New container unhealthy (live one untouched) |
| Health check | Container running + healthy, public `/version.txt` = this tag, home page OK | Anything wrong after the switch |
| Finalize | Drain 5 s, remove old colour | – |
| post: failure | `bluegreen.sh rollback`: traffic back to the old colour | – |

### 8. GitHub webhook
Repo **Settings → Webhooks**: `http://13.49.221.223:8080/github-webhook/`, `application/json`, push events. Builds #2, #4 and #6 were started by `git push` alone ("Started by GitHub push by sivaphotogenicbug-eng").

### 9. Resource limits
| Container | `--memory` | `--cpus` | Measured use |
|---|---|---|---|
| kanban-blue / green | 128m (no swap) | 0.25 | ~3.3 MiB |
| kanban-proxy | 64m | 0.25 | ~3.5 MiB |

Worst case during a switch (2 app containers + proxy) is 320 MiB, capped, leaving the rest of the 2 GiB for Jenkins and the Node build.

### 10. Zero-downtime deployment (bonus): blue-green
1. New release starts as the idle colour **next to** the live one.
2. It must pass Docker HEALTHCHECK and report the expected `/version.txt`, or it is deleted and never gets traffic.
3. Proxy config is rewritten and nginx reloaded **gracefully** (in-flight requests finish).
4. Public endpoint verified; on failure traffic switches straight back (old container still running).
5. Only then is the old container drained (5 s) and removed.

---

## Validation results

| Test | Expected | Result |
|---|---|---|
| App runs locally (`npm run dev`) | Board at localhost:5173 | ✅ Pass |
| `docker inspect` on image | `User: app`, only `3000/tcp` exposed | ✅ Pass |
| Push to `main` | Jenkins build starts automatically | ✅ Pass (builds #2, #4, #6) |
| Full pipeline run | All stages green | ✅ Pass (build #1: 1 min 28 s) |
| Docker Hub | Versioned tags `1-…` to `6-…` + `latest` | ✅ Pass |
| `/version.txt` after deploy | Equals the Jenkins build tag | ✅ Pass |
| Container health | `docker ps` shows `(healthy)` | ✅ Pass |
| Simulated failed health check | Pipeline red, automatic rollback, site stays up | ✅ Pass (builds #3, #5) |
| Requests during deploy / rollback | No errors | ✅ Pass (deploy script load-tested before use: 400/400 and 2,902/2,902 HTTP 200) |
| Resource limits | 128 MiB / 0.25 CPU app, 64 MiB proxy | ✅ Pass (`docker stats`) |

---

## Screenshots

All evidence is in the [`Project-02-screenshots/`](Project-02-screenshots/) folder.

**Pipeline stages (green builds and a red build with rollback):**

![Stage view](Project-02-screenshots/fail-03-stages-1-to-3.png)

**Build triggered automatically by the GitHub webhook:**

![Started by GitHub push](Project-02-screenshots/hook-04-build4-started-by-push.png)

**Containers running healthy with resource limits:**

![docker ps](Project-02-screenshots/mon-01-docker-ps.png)
![docker stats](Project-02-screenshots/mon-04-docker-stats.png)

**Application live on EC2:**

![App on EC2](Project-02-screenshots/fin-02-app-final.png)

| Section | Screenshots |
|---|---|
| 1. Application setup | [Local dev server](Project-02-screenshots/app-01-local-dev.png) |
| 2. Docker registry | [Docker Hub repo](Project-02-screenshots/reg-01-dockerhub-overview.png) · [Latest tags](Project-02-screenshots/reg-02-dockerhub-tags-latest.png) · [Older tags](Project-02-screenshots/reg-03-dockerhub-tags-older.png) |
| 3. AWS EC2 | [AMI](Project-02-screenshots/ec2-01-ami-ubuntu2404.png) · [Type, key, network](Project-02-screenshots/ec2-02-type-key-network.png) · [Launch SG rules](Project-02-screenshots/ec2-03-launch-sg-rules.png) · [Storage](Project-02-screenshots/ec2-04-storage-20gb.png) · [Instance running](Project-02-screenshots/ec2-05-instance-running.png) · [SSH login](Project-02-screenshots/ec2-06-ssh-login.png) · [Setup script](Project-02-screenshots/ec2-07-setup-script-done.png) · [Final SG rules](Project-02-screenshots/ec2-08-sg-rules-final.png) |
| 4. Repository | [Files added](Project-02-screenshots/git-01-files-added.png) · [git push](Project-02-screenshots/git-02-push-success.png) · [Repo files](Project-02-screenshots/git-03-repo-files.png) |
| 5. Jenkins | [Unlock](Project-02-screenshots/jen-00a-unlock.png) · [Plugins](Project-02-screenshots/jen-00b-suggested-plugins.png) · [Docker access](Project-02-screenshots/jen-01-docker-access.png) · [Jenkins URL](Project-02-screenshots/jen-02-instance-config.png) · [Docker Pipeline plugin](Project-02-screenshots/jen-03-docker-pipeline-plugin.png) · [Credentials](Project-02-screenshots/jen-04-credentials.png) · [Job triggers](Project-02-screenshots/jen-05-job-config-triggers.png) · [Job SCM](Project-02-screenshots/jen-06-job-config-scm.png) |
| 6. CI/CD pipeline | [Build #1 console](Project-02-screenshots/cicd-01-build1-console.png) · [Build #1 stages](Project-02-screenshots/cicd-02-build1-stages.png) · [App v1](Project-02-screenshots/cicd-03-app-v1.png) · [version v1](Project-02-screenshots/cicd-04-version-v1.png) |
| 7. GitHub webhook | [Add webhook](Project-02-screenshots/hook-01-add-webhook.png) · [Delivery OK](Project-02-screenshots/hook-02-webhook-success.png) · [App after auto-deploy](Project-02-screenshots/hook-03-app-v2-fixed.png) · [Started by GitHub push](Project-02-screenshots/hook-04-build4-started-by-push.png) |
| 8. Health check & monitoring | [docker ps](Project-02-screenshots/mon-01-docker-ps.png) · [docker inspect](Project-02-screenshots/mon-02-docker-inspect.png) · [docker logs](Project-02-screenshots/mon-03-docker-logs.png) · [docker stats](Project-02-screenshots/mon-04-docker-stats.png) · [Deploy history](Project-02-screenshots/mon-05-deploy-history.png) |
| 9. Failure & rollback | [Build #3 rollback](Project-02-screenshots/fail-01-build3-rollback.png) · [Version after rollback](Project-02-screenshots/fail-02-version-after-rollback.png) · [Stage view](Project-02-screenshots/fail-03-stages-1-to-3.png) · [502 before fix](Project-02-screenshots/fail-04-502-during-rollback.png) · [Build #5 rollback with drain](Project-02-screenshots/fail-05-build5-rollback-drain.png) · [Version v4](Project-02-screenshots/fail-06-version-v4.png) |
| 10. Final | [README on GitHub](Project-02-screenshots/fin-01-readme-github.png) · [Final app](Project-02-screenshots/fin-02-app-final.png) |

---

## Repository contents

| File | Description |
|---|---|
| `Dockerfile` | Multi-stage build (Node → Alpine + nginx), non-root, HEALTHCHECK |
| `.dockerignore` | Keeps dependencies, secrets, CI files and screenshots out of the build context |
| `nginx/nginx.conf` | nginx for non-root / read-only use, SPA fallback, `/version.txt` |
| `Jenkinsfile` | Declarative CI/CD pipeline |
| `deploy/bluegreen.sh` | `deploy` · `verify` · `finalize` · `rollback` · `status` |
| `infra/ec2-setup.sh` | One-time EC2 bootstrap (Docker, Java 21, Jenkins, swap) |
| `src/` | The React application |
| `Project-02-screenshots/` | Evidence for each step |

---

## Challenges and fixes

| Issue | Cause | Fix |
|---|---|---|
| `git push` returned 403 | Mac was signed in to GitHub with a different (work) account | Set the remote URL with the personal username and used a personal access token |
| Image exposed port 80 as well as 3000 | The official nginx image declares `EXPOSE 80`, which can't be removed | Built the runtime stage from plain `alpine:3.25` + nginx |
| Docker push would be refused | Docker Hub token created as Read-only | Generated a Read & Write token for Jenkins |
| Headings invisible in dark mode | Template CSS (`h1`/`h2` colours) overrode Tailwind classes | Wrapped template styles in `@layer base` |
| **502 Bad Gateway during rollback** | Failed container was removed at the same instant traffic switched back | Rollback now drains for 5 s first; load-tested: 2,902/2,902 requests OK |
| `npm run dev` failed locally | Mac had Node 20.11; Vite 8 needs 20.19+ / 22.12+ | Installed Node 22 with Homebrew and reinstalled `node_modules` |

---

## Cleanup

After grading: in Jenkins, disable the job; in GitHub, delete the webhook; in AWS, **terminate** the EC2 instance (its public IP changes if only stopped) and delete the `launch-wizard-1` security group and the `kanban-key` key pair; in Docker Hub, revoke the `jenkins` access token.

---

*Based on the starter code from [Vennilavanguvi/kanban-dashboard](https://github.com/Vennilavanguvi/kanban-dashboard).*
