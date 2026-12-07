# Multi-stack Notes Platform

The same Notes app (create, edit, delete notes with due dates) built in **5 stacks**, containerized, and deployed
to AWS with **Terraform** and a **GitHub Actions** CI/CD pipeline: tests, image builds, versioned releases and rollback.

| App | Frontend | Backend | Database |
|---|---|---|---|
| [nodejs](apps/nodejs) | React (Vite) | Express | MongoDB |
| [python](apps/python) | Angular | FastAPI | PostgreSQL |
| [go](apps/go) | React | Gin | PostgreSQL + Redis cache |
| [java](apps/java) | Angular | Spring Boot | MySQL |
| [dotnet](apps/dotnet) | React | ASP.NET Core | Amazon DynamoDB |

All backends implement one shared REST contract ([API.md](API.md)) and pass the same API test suite ([tests](tests)).

## Architecture

### CI/CD: from a push to production

```mermaid
flowchart LR
    dev(["Developer"]) -->|git push main| ci
    dev -->|"git tag go-v1.2.0"| rel
    dev -->|"Actions: Run workflow"| rb

    subgraph gha["GitHub Actions"]
        ci["App CI<br/>API tests, build images"]
        rel["release.yml<br/>tag the tested image"]
        rb["Run workflow<br/>older version = rollback"]
    end

    ci -->|"push :commit-sha"| ecr[("Amazon ECR")]
    rel -->|"retag :sha as :v1.2.0 (no rebuild)"| ecr
    rel -->|SSM Run Command| ec2["EC2 app server<br/>deploy.sh go v1.2.0"]
    rb -->|SSM Run Command| ec2
    ec2 -->|docker compose pull| ecr
    gha -. "OIDC login, no stored AWS keys" .-> iam["AWS IAM role"]
```

### Runtime: one EC2 server, Docker Compose

```mermaid
flowchart LR
    user(["Users"]) -->|"HTTPS app.domain"| dns["Route53"] --> edge

    subgraph ec2["EC2 app server"]
        edge["Edge Nginx :80 / :443<br/>Let's Encrypt"]
        subgraph apps["One private network per app"]
            node["node: React, Express"] --> mongo[("MongoDB")]
            python["python: Angular, FastAPI"] --> pg1[("PostgreSQL")]
            go["go: React, Gin"] --> pg2[("PostgreSQL")]
            go --> redis[("Redis")]
            java["java: Angular, Spring Boot"] --> mysql[("MySQL")]
            dotnet["dotnet: React, ASP.NET Core"]
        end
        subgraph mon["Monitoring network"]
            prom["Prometheus<br/>node-exporter, cAdvisor, blackbox"]
            loki["Loki + Alloy<br/>logs of every container"]
            graf["Grafana<br/>127.0.0.1 only"]
        end
        edge --> node & python & go & java & dotnet
        graf --> prom & loki
    end

    dotnet -->|IAM role| ddb[("DynamoDB")]
    admin(["Admin"]) -. "SSH tunnel via bastion" .-> graf
```

## Highlights

- **Infrastructure as code**: Terraform stacks for the bastion, CI (ECR + GitHub OIDC role), DNS (Route53) and
  the app server (EC2, security groups, IAM role, DynamoDB table, DNS records). See [terraform](terraform).
- **Secure CI/CD**: GitHub OIDC instead of access keys; deploys run through SSM Run Command, so SSH is never
  opened to the Internet; the deploy role may only target the app server.
- **Versioned releases + rollback**: pushing `go-v1.2.0` re-tags the image CI already tested (no rebuild),
  deploys it, and records the change; rolling back is one workflow run with an older version.
- **One edge for many apps**: a single Nginx serves 5 subdomains over HTTPS, with certbot auto-renewal.
- **Monitoring and logging**: Prometheus (node-exporter, cAdvisor, blackbox HTTPS probes), Loki + Grafana Alloy for
  the logs of every container, and Grafana dashboards provisioned from the repo (server, apps, logs).
  Request rate, 5xx ratio and p95 latency per app come from the edge Nginx log. See [deploy/monitoring](deploy/monitoring).
- **Operations**: health checks, per-app versions in the server `.env`, deploy history, and an access-log
  query script ([deploy/logs.sh](deploy/logs.sh)).

## Monitoring dashboards

Grafana on the app server (reached through an SSH tunnel, never public). Dashboards are JSON files in
[deploy/monitoring/grafana/dashboards](deploy/monitoring/grafana/dashboards).

| Apps: health checks, certificates, traffic | Server: host and containers |
|---|---|
| ![Apps dashboard](docs/images/apps.png) | ![Server dashboard](docs/images/server.png) |

![Logs dashboard: logs of every container in Loki](docs/images/logs.png)

## Repository layout

| Path | Contents |
|---|---|
| [apps/](apps) | Source, Dockerfiles and local `docker compose` for each app |
| [tests/](tests) | API test script shared by all backends |
| [deploy/](deploy) | Production stack on the server: compose file, Nginx edge, `deploy.sh`, `logs.sh`, `monitoring/` |
| [terraform/](terraform) | `bastion`, `ci`, `dns`, `app` |
| [.github/](.github) | CI per app, `release.yml` (release + rollback), `deploy.yml`, shared deploy action |

Detailed docs (Vietnamese): each app's README, and [deploy/README.md](deploy/README.md) for the full deploy,
release, rollback and rebuild guide.

## Run an app locally

```bash
cd apps/nodejs
docker compose up -d --build      # ports and URLs: see the app README
BASE_URL=http://localhost:18080 ../../tests/api-test.sh   # 18 API tests
```
