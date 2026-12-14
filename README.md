# EFICACIA — Backend

REST API for **EFICACIA**, an organizer for independent event planners. Built with Django and Django REST Framework, with PostgreSQL (Supabase) as the database. Users manage their own events, tasks and profile, with registration, token authentication and password recovery.

- **Frontend repository:** https://github.com/EFICACIA-PI1/EFICACIA_FRONTEND_PI1
- **Backend repository:** https://github.com/EFICACIA-PI1/EFICACIA_BACKEND_PI1

## Team

| Name | Role |
|---|---|
| Santiago Gualguán | Scrum Master |
| Norman Sánchez | DevOps |
| Martín Álvarez | DevOps |
| Brandon Lasprilla | Backend developer |
| Andrés Narváez | Frontend developer |
| Luis Santiago Arenas | Documentation |

## Deployment strategy: blue-green

We deploy the backend with a **blue-green** strategy on Render.

There are two identical backend services, **blue** and **green**. Only one of them receives users at any time. In front of them there is a small **router** (Caddy) with a fixed public URL. The router forwards all traffic to the active color.

```mermaid
flowchart LR
    U[Users / frontend] --> R[Router - fixed URL]
    R -->|active| B[Blue - current version]
    R -.idle.-> G[Green - new version]
    B --> DB[(PostgreSQL)]
    G --> DB
```

When a new version is ready:

1. It is deployed to the **idle** color. The active color keeps serving users the whole time.
2. The pipeline calls `/api/health/` on the idle color until it answers `ok`, with a working database and the expected commit.
3. Only then does the router switch the traffic to the new color.
4. The pipeline checks production again through the router. If that check fails, it switches back automatically.
5. The previous color keeps running the old version, so a rollback is just one more switch.

### Why blue-green

| Strategy | Why we chose it or not |
|---|---|
| **Blue-green** ✅ | No downtime: users stay on the current version until the new one passes its health check. Rollback takes one switch, because the old version is still running. It fits our setup of one service per color. |
| Canary | Canary sends a small share of users to the new version and compares results. We do not have enough users to make that comparison meaningful. |
| Rolling | Rolling replaces many servers one by one. We run a single instance per color, so there is nothing to roll. |

**Database:** both colors share the same PostgreSQL database. During a switch, the old and the new version run against the same schema, so every migration must be **backward compatible** with the previous version (for example, add a column first and remove the old one in a later release).

## CI/CD pipeline

All workflows are in [`.github/workflows/`](.github/workflows/).

```mermaid
flowchart LR
    PR[Pull request to main] --> CI[CI: checks, migrations, tests, SonarCloud]
    CI -->|fails| X[Merge blocked]
    CI -->|passes| M[Merge to main]
    M --> CI2[CI on main]
    CI2 -->|passes| CD[Blue-green deploy]
    CD --> H{Health check<br/>of idle color}
    H -->|fails| K[Traffic stays<br/>on current color]
    H -->|ok| S[Router switches traffic]
    S --> V{Production check}
    V -->|fails| RB[Automatic rollback]
    V -->|ok| L[New version live]
```

| Workflow | Trigger | What it does |
|---|---|---|
| `sonarcloud.yml` — *SonarCloud analysis* | Every push and pull request to `main` or `develop` | Django system checks, checks there are no pending migrations, runs the tests with coverage (minimum 60 %) and sends the report to SonarCloud. A failing run blocks the merge. |
| `deploy-blue-green.yml` — *CD - Blue-Green backend* | When CI finishes **green** after a push to `main` (or manually, with a commit) | Runs `scripts/blue_green.sh deploy`: deploys to the idle color, checks its health, switches the router and verifies production. |
| `rollback.yml` — *Rollback backend* | Manual | Sends the traffic back to the other color, which still runs the previous version. |
| `monitor.yml` — *Monitoreo backend* | Every hour (and manually) | Checks `/api/health/` on the router, blue and green. If production does not answer, the job fails and GitHub sends an email. |

Each run writes a summary table in the GitHub Actions page: active color before and after, commit, and the result of each check.

### Pieces of the blue-green setup

- [`scripts/blue_green.sh`](scripts/blue_green.sh) — deploy, switch, status and active-color commands. It talks to the Render API.
- [`router/`](router/) — Caddy router. `GET /router/status` returns the active color. Every other request goes to the active backend.
- GitHub secrets: `RENDER_API_KEY`, `RENDER_SERVICE_ID_BLUE`, `RENDER_SERVICE_ID_GREEN`, `RENDER_SERVICE_ID_ROUTER`, `SONAR_TOKEN`.
- GitHub variables: `BLUE_URL`, `GREEN_URL`, `ROUTER_URL`.

### Rolling back

1. In GitHub, open **Actions → Rollback backend (Blue-Green) → Run workflow**.
2. Leave `target` as `auto` (or choose `blue` / `green`).
3. The workflow checks that the target color is healthy, switches the router and verifies production.

### Health endpoint

`GET /api/health/` checks the service and its database and reports the deployed commit:

```json
{ "status": "ok", "database": "ok", "commit": "13a5c7f..." }
```

If the database does not answer, it returns `503` with `"status": "error"`. The pipeline and the monitor rely on this endpoint.

## Requirements

- Python 3.12+
- A reachable PostgreSQL database (the project uses Supabase)

## Run locally

```bash
cd backend

# 1. Virtual environment
python3 -m venv venv
source venv/bin/activate

# 2. Dependencies
pip install -r requirements.txt

# 3. Environment variables: create backend/.env with
#    SECRET_KEY=any-key-for-development
#    DEBUG=True
#    DATABASE_URL=postgresql://user:password@host:port/database
#    CORS_ALLOWED_ORIGINS=http://localhost:5173
#    FRONTEND_URL=http://localhost:5173 (optional; password recovery link)

# 4. Migrations
python manage.py migrate

# 5. Demo data (one planner, one event and three sample subtasks)
python manage.py seed_demo

# 6. Start the server
python manage.py runserver
```

The API runs at `http://127.0.0.1:8000/api/` and the Django admin at `http://127.0.0.1:8000/admin/` (create a user with `python manage.py createsuperuser`).

## Tests

```bash
cd backend
python -m pytest
```

The suite uses `pytest-django` with `config.test_settings` (SQLite) and requires at least **60 % coverage** (`--cov-fail-under=60` in `pytest.ini`). The report is written to `coverage.xml` and SonarCloud reads it in CI.

## API documentation

Generated automatically by drf-spectacular from the real serializers and views:

- Swagger UI: `/api/docs/`
- ReDoc: `/api/redoc/`
- Raw OpenAPI schema: `/api/schema/`

## Authentication

Protected routes expect `Authorization: Token <token>`. Each user only sees their own events and tasks. `POST /api/auth/register/` creates the account and returns a token.

The password recovery email is printed in the terminal by default. To send real email, set `EMAIL_BACKEND=django.core.mail.backends.smtp.EmailBackend`, `EMAIL_HOST`, `EMAIL_PORT`, `EMAIL_HOST_USER`, `EMAIL_HOST_PASSWORD`, `EMAIL_USE_TLS` / `EMAIL_USE_SSL` and `DEFAULT_FROM_EMAIL`.

## Endpoints

All responses are JSON. Validation errors return `400` with `{field: [messages]}`. Missing resources return `404` with `{"detail": "..."}`.

| Method | Route | Description |
|---|---|---|
| GET | `/api/health/` | Service, database and deployed commit |
| POST | `/api/auth/register/` | Create user, profile and token |
| POST | `/api/auth/login/` | Log in with username and password |
| GET/PATCH | `/api/auth/me/` | Read and edit the current profile |
| POST | `/api/auth/change-password/` | Change password and rotate the token |
| POST | `/api/auth/password-reset/` | Request a recovery link by email |
| POST | `/api/auth/password-reset/confirm/` | Confirm the change with `uid` and `token` |
| POST | `/api/auth/logout/` | Invalidate the current token |
| GET | `/api/hoy/` | Overdue, today's and upcoming tasks of the user |
| GET | `/api/events/` | List the user's events |
| POST | `/api/events/` | Create an event |
| GET | `/api/events/<id>/` | Event detail, including its `tasks` |
| GET | `/api/events/progress/` | Overall task progress of the user |
| PUT/PATCH | `/api/events/<id>/` | Edit an event |
| DELETE | `/api/events/<id>/` | Delete an event |
| GET | `/api/events/<id>/tasks/` | List the tasks and subtasks of an event |
| POST | `/api/events/<id>/tasks/` | Create a task or subtask |
| GET | `/api/tasks/<id>/` | Task detail |
| PUT/PATCH | `/api/tasks/<id>/` | Edit a task |
| DELETE | `/api/tasks/<id>/` | Delete a task |

### Event fields

`name`, `event_type` (`boda` / `social` / `corporativo` / `cumpleanos` / `otro`), `client_contact`, `event_date` (ISO 8601) and `location`. All are required.

### Task fields

`name`, `due_date`, `estimated_hours` (> 0), `description` (optional) and `note` (optional). `type` is `"task"` (default) or `"subtask"`; a subtask needs `parent`, the id of a `"task"` in the same event. `state` (`pendiente` / `hecha` / `pospuesta`) and `event` are set by the server. When a task becomes `hecha`, the server fills `done_at`.

Each event includes `progress` as `{hechas, total, porcentaje}`, counting all its tasks and subtasks. `/api/events/progress/` returns the same object for all the user's events.
