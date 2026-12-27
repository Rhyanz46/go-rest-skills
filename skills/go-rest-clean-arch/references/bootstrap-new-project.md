# Bootstrap a New Go REST Project

This file is the **zero-to-running** recipe for starting a brand-new Go REST backend that adopts `go-rest-clean-arch` from day one. Follow these steps in order; each step compiles before moving to the next (Stop-and-Wait, rule #2).

The output is a project that:
- Has `CLAUDE.md` pinning a specific skill version (no in-repo `ai_instruction/`).
- Has all the shared utilities (`pkg/paginate_utils/`, `app/use_case/common/`, `app/controller/common/`, `app/repository/common/`) that the skill assumes.
- Compiles with **no features yet** — ready for the first feature, which you add via `feature-recipe.md`.

---

## Step 0 — Prerequisites

- Go ≥ 1.22 installed, plus a C compiler (the SQLite driver uses cgo).
- Git configured locally with the right author for commits.
- Decide on a module path: `github.com/<owner>/<repo-name>` (e.g. `github.com/rhyanz46/something-backend`).
- Decide which version of the skill to pin. Recommended: the latest tag. Look it up instead of guessing:

  ```bash
  git ls-remote --tags --refs --sort=-v:refname https://github.com/Rhyanz46/go-rest-skills 'v*' | head -1
  ```

  Wherever this guide says `<tag>`, put that version.

---

## Step 1 — Initialise the repo

```bash
mkdir something-backend && cd something-backend
git init
go mod init github.com/<owner>/something-backend
```

Add `.gitignore`:

```gitignore
# Binaries
/main
*.exe

# Local data
/data/
*.db

# Editor / OS
.vscode/
.idea/
.DS_Store

# Env
.env
!.env.example
```

---

## Step 2 — Pull in the canonical dependencies

> **⚠️ Verify before copy-paste**: Module paths upstream sometimes get renamed/moved. Before running these commands, sanity-check the path on [pkg.go.dev](https://pkg.go.dev/) — search the package and confirm the import path matches. If `go get` returns `module ... not found`, the path almost certainly changed upstream; do not bypass with `-insecure` or similar — fix the path.

```bash
go get github.com/gin-gonic/gin
go get gorm.io/gorm
go get gorm.io/driver/postgres
go get gorm.io/driver/sqlite
go get github.com/google/uuid
go get github.com/joho/godotenv
go get github.com/Rhyanz46/go-map-validator/map_validator
```

Swagger and `golang.org/x/sync/errgroup` come later, with the first feature that needs them.

---

## Step 3 — Create the directory skeleton

```bash
mkdir -p \
  config \
  database/schemas \
  pkg/paginate_utils \
  pkg/http_middleware \
  pkg/common_utils \
  app/controller/common \
  app/use_case/common \
  app/repository/common \
  routes
```

Go ignores directories without `.go` files; Step 4 fills them. SQLite's `data/` directory is created at start-up.

---

## Step 4 — Drop in the shared utilities

These packages are **prerequisites** for the skill's hard rules. Without them, rule #10 (reuse `pkg/`), rule #17 (REST surface naming via `SendError`/`SendSuccess`), and rule #18 (request_id propagation + 5xx sanitization) are impossible to satisfy.

### `pkg/paginate_utils/`

```go
// pkg/paginate_utils/models.go
package paginate_utils

const (
    DefaultPage  = 1
    DefaultLimit = 20
    MaxLimit     = 100
)

type PaginateData struct {
    Page  int
    Limit int
}

// Normalized returns a copy with page and limit forced into the allowed range.
func (p PaginateData) Normalized() PaginateData {
    if p.Page < 1 {
        p.Page = DefaultPage
    }
    if p.Limit < 1 {
        p.Limit = DefaultLimit
    }
    if p.Limit > MaxLimit {
        p.Limit = MaxLimit
    }
    return p
}

type Pagination struct {
    Page       int   `json:"page"`
    Limit      int   `json:"limit"`
    Total      int64 `json:"total"`
    TotalPages int64 `json:"total_pages"`
    HasNext    bool  `json:"has_next"`
    HasPrev    bool  `json:"has_prev"`
}

func NewPagination(p *PaginateData, total int64) *Pagination {
    if p == nil {
        return nil
    }
    n := p.Normalized()
    limit := int64(n.Limit)
    pages := (total + limit - 1) / limit
    return &Pagination{
        Page:       n.Page,
        Limit:      n.Limit,
        Total:      total,
        TotalPages: pages,
        HasNext:    int64(n.Page) < pages,
        HasPrev:    n.Page > 1,
    }
}
```

```go
// pkg/paginate_utils/gorm.go
package paginate_utils

import "gorm.io/gorm"

// Paginate is a GORM scope. A nil PaginateData means "no pagination".
func Paginate(p *PaginateData) func(db *gorm.DB) *gorm.DB {
    return func(db *gorm.DB) *gorm.DB {
        if p == nil {
            return db
        }
        n := p.Normalized()
        return db.Offset((n.Page - 1) * n.Limit).Limit(n.Limit)
    }
}
```

### `app/use_case/common/`

```go
// app/use_case/common/error_mapper.go
package common

import (
    "errors"
    "fmt"
)

// RepositoryErrorToDomain is the one place to translate repository errors
// into domain errors. It passes them through until a project needs more.
func RepositoryErrorToDomain(statusCode int, err error) error {
    return err
}

func NewValidationError(msg string) error { return errors.New(msg) }

func NewDomainError(code, msg string) error { return fmt.Errorf("%s: %s", code, msg) }

// WrapError keeps the original error reachable through errors.Is / errors.As.
func WrapError(err error, code, msg string) error {
    return fmt.Errorf("%s: %s: %w", code, msg, err)
}
```

```go
// app/use_case/common/timezone.go
package common

import (
    "time"
    _ "time/tzdata" // embeds the zone database, so slim containers work too
)

const DefaultTimezone = "Asia/Jakarta"

// LoadLocationOrDefault falls back to DefaultTimezone, and to UTC if even that
// cannot be loaded. It never returns a nil location. The returned name says which
// zone is in use: compare it with tz when the caller must know about a fallback.
func LoadLocationOrDefault(tz string) (*time.Location, string) {
    if tz != "" {
        if loc, err := time.LoadLocation(tz); err == nil {
            return loc, tz
        }
    }
    loc, err := time.LoadLocation(DefaultTimezone)
    if err != nil {
        return time.UTC, time.UTC.String()
    }
    return loc, DefaultTimezone
}

func ReinterpretDateInTZ(date time.Time, loc *time.Location) time.Time {
    return time.Date(date.Year(), date.Month(), date.Day(), 0, 0, 0, 0, loc)
}

func StartOfDayInTZ(t time.Time, loc *time.Location) time.Time {
    return ReinterpretDateInTZ(t.In(loc), loc)
}

func EndOfDayInTZ(t time.Time, loc *time.Location) time.Time {
    d := t.In(loc)
    return time.Date(d.Year(), d.Month(), d.Day(), 23, 59, 59, int(time.Second-time.Nanosecond), loc)
}
```

### `pkg/common_utils/request_context.go`

The request_id key + helpers used by every layer to read the current request ID from `context.Context` (rule #18 part a). Lives in `pkg/common_utils/` so use_case/repository can import it without pulling gin.

```go
// pkg/common_utils/request_context.go
package common_utils

import "context"

type ctxKey string

const RequestIDKey ctxKey = "request_id"

func WithRequestID(ctx context.Context, id string) context.Context {
    return context.WithValue(ctx, RequestIDKey, id)
}

// RequestIDFrom returns "" when the context carries no request ID.
func RequestIDFrom(ctx context.Context) string {
    id, ok := ctx.Value(RequestIDKey).(string)
    if !ok {
        return ""
    }
    return id
}
```

### `pkg/http_middleware/request_id.go`

Generates or accepts an `X-Request-ID`, propagates it into `gin.Context` AND `context.Context`, echoes it in the response header. Wire this **before** any other middleware (auth, logging, etc.) so logs from middleware errors still carry the ID.

```go
// pkg/http_middleware/request_id.go
package http_middleware

import (
    "regexp"

    "github.com/<owner>/something-backend/pkg/common_utils"

    "github.com/gin-gonic/gin"
    "github.com/google/uuid"
)

const requestIDHeader = "X-Request-ID"

// The value comes from the client and ends up in logs, so spaces, quotes and
// "=" are refused: they could forge log fields.
var validRequestID = regexp.MustCompile(`^[A-Za-z0-9._-]{1,128}$`)

func RequestID(c *gin.Context) {
    id := c.GetHeader(requestIDHeader)
    if !validRequestID.MatchString(id) {
        id = uuid.NewString()
    }

    c.Header(requestIDHeader, id)
    c.Set("request_id", id)
    c.Request = c.Request.WithContext(common_utils.WithRequestID(c.Request.Context(), id))

    c.Next()
}
```

### `pkg/http_middleware/access_log.go`

```go
// pkg/http_middleware/access_log.go
package http_middleware

import (
    "log"
    "time"

    "github.com/gin-gonic/gin"
)

// AccessLog logs the path without its query string: query values can be personal data.
func AccessLog(c *gin.Context) {
    start := time.Now()
    path := c.Request.URL.Path

    c.Next()

    log.Printf("request_id=%s method=%s path=%q status=%d latency=%s",
        c.GetString("request_id"), c.Request.Method, path, c.Writer.Status(), time.Since(start))
}
```

### `app/controller/common/response.go`

`SendError` is the single chokepoint for error responses. It does the **5xx sanitization** automatically (rule #18 part b) and **logs the original error** with the request ID (part c). Controllers never call `c.JSON(...)` for errors directly.

```go
// app/controller/common/response.go
package common

import (
    "errors"
    "fmt"
    "log"
    "net/http"

    "github.com/gin-gonic/gin"
    "github.com/google/uuid"
)

type SuccessResponse struct {
    Success   bool        `json:"success"`
    Message   string      `json:"message,omitempty"`
    Data      interface{} `json:"data,omitempty"`
    RequestID string      `json:"request_id,omitempty"`
}

type ErrorResponse struct {
    Success   bool   `json:"success"`
    Message   string `json:"message"`
    RequestID string `json:"request_id,omitempty"`
}

const CtxKeyUserID = "user_id"

func SendSuccess(c *gin.Context, statusCode int, data interface{}) {
    c.JSON(statusCode, SuccessResponse{
        Success: true, Data: data, RequestID: c.GetString("request_id"),
    })
}

// SendError converts a (statusCode, err) pair into a sanitized HTTP response.
// For 5xx the original err is logged and never sent to the client; the client
// gets a generic message + request_id so support can grep logs by ID. For 4xx
// the err.Error() is surfaced — it's meant for the caller.
func SendError(c *gin.Context, statusCode int, err error) {
    requestID := c.GetString("request_id")

    if statusCode >= http.StatusInternalServerError {
        log.Printf("[5xx] request_id=%s method=%s path=%q user_id=%v err=%v",
            requestID, c.Request.Method, c.Request.URL.Path, c.Value(CtxKeyUserID), err)
        c.JSON(statusCode, ErrorResponse{
            Success: false, Message: "internal server error", RequestID: requestID,
        })
        return
    }

    msg := "request failed"
    if err != nil {
        msg = err.Error()
    }
    c.JSON(statusCode, ErrorResponse{
        Success: false, Message: msg, RequestID: requestID,
    })
}

// HandlePanic is the callback for gin.CustomRecovery: a panic gets the same
// sanitized envelope as any other 5xx.
func HandlePanic(c *gin.Context, recovered any) {
    SendError(c, http.StatusInternalServerError, fmt.Errorf("panic: %v", recovered))
    c.Abort()
}

// GetUserIDFromContext returns the authenticated user's ID as set by the auth
// middleware. An error means the request must be answered with 401.
func GetUserIDFromContext(c *gin.Context) (uuid.UUID, error) {
    switch id := c.Value(CtxKeyUserID).(type) {
    case uuid.UUID:
        return id, nil
    case string:
        parsed, err := uuid.Parse(id)
        if err != nil {
            return uuid.Nil, errors.New("unauthenticated")
        }
        return parsed, nil
    default:
        return uuid.Nil, errors.New("unauthenticated")
    }
}
```

### `app/controller/common/pagination.go`

```go
// app/controller/common/pagination.go
package common

import (
    "errors"

    "github.com/<owner>/something-backend/pkg/paginate_utils"

    "github.com/gin-gonic/gin"
)

type paginationQuery struct {
    Page     int `form:"page"`
    PageSize int `form:"page-size"`
}

// GetPaginate reads ?page= and ?page-size=. Missing or out-of-range numbers are
// normalized by paginate_utils; anything that is not a number is an error (400).
func GetPaginate(c *gin.Context) (*paginate_utils.PaginateData, error) {
    var q paginationQuery
    if err := c.ShouldBindQuery(&q); err != nil {
        return nil, errors.New("page and page-size must be numbers")
    }
    p := paginate_utils.PaginateData{Page: q.Page, Limit: q.PageSize}.Normalized()
    return &p, nil
}
```

### `app/repository/common/error_helpers.go`

```go
// app/repository/common/error_helpers.go
package common

import (
    "errors"
    "net/http"

    "gorm.io/gorm"
)

func HandleGORMError(err error) (int, error) {
    if err == nil {
        return http.StatusOK, nil
    }
    if errors.Is(err, gorm.ErrRecordNotFound) {
        return http.StatusNotFound, errors.New("not found")
    }
    return http.StatusInternalServerError, err
}
```

Compile check:

```bash
go build ./...
```

Do not run `go mod tidy` yet: nothing imports the database drivers or `map_validator` so far, so it would remove what Step 2 added.

If this passes, the prerequisite layer is healthy.

---

## Step 5 — Configuration and database

Everything that differs per environment (addresses, credentials, paths) comes from the environment. The code holds no fallback values: a missing variable stops the start-up with its name in the error.

```go
// config/config.go
package config

import (
    "fmt"
    "os"
    "strings"
)

type RestConfig struct {
    Addr            string
    SwaggerUser     string // optional: Swagger stays off unless both are set (rule #22)
    SwaggerPassword string
}

type DatabaseConfig struct {
    SQLitePath string // used when Host is empty
    Host       string
    Port       string
    User       string
    Password   string
    Name       string
    SSLMode    string
}

type AppConfig struct {
    Rest     RestConfig
    Database DatabaseConfig
}

// APP is filled once by Load and only read afterwards.
var APP AppConfig

// Load reads the environment into APP. There are no fallback values: a missing
// variable stops the start-up and is named in the error.
func Load() error {
    var missing []string
    required := func(key string) string {
        value := os.Getenv(key)
        if value == "" {
            missing = append(missing, key)
        }
        return value
    }

    cfg := AppConfig{
        Rest: RestConfig{
            Addr:            required("REST_ADDR"),
            SwaggerUser:     os.Getenv("SWAGGER_USER"),
            SwaggerPassword: os.Getenv("SWAGGER_PASSWORD"),
        },
    }
    if host := os.Getenv("DB_HOST"); host != "" {
        cfg.Database = DatabaseConfig{
            Host:     host,
            Port:     required("DB_PORT"),
            User:     required("DB_USER"),
            Password: required("DB_PASSWORD"),
            Name:     required("DB_NAME"),
            SSLMode:  required("DB_SSLMODE"),
        }
    } else {
        cfg.Database.SQLitePath = required("SQLITE_PATH")
    }

    if len(missing) > 0 {
        return fmt.Errorf("missing environment variables: %s", strings.Join(missing, ", "))
    }
    APP = cfg
    return nil
}
```

Commit an `.env.example` that names every variable, and keep the real `.env` out of git:

```bash
# Copy to .env for local work. .env is gitignored; never commit real values.
REST_ADDR=127.0.0.1:7281

# Local development: SQLite. Used only when DB_HOST is empty.
SQLITE_PATH=data/app.db

# PostgreSQL: set all of these.
DB_HOST=
DB_PORT=
DB_USER=
DB_PASSWORD=
DB_NAME=
DB_SSLMODE=

# Swagger UI stays off unless both are set (rule #22).
SWAGGER_USER=
SWAGGER_PASSWORD=
```

```go
// database/database.go
package database

import (
    "errors"
    "fmt"
    "log"
    "net"
    "net/url"
    "os"
    "path/filepath"
    "time"

    "github.com/<owner>/something-backend/config"

    "gorm.io/driver/postgres"
    "gorm.io/driver/sqlite"
    "gorm.io/gorm"
    "gorm.io/gorm/logger"
)

const (
    dataDirPerm        = 0o750
    slowQueryThreshold = 200 * time.Millisecond
)

var DB *gorm.DB

func InitDatabase(cfg config.DatabaseConfig) error {
    if cfg.Host == "" {
        return openSQLite(cfg.SQLitePath)
    }
    return openPostgres(cfg)
}

func gormConfig() *gorm.Config {
    return &gorm.Config{
        // CreatedAt / UpdatedAt in UTC (rule #13).
        NowFunc: func() time.Time { return time.Now().UTC() },
        Logger: logger.New(log.Default(), logger.Config{
            SlowThreshold:             slowQueryThreshold,
            LogLevel:                  logger.Warn,
            IgnoreRecordNotFoundError: true, // an expected 404, not an error
            ParameterizedQueries:      true, // keep query values (personal data) out of the logs
        }),
    }
}

func openSQLite(path string) error {
    if err := os.MkdirAll(filepath.Dir(path), dataDirPerm); err != nil {
        return fmt.Errorf("create sqlite directory: %w", err)
    }
    // SQLite ignores foreign keys unless asked, which would hide cascade bugs (rule #23).
    d, err := gorm.Open(sqlite.Open(path+"?_foreign_keys=on"), gormConfig())
    if err != nil {
        return fmt.Errorf("open sqlite: %w", err)
    }
    DB = d
    log.Println("✅ SQLite initialised")
    return nil
}

func openPostgres(cfg config.DatabaseConfig) error {
    // url.URL escapes special characters in the password.
    dsn := url.URL{
        Scheme:   "postgres",
        User:     url.UserPassword(cfg.User, cfg.Password),
        Host:     net.JoinHostPort(cfg.Host, cfg.Port),
        Path:     cfg.Name,
        RawQuery: url.Values{"sslmode": {cfg.SSLMode}}.Encode(),
    }
    d, err := gorm.Open(postgres.Open(dsn.String()), gormConfig())
    if err != nil {
        return fmt.Errorf("open postgres: %w", err)
    }
    DB = d
    log.Println("✅ PostgreSQL initialised")
    return nil
}

func GetDB() *gorm.DB { return DB }

func AutoMigrate() error {
    if DB == nil {
        return errors.New("database not initialized")
    }
    log.Println("🔄 Running database migrations...")
    models := []interface{}{
        // schemas registered here as features are added
    }
    if err := DB.AutoMigrate(models...); err != nil {
        return fmt.Errorf("auto migrate: %w", err)
    }
    log.Println("✅ Migrations complete")
    return nil
}
```

---

## Step 6 — Empty central wiring

These three files must compile **before** any feature exists. They just have empty structs.

```go
// app/repository/repositories.go
package repository

import (
    "context"

    "gorm.io/gorm"
)

type Repositories struct {
    // features added here
}

func NewRepositories(db *gorm.DB) *Repositories {
    conn := &databaseConnection{db: db}
    _ = conn // remove once the first repository takes it as its DB dependency
    return &Repositories{}
}

type databaseConnection struct{ db *gorm.DB }

func (d *databaseConnection) WithContext(ctx context.Context) *gorm.DB {
    return d.db.WithContext(ctx)
}
```

```go
// app/use_case/use_cases.go
package use_case

import "github.com/<owner>/something-backend/app/repository"

type UseCases struct {
    // features added here
}

func NewUseCase(repos *repository.Repositories) *UseCases {
    return &UseCases{}
}
```

```go
// app/controller/controllers.go
package controller

import "github.com/<owner>/something-backend/app/use_case"

type Controllers struct {
    // features added here
}

func NewControllers(useCases *use_case.UseCases) *Controllers {
    return &Controllers{}
}
```

---

## Step 7 — Routes scaffolding

`http_middleware.RequestID` must run **first**, before any other middleware, so every log line (including from auth-middleware errors) carries the ID.

```go
// routes/routes.go
package routes

import (
    "github.com/<owner>/something-backend/app/controller"
    "github.com/<owner>/something-backend/app/controller/common"
    "github.com/<owner>/something-backend/pkg/http_middleware"

    "github.com/gin-gonic/gin"
)

type RouterDependencies struct {
    Controllers *controller.Controllers
}

func SetupRoutes(deps *RouterDependencies) *gin.Engine {
    // gin.New, not gin.Default: Default installs its own logger and recovery
    // before RequestID gets a chance to run.
    r := gin.New()
    r.Use(
        http_middleware.RequestID, // first, so everything below can log the ID
        http_middleware.AccessLog,
        gin.CustomRecovery(common.HandlePanic),
    )

    setupAuthenticatedRoutes(r, deps.Controllers)
    return r
}

func setupAuthenticatedRoutes(r *gin.Engine, ctrls *controller.Controllers) {
    authGroup := r.Group("")
    // Wire this before the first feature route. Until then GetUserIDFromContext
    // finds no user and handlers answer 401.
    // authGroup.Use(http_middleware.JWTAuthentication)
    _ = authGroup
}
```

Swagger is deliberately absent. When handlers have annotations, add the gated `setupSwagger` from `swagger_annotation_guide.md` (rules #14 and #22); its two credentials are already in `config.APP.Rest`.

---

## Step 8 — `main.go`

```go
// main.go
package main

import (
    "context"
    "errors"
    "io/fs"
    "log"
    "net/http"
    "os/signal"
    "syscall"
    "time"

    "github.com/<owner>/something-backend/app/controller"
    "github.com/<owner>/something-backend/app/repository"
    "github.com/<owner>/something-backend/app/use_case"
    "github.com/<owner>/something-backend/config"
    "github.com/<owner>/something-backend/database"
    "github.com/<owner>/something-backend/routes"

    "github.com/joho/godotenv"
)

const (
    readHeaderTimeout = 10 * time.Second
    shutdownTimeout   = 30 * time.Second
)

func main() {
    // .env is optional (real deployments set the environment); a broken one is not.
    if err := godotenv.Load(); err != nil && !errors.Is(err, fs.ErrNotExist) {
        log.Fatalf("read .env: %v", err)
    }
    if err := config.Load(); err != nil {
        log.Fatal(err)
    }
    if err := database.InitDatabase(config.APP.Database); err != nil {
        log.Fatal(err)
    }
    if err := database.AutoMigrate(); err != nil {
        log.Fatal(err)
    }

    repos := repository.NewRepositories(database.GetDB())
    useCases := use_case.NewUseCase(repos)
    controllers := controller.NewControllers(useCases)
    router := routes.SetupRoutes(&routes.RouterDependencies{Controllers: controllers})

    server := &http.Server{
        Addr:              config.APP.Rest.Addr,
        Handler:           router,
        ReadHeaderTimeout: readHeaderTimeout,
    }

    stop, cancelStop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
    defer cancelStop()

    go func() {
        log.Printf("Server running on %s", server.Addr)
        if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
            log.Fatal(err)
        }
    }()

    <-stop.Done()

    ctx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
    defer cancel()
    if err := server.Shutdown(ctx); err != nil {
        log.Printf("shutdown did not finish cleanly: %v", err)
    }
}
```

Compile + run:

```bash
cp .env.example .env
go mod tidy && go build ./... && go run main.go
# expect: "✅ SQLite initialised" + "✅ Migrations complete" + "Server running on <REST_ADDR>"
```

`go mod tidy` drops `map_validator` until something imports it. The first feature brings it back: run `go mod tidy` again after adding its `rules.go`.

---

## Step 9 — Adopt the skill via `CLAUDE.md`

```markdown
# something-backend — AI working notes

## Doctrine

This project follows **`go-rest-clean-arch@<tag>`** — a Go REST Clean Architecture playbook published as a Claude Code plugin.

- Source: <https://github.com/Rhyanz46/go-rest-skills>
- Skill name: `rhyanz46:go-rest-clean-arch`
- Pinned version: **`<tag>`** (bump deliberately after reviewing the diff)

The skill carries the canonical rules. Read its `SKILL.md` (installed locally via `/plugin install rhyanz46@go-rest-skills`, or fetched from the repo above at the pinned tag) before doing non-trivial work in this codebase.

There is no in-repo `ai_instruction/`. All doctrine lives in the skill.

## Project-specific overrides

(Add notes here only when this repo deviates from the canonical playbook.)

— none yet —

## Updating the doctrine

Doctrine changes flow through the skill repo. To bump:
1. Review the skill repo diff between the pinned and target tag.
2. Update `Pinned version` above.
3. Refresh installed plugin:
   ```
   /plugin marketplace update go-rest-skills
   /plugin uninstall rhyanz46@go-rest-skills
   /plugin install rhyanz46@go-rest-skills
   /reload-plugins
   ```
```

---

## Step 10 — Drop in the lint script

Copy the lint at the pinned tag into the repo and commit it, so local runs and CI use the same reviewed version:

```bash
mkdir -p scripts
curl -fsSL -o scripts/lint-arch.sh https://raw.githubusercontent.com/Rhyanz46/go-rest-skills/<tag>/tools/lint.sh
```

```makefile
# Makefile
.PHONY: lint-arch
lint-arch:
	@bash scripts/lint-arch.sh
```

Do not pipe `curl` straight into `bash` from the Makefile: when the download fails, `bash` runs an empty script and exits 0, so CI goes green without checking anything. Refresh the file whenever you bump the pinned tag.

Run once now to confirm a clean baseline:

```bash
make lint-arch
# expected: ✅ all clean (no features yet, but the script must pass)
```

Wire into CI (GitHub Actions example):

```yaml
# .github/workflows/lint.yml
name: Architecture lint
on: [push, pull_request]
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: make lint-arch
```

---

## Step 11 — First commit

```bash
git add .
git commit --author="<Name> <email>" -m "Bootstrap project on go-rest-clean-arch@<tag>"
```

---

## Verification checklist

- [ ] `go build ./...` passes with no warnings.
- [ ] `go run main.go` starts the server and migrates the DB.
- [ ] `make lint-arch` exits 0.
- [ ] `CLAUDE.md` exists at repo root and pins a specific skill version.
- [ ] **No `ai_instruction/` directory** in the repo.
- [ ] All shared utility packages exist (`pkg/paginate_utils/`, `pkg/common_utils/request_context.go`, `pkg/http_middleware/request_id.go`, `app/use_case/common/`, `app/controller/common/`, `app/repository/common/`).
- [ ] Starting without the required variables stops with an error that names them.
- [ ] `RequestID` middleware wired in `routes/routes.go` **before** any other middleware.
- [ ] Hitting any endpoint with `curl -i ...` returns an `X-Request-ID` response header (rule #18 verification).
- [ ] Three central structs (`Repositories`, `UseCases`, `Controllers`) compile empty.

If every box is checked, the project is ready for the first feature — open `feature-recipe.md` and follow it.

---

## What you do NOT do at bootstrap time

- Do **not** create example/demo features. Empty wiring is the goal.
- Do **not** copy `ai_instruction/` from another project. The skill is the source.
- Do **not** add Swagger annotations yet (rule #14 — only after handlers exist).
- Do **not** add APM/OTel yet (rule #15 — Phase 3.2 after core works).
- Do **not** invent a custom `Pagination` struct — use the one in `pkg/paginate_utils/`.
- Do **not** invent a custom error type — use the helpers in `app/use_case/common/`.

The skill enforces what NOT to do; this recipe enforces the same at bootstrap time.
