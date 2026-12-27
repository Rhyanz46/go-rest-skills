# APM and logging guide

> Optional phase. Start only when Phase 1–2 are complete and the business features work (see [instruction_order.md](instruction_order.md)), and only when the user asked for APM. Never invent an APM server or its credentials: ask for them.

What you already have without APM: [bootstrap-new-project.md](bootstrap-new-project.md) gives every request a `request_id`, one access-log line, and a `[5xx]` line with the original error. APM adds timing per layer, traces across services, and grouped errors. This guide uses the official Elastic agent. Do not write your own `TrackFunction` wrapper: the usual version drops the span's context, so spans never nest.

```
request
  |
  v
RequestID -> apmgin (transaction) -> TraceLabels -> AccessLog -> Recovery
                                                                    |
                                                                    v
                              controller -> use case (span) -> repository (SQL span)
                                                    |
                                                    +-> external service (HTTP span)
```

## Step 1 — Dependencies and configuration

```bash
go get go.elastic.co/apm/v2 go.elastic.co/apm/module/apmgin/v2 \
       go.elastic.co/apm/module/apmgormv2/v2 go.elastic.co/apm/module/apmhttp/v2
```

The agent reads its own `ELASTIC_APM_*` variables the first time the default tracer is used. `config.Load()` runs before that and loads `.env`, so nothing has to be copied into `config.APP`. Application code never calls `os.Getenv` for them.

Add to `.env.example`:

```bash
# Without ELASTIC_APM_ACTIVE=false the agent is on and sends to http://localhost:8200.
ELASTIC_APM_ACTIVE=false
ELASTIC_APM_SERVER_URL=
ELASTIC_APM_SECRET_TOKEN=
ELASTIC_APM_SERVICE_NAME=
ELASTIC_APM_ENVIRONMENT=
ELASTIC_APM_TRANSACTION_SAMPLE_RATE=
```

Leave `ELASTIC_APM_CAPTURE_BODY` off (the default): request bodies contain passwords and personal data. The agent does record the full URL, including the query string, so never accept secrets or personal data as query parameters.

## Step 2 — Middleware

```go
// pkg/http_middleware/trace_labels.go
package http_middleware

import (
	"github.com/<owner>/something-backend/pkg/common_utils"

	"github.com/gin-gonic/gin"
	"go.elastic.co/apm/v2"
)

// TraceLabels puts the request ID on the transaction, so a log line leads to its trace.
func TraceLabels(c *gin.Context) {
	ctx := c.Request.Context()
	if tx := apm.TransactionFromContext(ctx); tx != nil {
		tx.Context.SetLabel("request_id", common_utils.RequestIDFrom(ctx))
	}
	c.Next()
}
```

In `routes/routes.go` (import `go.elastic.co/apm/module/apmgin/v2`):

```go
r.Use(
	http_middleware.RequestID,
	apmgin.Middleware(r), // outside recovery, so it sees the final status of a panic
	http_middleware.TraceLabels,
	http_middleware.AccessLog,
	gin.CustomRecovery(common.HandlePanic),
)
```

The order matters. Placed *inside* the recovery, `apmgin` swallows the panic itself and the client gets a bare 500 without the envelope.

`apmgin` reports whatever is in `c.Errors`. Register the original error in the 5xx branch of `SendError` (`app/controller/common/response.go`), directly after the `log.Printf`:

```go
if err != nil {
	_ = c.Error(err) // returns its argument; apmgin reports everything in c.Errors
}
```

Panics go through `HandlePanic` → `SendError`, so they are covered too. 4xx responses are the caller's mistake and are not reported.

## Step 3 — Database

In `database/database.go`, swap the PostgreSQL dialector; nothing else changes:

```go
import apmpostgres "go.elastic.co/apm/module/apmgormv2/v2/driver/postgres"

d, err := gorm.Open(apmpostgres.Open(dsn.String()), gormConfig())
```

Every query then becomes a span, provided the repository uses `r.db.WithContext(ctx)` (rule #15). Do not add spans by hand in repositories. A row of identical SQL spans in one trace is an N+1 (rule #11).

## Step 4 — External services

Wrap the HTTP client once, where it is constructed, and inject it. Requests need the caller's context:

```go
client := apmhttp.WrapClient(&http.Client{Timeout: cfg.Timeout})

req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
if err != nil {
	return nil, fmt.Errorf("build request: %w", err)
}
resp, err := client.Do(req)
if err != nil {
	return nil, fmt.Errorf("call service: %w", err)
}
defer resp.Body.Close()
```

The wrapper also sends the trace headers, so a service with its own agent joins the same trace. The span ends when the body is read to the end or closed.

## Step 5 — Spans in use cases

HTTP, SQL and outgoing calls are already covered. Add a span only where the trace would otherwise have an unexplained gap: a computation, a batch, a step that combines several calls.

```go
func (u *reportsUseCase) Generate(ctx context.Context, ownerID uuid.UUID, req GenerateReportRequest) (*ReportResponse, int, error) {
	span, ctx := apm.StartSpan(ctx, "ReportsUseCase.Generate", "app")
	defer span.End()

	// Pass this ctx on. With the old one, child spans attach to the wrong parent.
	rows, total, code, err := u.deps.ReportsRepo.List(ctx, reports_repository.ReportFilter{OwnerUserID: &ownerID}, nil)
	if err != nil {
		if code >= http.StatusInternalServerError {
			span.Outcome = "failure"
		}
		return nil, code, common.RepositoryErrorToDomain(code, err)
	}
	span.Context.SetLabel("row_count", total)

	return transformToReportResponse(rows), http.StatusOK, nil
}
```

`StartSpan` is safe without an active transaction (tests, cron jobs): it returns a dropped span, never nil. A cron job or queue consumer that should be traced starts its own transaction with `apm.DefaultTracer().StartTransaction(name, "scheduled")`, ends it, and passes `apm.ContextWithTransaction(ctx, tx)` down.

| Do | Don't |
|---|---|
| Name spans `UserUseCase.Create` | Names containing IDs: every request becomes its own group |
| One span around a batch, with the size as a label | One span per item in a loop |
| Labels: counts, enum values, internal IDs | Labels: e-mail, phone, token, request body |
| Mark `Outcome = "failure"` for 5xx | Mark validation errors or 404 as failures |
| Trace meaningful steps | Getters, transforms, hot paths |

## Logging

- Log through the standard logger already in use, with the request ID: `log.Printf("request_id=%s ...", common_utils.RequestIDFrom(ctx))` (rule #18).
- Log an error once, where it is handled. `SendError` already logs 5xx, so a use case that returns the error does not log it as well.
- Never log passwords, tokens, e-mail addresses, request bodies or SQL values.
- To go from a log line to its trace, search the APM UI for `labels.request_id : "<id>"`.

## Checklist

- [ ] Phase 1–2 complete, and the user asked for APM
- [ ] `ELASTIC_APM_*` in `.env.example`, without real values
- [ ] `apmgin` sits after `RequestID` and before the recovery
- [ ] `SendError` registers 5xx errors with `c.Error`
- [ ] A request shows transaction → use case span → SQL span, correctly nested
- [ ] A forced panic returns the normal envelope and shows up as an error with status 5xx
- [ ] With `ELASTIC_APM_ACTIVE=false` the API behaves exactly the same
- [ ] No personal data in span names, labels or logs
