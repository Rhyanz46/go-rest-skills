# Project Architecture

The big picture: which layers exist, who may depend on whom, and what each one is responsible for. Details for `app/` are in [`app_package.md`](app_package.md); start-up and wiring are in [`main_and_routes_guide.md`](main_and_routes_guide.md).

## Contents

1. [Layers](#layers)
2. [Dependency rules](#dependency-rules)
3. [Directory layout](#directory-layout)
4. [Request and response flow](#request-and-response-flow)
5. [Why models in each layer](#why-models-in-each-layer)
6. [External services](#external-services)
7. [Security](#security)
8. [Database](#database)
9. [API conventions](#api-conventions)
10. [Deployment](#deployment)
11. [Observability](#observability)

## Layers

```
+---------------------------------------------------------------+
| routes/ + pkg/http_middleware                                 |
| which URL reaches which handler; request ID, access log, auth |
+-------------------------------+-------------------------------+
                                v
+---------------------------------------------------------------+
| app/controller        HTTP in, HTTP out                       |
| validate input, call one use case, send the envelope          |
+-------------------------------+-------------------------------+
                                v
+---------------------------------------------------------------+
| app/use_case          business rules                          |
| ownership, computed values, coordination                      |
+---------------+-------------------------------+---------------+
                v                               v
+-------------------------------+ +-----------------------------+
| app/repository                | | services/  (only if needed) |
| queries, filters, mapping     | | clients for external APIs   |
+---------------+---------------+ +-----------------------------+
                v
+-------------------------------+
| database/ + database/schemas  |
+-------------------------------+
```

| Layer | Responsible for | Not its job |
|---|---|---|
| Controller | parsing and validating input, status codes, response DTOs | business rules, queries |
| Use case | business rules, authorization on data, transactions across steps, calling external services | HTTP types, GORM types |
| Repository | queries, filters, mapping from schema to repository model | business decisions |
| Service | talking to one external API behind an interface | business decisions |

## Dependency rules

1. **One direction.** Controller → use case → repository. Never back, never skipping a layer (rule #4).
2. **Callers hold interfaces.** Each package defines the interface it implements, and callers use that interface rather than the concrete struct (rule #6).
3. **Own models per layer**, converted at the boundary.
4. **Dependencies are passed in** through a constructor with a `...Dependencies` struct. No package-level lookups inside a layer.
5. **Status code and error last** in every method below the controller (rule #5).

## Directory layout

```
something-backend/
├── main.go                  # load config, connect, wire, serve
├── config/config.go         # environment -> config.APP
├── routes/routes.go         # middleware, route groups
├── app/
│   ├── controller/
│   ├── use_case/
│   └── repository/
├── database/
│   ├── database.go          # connection, AutoMigrate
│   └── schemas/             # GORM structs
├── pkg/
│   ├── common_utils/        # request ID in context
│   ├── http_middleware/     # RequestID, AccessLog, the project's auth middleware
│   └── paginate_utils/
├── services/                # optional: one package per external API
└── scripts/lint-arch.sh     # architecture lint
```

## Request and response flow

```
HTTP request
   |  middleware: request ID, access log, recovery, auth
   v
controller DTO  --map_validator-->  use case request  -->  repository filter/data  -->  SQL
                                                                                         |
HTTP response  <--  controller DTO  <--  domain response  <--  repository model  <-------+
```

A failure travels the same way back as `(status, error)`. `common.SendError` turns it into the response: 4xx messages reach the client, 5xx details go to the log only.

## Why models in each layer

- A renamed column does not change the API, and a renamed JSON key does not change a query.
- Each struct carries one kind of tag: `gorm` in schemas, `json` in controller DTOs, none in between.
- Fields that must not leave the server, such as a password hash, are left out by construction: they are simply not in the DTO.
- Each layer can be tested with its own small structs.

## External services

One package per external API under `services/<name>_service/`, with an interface, its own request and response models, and the same `(result, status, error)` signature. For example, object storage:

```go
type StorageService interface {
	Upload(ctx context.Context, key string, body io.Reader) (int, error)
	Download(ctx context.Context, key string) (io.ReadCloser, int, error)
	Delete(ctx context.Context, key string) (int, error)
}
```

- The use case receives the interface in its dependencies struct.
- Address and credentials come from `config`, never from constants.
- Every call has a timeout, checks the status code and closes the response body.
- Upstream failures become 502/504 with a wrapped error; the client only sees the sanitized 5xx.
- For several items, use a batch endpoint, not a call per item in a loop (rule #11).

## Security

- **Authentication** runs as middleware on a route group. Public routes are registered on a separate group, so a new route is protected unless someone deliberately puts it elsewhere.
- **Authorization on data** happens in the use case: the owner is part of the repository filter.
- **Input**: `map_validator` rules, a maximum length on every string, closed types for sort order and enums.
- **Secrets** come from the environment. A missing one stops the start-up; there are no default passwords.
- **Swagger** is off unless both credentials are configured (rule #22).
- **Passwords** are hashed with bcrypt or argon2id; tokens and passwords are never logged.
- **Rate limits** go on login and other expensive or guessable endpoints.
- **CORS** lists the allowed origins from config; no wildcard together with credentials.

## Database

- PostgreSQL in deployments; SQLite for local work and tests.
- One connection pool, created in `database.InitDatabase` and passed to `repository.NewRepositories`.
- Times are stored and returned in UTC (rule #13).
- Every reference to another table has a delete policy (rule #23).
- Index the columns used by filters and ordering.
- `AutoMigrate` adds tables and columns. It does not drop, rename or backfill: use versioned migration files for those, and for any table that is large in production.

## API conventions

- Path segments, path parameters and query parameters are `kebab-case`; JSON keys are `snake_case` (rule #17).
- `GET` reads, `POST` creates, `PUT`/`PATCH` updates, `DELETE` removes.
- Lists take `?page=` and `?page-size=`.

Every response uses the same envelope:

```json
{ "success": true, "data": { "id": 1 }, "request_id": "..." }
```

```json
{ "success": false, "message": "not found", "request_id": "..." }
```

Pick one path prefix (`/api` or `/api/v1`) at the start of the project and keep it.

## Deployment

- Multi-stage image: build with the Go version from `go.mod`, run in a minimal image as a non-root user.
- Configuration through environment variables, secrets through the platform's secret store.
- Pin image tags; `latest` makes a rollback impossible to reason about.
- `main.go` stops accepting requests on SIGTERM and lets running ones finish. The platform's grace period must be longer than `shutdownTimeout`.
- With more than one replica, run migrations as a separate step instead of in every instance at start-up.

## Observability

- `X-Request-Id` is accepted or generated at the edge, returned in the response, and present in every log line (rule #18).
- The access log records method, path, status and latency. SQL values are not logged.
- APM and structured logging come after the core features work: see [`apm_and_log_guide.md`](apm_and_log_guide.md).
