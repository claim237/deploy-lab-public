# deploy-lab

홈서버 상태 대시보드 + Blue-Green/Canary CD. Ubuntu 24.04에서 Docker Compose로 돌리고, GitHub Actions self-hosted runner로 배포한다.

**Milestone 4 (현재):** Prometheus·n8n 관측, canary 메트릭 게이트(자동 롤백), Discord 알림, Notion 배포 로그. 모든 publish 포트는 Tailscale IP에만 바인딩한다.

문서·예제의 네트워크 값은 자리표시자다. 실제 값은 서버 `.env`에만 둔다.

| 자리표시자 | 의미 | 값을 넣는 곳 |
|-----------|------|-------------|
| `<TAILSCALE_IP>` | Tailscale 장비 IP (100.x) | 서버 `.env` |
| `<TAILSCALE_HOSTNAME>` | Tailscale MagicDNS 이름 (`*.ts.net`) | 서버 `.env` / Serve 설정 |

## 보안 원칙

- publish 포트는 **`TAILSCALE_IP`(기본 `<TAILSCALE_IP>`)에만** bind. `0.0.0.0` 금지.
- 시크릿은 `/opt/deploy-lab/.env`, `alerts.env`에 **mode 600**. 스크립트는 시크릿 값을 로그하지 않는다.
- n8n은 `N8N_ENCRYPTION_KEY` + `N8N_METRIC_WEBHOOK_SECRET` 없으면 **기동 거부**. (n8n ≥1.0은 basic auth env 없음 — 첫 UI 방문 시 owner 계정 생성)
- 이미지 버전 pin, non-root·read-only·`no-new-privileges` 우선.
- CD/canary는 **PR에서 돌지 않는다** (main / workflow_dispatch만).

## 아키텍처

```mermaid
flowchart LR
  Client["클라이언트<br/>Tailscale"] --> Nginx["nginx :8082"]
  Nginx --> Blue["app_blue"]
  Nginx --> Green["app_green"]
  Blue --> Proxy["docker-socket-proxy"]
  Green --> Proxy
  Blue --> Prom["Prometheus :9090"]
  Green --> Prom
  NginxExp["nginx-exporter"] --> Prom
  Canary["canary.sh"] -->|"X-Deploy-Lab-Secret"| N8N["n8n webhook"]
  N8N -->|"PromQL"| Prom
  Canary --> Discord["Discord webhooks"]
  Canary --> Notion["Notion DB"]
  HostMon["host-monitor.timer"] --> Discord
```

### Canary + 메트릭 게이트

```mermaid
flowchart TD
  Start["canary.sh"] --> Idle["idle 슬롯에 새 SHA"]
  Idle --> Step["weight 10/50/100"]
  Step --> Bake["bake"]
  Bake --> Local["local sample gate"]
  Local --> Metric["n8n → Prometheus gate"]
  Metric -->|pass| Next["다음 step / 완료"]
  Local -->|fail| RB["previous 100% 복귀"]
  Metric -->|fail 또는 unreachable<br/>fail-closed| RB
  Next --> NotionLog["Notion row"]
  RB --> DiscordDown["Discord DOWN"]
```

## 무엇을 보여 주나

- Docker 컨테이너 / 호스트 CPU·메모리·디스크
- `VERSION`(git SHA), `COLOR`(blue/green), 헤더 `X-Served-By`
- 앱 `/metrics` (request count, 5xx, latency histogram — `color`/`version` 라벨)

## 환경 변수 (서버)

`/opt/deploy-lab/.env` (mode **600**, owner `ghdeploy`):

| 변수 | 필수 | 설명 |
|------|------|------|
| `TAILSCALE_IP` | 예 | 기본 `<TAILSCALE_IP>` |
| `HTTP_PORT` | 예 | nginx publish (기본 8082) |
| `PROMETHEUS_PORT` | 권장 | 기본 9090 |
| `N8N_PORT` | 권장 | 기본 5678 (이미지 pin: `n8nio/n8n:1.123.102`) |
| `N8N_PUBLIC_URL` | 아니오 | 공개 베이스 URL. 예: Tailscale Serve `https://<TAILSCALE_HOSTNAME>:8443` → `WEBHOOK_URL` / `N8N_EDITOR_BASE_URL` 기본값 |
| `N8N_HOST` | 아니오 | 기본 `$TAILSCALE_IP`. Serve 사용 시 호스트명으로 설정 |
| `N8N_PROTOCOL` | 아니오 | 기본 `http`. Serve HTTPS면 `https` |
| `N8N_WEBHOOK_URL` | 아니오 | n8n `WEBHOOK_URL`. 미설정 시 `$N8N_PUBLIC_URL/` 또는 `http://$TAILSCALE_IP:$N8N_PORT/` |
| `N8N_PROXY_HOPS` | 아니오 | 기본 `0`. Tailscale Serve 등 리버스 프록시 뒤면 `1` |
| `N8N_ENCRYPTION_KEY` | n8n | 긴 랜덤 문자열 |
| `N8N_METRIC_WEBHOOK_URL` | canary 게이트 | 서버→n8n 직접 호출. **Serve URL이 아니라** `http://$TAILSCALE_IP:5678/webhook/canary-metric-gate` 유지 |
| `N8N_METRIC_WEBHOOK_SECRET` | n8n/게이트 | `X-Deploy-Lab-Secret` 공유 시크릿 |
| `METRIC_GATE_FAIL_CLOSED` | 아니오 | 기본 `1` (unreachable 시 롤백) |
| `N8N_API_KEY` | import 시 | workflow import용 |
| `NOTION_TOKEN` | 아니오 | 없으면 경고 후 스킵 |
| `NOTION_DEPLOY_DB_ID` | 아니오 | Notion DB ID |
| `HOST_TEMP_C_THRESHOLD` | 아니오 | 기본 80 |
| `HOST_DISK_PCT_THRESHOLD` | 아니오 | 기본 85 |
| `APP_IMAGE_*` / `APP_VERSION_*` | CD | 슬롯 핀 |

`/opt/deploy-lab/alerts.env` (mode **600**):

| 변수 | 채널 |
|------|------|
| `DISCORD_WEBHOOK_DOWN` | 배포/다운 |
| `DISCORD_WEBHOOK_TEMP` | CPU 온도 |
| `DISCORD_WEBHOOK_DISK` | 디스크 |

URL을 출력·커밋하지 말 것.

## 홈서버 설정 (복붙)

### 1) 시크릿 파일 (값이 셸 히스토리/화면에 안 나오게)

```bash
sudo -u ghdeploy -H bash -c '
  set -euo pipefail
  umask 077
  ENV=/opt/deploy-lab/.env
  # 기존 파일이 있으면 백업만 하고, 값은 read -s 로 입력
  install -m 600 /dev/null /opt/deploy-lab/.env.new
  {
    echo "TAILSCALE_IP=<TAILSCALE_IP>"
    echo "HTTP_PORT=8082"
    echo "PROMETHEUS_PORT=9090"
    echo "N8N_PORT=5678"
    echo "APP_IMAGE=ghcr.io/claim237/deploy-lab:main"
    echo "APP_VERSION=main"
    echo "APP_IMAGE_BLUE=ghcr.io/claim237/deploy-lab:main"
    echo "APP_IMAGE_GREEN=ghcr.io/claim237/deploy-lab:main"
    echo "APP_VERSION_BLUE=main"
    echo "APP_VERSION_GREEN=main"
  } >> /opt/deploy-lab/.env.new
  read -rsp "N8N_ENCRYPTION_KEY: " N8N_ENCRYPTION_KEY; echo
  read -rsp "N8N_METRIC_WEBHOOK_SECRET: " N8N_METRIC_WEBHOOK_SECRET; echo
  printf "N8N_ENCRYPTION_KEY=%s\n" "$N8N_ENCRYPTION_KEY" >> /opt/deploy-lab/.env.new
  printf "N8N_METRIC_WEBHOOK_SECRET=%s\n" "$N8N_METRIC_WEBHOOK_SECRET" >> /opt/deploy-lab/.env.new
  echo "N8N_METRIC_WEBHOOK_URL=http://<TAILSCALE_IP>:5678/webhook/canary-metric-gate" >> /opt/deploy-lab/.env.new
  echo "METRIC_GATE_FAIL_CLOSED=1" >> /opt/deploy-lab/.env.new
  mv /opt/deploy-lab/.env.new /opt/deploy-lab/.env
  chmod 600 /opt/deploy-lab/.env
'
```

n8n owner 계정: 첫 기동 직후 Tailscale에서만 접속해 owner를 즉시 만든다 (basic-auth env는 n8n 1.x에서 무시됨). 기본은 `http://<TAILSCALE_IP>:5678` (Tailscale IP bind만). Tailscale Serve로 HTTPS를 쓰면 `https://<TAILSCALE_HOSTNAME>:8443` → `http://$TAILSCALE_IP:5678` 프록시 후 `.env`에 `N8N_PUBLIC_URL`·`N8N_HOST`·`N8N_PROTOCOL=https`·`N8N_PROXY_HOPS=1`을 넣고, canary용 `N8N_METRIC_WEBHOOK_URL`은 계속 `http://$TAILSCALE_IP:5678/webhook/...` 로 둔다.

Notion (선택):

```bash
sudo -u ghdeploy -H bash -c '
  umask 077
  read -rsp "NOTION_TOKEN: " NOTION_TOKEN; echo
  read -rsp "NOTION_DEPLOY_DB_ID: " NOTION_DEPLOY_DB_ID; echo
  printf "NOTION_TOKEN=%s\n" "$NOTION_TOKEN" >> /opt/deploy-lab/.env
  printf "NOTION_DEPLOY_DB_ID=%s\n" "$NOTION_DEPLOY_DB_ID" >> /opt/deploy-lab/.env
  chmod 600 /opt/deploy-lab/.env
'
```

Discord (`alerts.env` — 이미 있으면 유지):

```bash
sudo -u ghdeploy -H bash -c '
  umask 077
  test -f /opt/deploy-lab/alerts.env && exit 0
  install -m 600 /dev/null /opt/deploy-lab/alerts.env
  read -rsp "DISCORD_WEBHOOK_DOWN: " DISCORD_WEBHOOK_DOWN; echo
  read -rsp "DISCORD_WEBHOOK_TEMP: " DISCORD_WEBHOOK_TEMP; echo
  read -rsp "DISCORD_WEBHOOK_DISK: " DISCORD_WEBHOOK_DISK; echo
  printf "DISCORD_WEBHOOK_DOWN=%s\n" "$DISCORD_WEBHOOK_DOWN" >> /opt/deploy-lab/alerts.env
  printf "DISCORD_WEBHOOK_TEMP=%s\n" "$DISCORD_WEBHOOK_TEMP" >> /opt/deploy-lab/alerts.env
  printf "DISCORD_WEBHOOK_DISK=%s\n" "$DISCORD_WEBHOOK_DISK" >> /opt/deploy-lab/alerts.env
  chmod 600 /opt/deploy-lab/alerts.env
'
```

### 2) merge 후 홈서버에서

```bash
# runner workspace 또는 수동 checkout 후
export DEPLOY_ROOT=/opt/deploy-lab
bash deploy/scripts/sync.sh --repo-deploy "$PWD/deploy"
cd /opt/deploy-lab
set -a; source .env; set +a
docker compose --profile obs --profile n8n up -d
# 즉시 Tailscale에서 http://$TAILSCALE_IP:$N8N_PORT 접속 → owner 계정 생성
# (Serve HTTPS 설정 시 https://<TAILSCALE_HOSTNAME>:8443)
bash scripts/import-n8n-workflow.sh   # N8N_API_KEY 필요; 동명 워크플로는 update(+중복 삭제) 후 activate
# webhook production URL: /webhook/canary-metric-gate (Active 확인; activate 실패 시 UI에서 Active)
sudo cp systemd/deploy-lab-host-monitor.* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now deploy-lab-host-monitor.timer
```

### 3) Notion DB

1. Notion에서 데이터베이스 생성. 속성:
   - **Name** (title)
   - **Time** (date)
   - **SHA** (rich_text)
   - **Strategy** (select: `blue-green`, `canary`)
   - **Result** (select: `success`, `failure`)
   - **Rollback** (select: `yes`, `no`)
   - **Duration** (number)
2. Integration 생성 → DB에 Connect.
3. Internal Integration Token → `NOTION_TOKEN`, DB ID → `NOTION_DEPLOY_DB_ID`.

## Canary 실행

Actions → **canary** → Run workflow (`image_sha`, `steps`, `bake_seconds`).  
또는 **cd**에서 `strategy=canary`.

로컬 게이트(샘플 error/p95/분포) + n8n 메트릭 게이트가 단계마다 돈다. n8n unreachable 이고 `METRIC_GATE_FAIL_CLOSED=1`이면 롤백.

## 배포 / 롤백 요약

| 경로 | 트리거 | 동작 |
|------|--------|------|
| Blue-Green | `cd` (main CI / dispatch) | idle 100% |
| Canary | `canary` / `cd` strategy=canary | 10→50→100 + 게이트 |
| Rollback | `rollback` | previous 100% |

## 검증

```bash
source /opt/deploy-lab/.env
curl -fsS "http://${TAILSCALE_IP}:${HTTP_PORT}/healthz"
curl -fsS "http://${TAILSCALE_IP}:${HTTP_PORT}/metrics" | head
curl -fsS "http://${TAILSCALE_IP}:${PROMETHEUS_PORT:-9090}/-/ready"
```
