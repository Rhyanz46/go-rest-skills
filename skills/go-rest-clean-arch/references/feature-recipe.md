# Feature Recipe — End-to-End Walkthrough

This file is the **concrete, file-by-file recipe** for adding a new feature in this Clean Architecture style. Read this when SKILL.md says "follow the layer order" and you need to know which file goes where, how the central wiring fits together, and how to handle the awkward bits (ownership filters, computed filters that depend on the user's timezone, datetime input validation).

The example feature throughout this doc is **`reminders`** — a CRUD feature where each row has `id`, `owner_user_id`, `title`, `due_at`, `created_at`, `updated_at`, with a list endpoint that supports pagination plus a computed filter `?status=upcoming|past|today` derived from `due_at`.

> **Every Go block below compiles against the project from `bootstrap-new-project.md`.** Replace `github.com/<owner>/something-backend` with your module path. If the codebase already has a feature, mirror its shape.

---

## 1. Canonical file layout per layer

```
database/
  schemas/
    reminder.go                 ← GORM model + table name + indexes

app/
  repository/
    reminders_repository/
      models.go                 ← domain-level structs returned to the use_case
      filters.go                ← <Entity>Filter struct + applyXFilters helper
      interfaces.go             ← RemindersRepository interface + RepositoryDependencies
      repository.go             ← concrete methods (GetOne / Create / Update / Delete / List / Count)

  use_case/
    reminders_use_case/
      interfaces.go             ← RemindersUseCase interface + UseCaseDependencies + request/response models
      usecase.go                ← method bodies (orchestration, business rules)
      validation.go             ← validateXRequest helpers (called from usecase.go)
      transform.go              ← repo.Reminder → domain.ReminderResponse mapping

  controller/
    reminders_controller/
      models.go                 ← HTTP request/response structs (json tags only, NO binding tags)
      rules.go                  ← *Rules vars built with map_validator.BuildRoles()
      interfaces.go             ← RemindersController interface + ControllerDependencies
      transform.go              ← use_case response → HTTP response mapping
      controller.go             ← gin handlers + Swagger annotations
```

Filenames are **exact**, not suggestions. A new feature that calls its repo file `repo.go` instead of `repository.go` violates the convention even if the code works.

---

## 2. Schema — `database/schemas/reminder.go`

```go
// database/schemas/reminder.go
package schemas

import (
    "time"

    "github.com/google/uuid"
)

type Reminder struct {
    ID          uint      `gorm:"primaryKey"`
    OwnerUserID uuid.UUID `gorm:"type:uuid;not null;index"`
    Title       string    `gorm:"not null"`
    DueAt       time.Time `gorm:"not null;index"`
    CreatedAt   time.Time `gorm:"autoCreateTime"`
    UpdatedAt   time.Time `gorm:"autoUpdateTime"`
}

func (Reminder) TableName() string { return "reminders" }
```

Then **register the schema in `database/database.go`'s `AutoMigrate()` function**:

```go
// database/database.go
func AutoMigrate() error {
    // ...
    models := []interface{}{
        // ... existing schemas ...
        &schemas.Reminder{},      // ← add at the bottom (or in a logical group)
    }
    // ... unchanged ...
}
```

**There is no separate migration file.** GORM's `AutoMigrate` runs on every server start and is idempotent. This is intentional in this project — if you need a non-additive change (rename column, drop column), do it as an explicit `db.Exec("ALTER TABLE ...")` block above the `AutoMigrate` call, gated by an `IF NOT EXISTS` / `IF EXISTS` check.

---

## 3. Repository layer

### `app/repository/reminders_repository/models.go`

```go
// app/repository/reminders_repository/models.go
package reminders_repository

import (
    "time"

    "github.com/<owner>/something-backend/database/schemas"

    "github.com/google/uuid"
)

type Reminder struct {
    ID          uint
    OwnerUserID uuid.UUID
    Title       string
    DueAt       time.Time
    CreatedAt   time.Time
    UpdatedAt   time.Time
}

type CreateReminderRequest struct {
    OwnerUserID uuid.UUID
    Title       string
    DueAt       time.Time
}

type UpdateReminderRequest struct {
    Title *string
    DueAt *time.Time
}

// schema → domain transform stays inside the repo package
func transformFromSchema(s schemas.Reminder) Reminder {
    return Reminder{
        ID: s.ID, OwnerUserID: s.OwnerUserID, Title: s.Title, DueAt: s.DueAt,
        CreatedAt: s.CreatedAt, UpdatedAt: s.UpdatedAt,
    }
}
```

### `app/repository/reminders_repository/filters.go`

```go
// app/repository/reminders_repository/filters.go
package reminders_repository

import (
    "time"

    "github.com/google/uuid"
    "gorm.io/gorm"
)

// ReminderOrder is a closed set. ORDER BY cannot be parameterised, so a free
// string that reaches it from a request would be SQL injection.
type ReminderOrder string

const (
    OrderByDueAtAsc  ReminderOrder = "due_at ASC, id ASC"
    OrderByDueAtDesc ReminderOrder = "due_at DESC, id DESC"
)

type ReminderFilter struct {
    Id          *uint
    Ids         []uint // nil = no filter; empty = match nothing
    OwnerUserID *uuid.UUID
    DueAtFrom   *time.Time // inclusive
    DueAtTo     *time.Time // exclusive
    OrderBy     ReminderOrder
}

// Times are compared in UTC: SQLite stores them as text, so mixed offsets would
// sort wrongly.
func applyReminderFilters(q *gorm.DB, f ReminderFilter) *gorm.DB {
    if f.Id != nil {
        q = q.Where("id = ?", *f.Id)
    }
    if f.Ids != nil {
        q = q.Where("id IN ?", f.Ids)
    }
    if f.OwnerUserID != nil {
        q = q.Where("owner_user_id = ?", *f.OwnerUserID)
    }
    if f.DueAtFrom != nil {
        q = q.Where("due_at >= ?", f.DueAtFrom.UTC())
    }
    if f.DueAtTo != nil {
        q = q.Where("due_at < ?", f.DueAtTo.UTC())
    }
    return q
}
```

**The repo never knows about `?status=upcoming`.** It only knows about concrete date ranges. The translation happens in the use_case.

### `app/repository/reminders_repository/interfaces.go`

```go
// app/repository/reminders_repository/interfaces.go
package reminders_repository

import (
    "context"

    "github.com/<owner>/something-backend/pkg/paginate_utils"

    "gorm.io/gorm"
)

type RemindersRepository interface {
    GetOne(ctx context.Context, filter ReminderFilter) (*Reminder, int, error)
    Create(ctx context.Context, data CreateReminderRequest) (*Reminder, int, error)
    Update(ctx context.Context, filter ReminderFilter, data UpdateReminderRequest) (*Reminder, int, error)
    Delete(ctx context.Context, filter ReminderFilter) (int, error)
    List(ctx context.Context, filter ReminderFilter, paginate *paginate_utils.PaginateData) ([]Reminder, int64, int, error)
    Count(ctx context.Context, filter ReminderFilter) (int64, int, error)
}

type RepositoryDependencies struct {
    DB interface {
        WithContext(ctx context.Context) *gorm.DB
    }
}

type remindersRepository struct{ deps RepositoryDependencies }

func NewRemindersRepository(deps RepositoryDependencies) RemindersRepository {
    return &remindersRepository{deps: deps}
}
```

`List` and `Count` return the total as an extra value. The status code and the error are always the last two (rule #5).

### `app/repository/reminders_repository/repository.go`

```go
// app/repository/reminders_repository/repository.go
package reminders_repository

import (
    "context"
    "net/http"

    "github.com/<owner>/something-backend/app/repository/common"
    "github.com/<owner>/something-backend/database/schemas"
    "github.com/<owner>/something-backend/pkg/paginate_utils"

    "gorm.io/gorm"
)

// query always starts from the caller's ctx, so cancellation and tracing work.
func (r *remindersRepository) query(ctx context.Context, filter ReminderFilter) *gorm.DB {
    return applyReminderFilters(r.deps.DB.WithContext(ctx).Model(&schemas.Reminder{}), filter)
}

func (r *remindersRepository) GetOne(ctx context.Context, filter ReminderFilter) (*Reminder, int, error) {
    var row schemas.Reminder
    if err := r.query(ctx, filter).First(&row).Error; err != nil {
        code, mapped := common.HandleGORMError(err)
        return nil, code, mapped
    }
    reminder := transformFromSchema(row)
    return &reminder, http.StatusOK, nil
}

func (r *remindersRepository) Create(ctx context.Context, data CreateReminderRequest) (*Reminder, int, error) {
    row := schemas.Reminder{OwnerUserID: data.OwnerUserID, Title: data.Title, DueAt: data.DueAt.UTC()}
    if err := r.deps.DB.WithContext(ctx).Create(&row).Error; err != nil {
        code, mapped := common.HandleGORMError(err)
        return nil, code, mapped
    }
    reminder := transformFromSchema(row)
    return &reminder, http.StatusCreated, nil
}

func (r *remindersRepository) Update(ctx context.Context, filter ReminderFilter, data UpdateReminderRequest) (*Reminder, int, error) {
    changes := map[string]interface{}{}
    if data.Title != nil {
        changes["title"] = *data.Title
    }
    if data.DueAt != nil {
        changes["due_at"] = data.DueAt.UTC()
    }
    if len(changes) > 0 {
        if err := r.query(ctx, filter).Updates(changes).Error; err != nil {
            code, mapped := common.HandleGORMError(err)
            return nil, code, mapped
        }
    }
    return r.GetOne(ctx, filter) // 404 when the filter matched nothing
}

func (r *remindersRepository) Delete(ctx context.Context, filter ReminderFilter) (int, error) {
    result := r.query(ctx, filter).Delete(&schemas.Reminder{})
    if result.Error != nil {
        return common.HandleGORMError(result.Error)
    }
    if result.RowsAffected == 0 {
        return common.HandleGORMError(gorm.ErrRecordNotFound)
    }
    return http.StatusOK, nil
}

func (r *remindersRepository) List(ctx context.Context, filter ReminderFilter, paginate *paginate_utils.PaginateData) ([]Reminder, int64, int, error) {
    total, code, err := r.Count(ctx, filter)
    if err != nil {
        return nil, 0, code, err
    }

    order := filter.OrderBy
    if order == "" {
        order = OrderByDueAtAsc // pages are only stable with a fixed order
    }
    var rows []schemas.Reminder
    if err := r.query(ctx, filter).Order(string(order)).Scopes(paginate_utils.Paginate(paginate)).Find(&rows).Error; err != nil {
        code, mapped := common.HandleGORMError(err)
        return nil, 0, code, mapped
    }
    reminders := make([]Reminder, len(rows))
    for i, row := range rows {
        reminders[i] = transformFromSchema(row)
    }
    return reminders, total, http.StatusOK, nil
}

func (r *remindersRepository) Count(ctx context.Context, filter ReminderFilter) (int64, int, error) {
    var total int64
    if err := r.query(ctx, filter).Count(&total).Error; err != nil {
        code, mapped := common.HandleGORMError(err)
        return 0, code, mapped
    }
    return total, http.StatusOK, nil
}
```

---

## 4. Use case layer

### Ownership filter — auth from controller, never `GetAuthClaim` here (rule #7)

The controller pulls `userID` from the JWT context once and passes it as an explicit parameter. **The use_case never touches `*gin.Context` or `auth_utils.GetAuthClaim`.**

```go
// app/use_case/reminders_use_case/interfaces.go
package reminders_use_case

import (
    "context"
    "time"

    "github.com/<owner>/something-backend/app/repository/reminders_repository"
    "github.com/<owner>/something-backend/pkg/paginate_utils"

    "github.com/google/uuid"
)

type RemindersUseCase interface {
    List(ctx context.Context, ownerID uuid.UUID, req ListRemindersRequest, paginate *paginate_utils.PaginateData) (*ReminderListResponse, int, error)
    Get(ctx context.Context, ownerID uuid.UUID, id uint) (*ReminderResponse, int, error)
    Create(ctx context.Context, ownerID uuid.UUID, req CreateReminderRequest) (*ReminderResponse, int, error)
    Update(ctx context.Context, ownerID uuid.UUID, id uint, req UpdateReminderRequest) (*ReminderResponse, int, error)
    Delete(ctx context.Context, ownerID uuid.UUID, id uint) (int, error)
}

type UseCaseDependencies struct {
    RemindersRepo reminders_repository.RemindersRepository
}

type remindersUseCase struct{ deps UseCaseDependencies }

func NewRemindersUseCase(deps UseCaseDependencies) RemindersUseCase {
    return &remindersUseCase{deps: deps}
}

const (
    StatusUpcoming = "upcoming"
    StatusPast     = "past"
    StatusToday    = "today" // filter only: "today" depends on the user's timezone
)

type ListRemindersRequest struct {
    Status   string // "" = all
    Timezone string // IANA name; only used by StatusToday
}

type CreateReminderRequest struct {
    Title string
    DueAt time.Time
}

type UpdateReminderRequest struct {
    Title *string
    DueAt *time.Time
}

// Domain-level: no GORM tags, no JSON tags (rule #6).
type ReminderResponse struct {
    ID        uint
    Title     string
    DueAt     time.Time
    Status    string // computed: StatusUpcoming | StatusPast
    CreatedAt time.Time
    UpdatedAt time.Time
}

type ReminderListResponse struct {
    Items      []ReminderResponse
    Pagination *paginate_utils.Pagination
}
```

Every method takes `ownerID uuid.UUID` explicitly. Implementations forward it to the repo filter as `OwnerUserID: &ownerID`.

### Computed filter `?status=` — translation lives in the use_case

```go
// app/use_case/reminders_use_case/usecase.go
package reminders_use_case

import (
    "context"
    "net/http"
    "time"

    "github.com/<owner>/something-backend/app/repository/reminders_repository"
    "github.com/<owner>/something-backend/app/use_case/common"
    "github.com/<owner>/something-backend/pkg/paginate_utils"

    "github.com/google/uuid"
)

func (u *remindersUseCase) List(ctx context.Context, ownerID uuid.UUID, req ListRemindersRequest, paginate *paginate_utils.PaginateData) (*ReminderListResponse, int, error) {
    now := time.Now()
    filter := reminders_repository.ReminderFilter{OwnerUserID: &ownerID}

    switch req.Status {
    case "":
        // no status filter
    case StatusUpcoming:
        filter.DueAtFrom = &now
    case StatusPast:
        filter.DueAtTo = &now
    case StatusToday:
        loc, tz := common.LoadLocationOrDefault(req.Timezone)
        if req.Timezone != "" && tz != req.Timezone {
            return nil, http.StatusBadRequest, common.NewValidationError("timezone is not a known IANA name")
        }
        start := common.StartOfDayInTZ(now, loc)
        end := start.AddDate(0, 0, 1)
        filter.DueAtFrom, filter.DueAtTo = &start, &end
    default:
        return nil, http.StatusBadRequest, common.NewValidationError("status must be 'upcoming', 'past' or 'today'")
    }

    items, total, code, err := u.deps.RemindersRepo.List(ctx, filter, paginate)
    if err != nil {
        return nil, code, common.RepositoryErrorToDomain(code, err)
    }
    return transformToListResponse(items, paginate, total, now), http.StatusOK, nil
}

func (u *remindersUseCase) Get(ctx context.Context, ownerID uuid.UUID, id uint) (*ReminderResponse, int, error) {
    item, code, err := u.deps.RemindersRepo.GetOne(ctx, ownedReminder(ownerID, id))
    if err != nil {
        return nil, code, common.RepositoryErrorToDomain(code, err)
    }
    resp := transformToReminderResponse(*item, time.Now())
    return &resp, code, nil
}

func (u *remindersUseCase) Create(ctx context.Context, ownerID uuid.UUID, req CreateReminderRequest) (*ReminderResponse, int, error) {
    item, code, err := u.deps.RemindersRepo.Create(ctx, reminders_repository.CreateReminderRequest{
        OwnerUserID: ownerID, Title: req.Title, DueAt: req.DueAt,
    })
    if err != nil {
        return nil, code, common.RepositoryErrorToDomain(code, err)
    }
    resp := transformToReminderResponse(*item, time.Now())
    return &resp, code, nil
}

func (u *remindersUseCase) Update(ctx context.Context, ownerID uuid.UUID, id uint, req UpdateReminderRequest) (*ReminderResponse, int, error) {
    if err := validateUpdateRequest(req); err != nil {
        return nil, http.StatusBadRequest, err
    }
    item, code, err := u.deps.RemindersRepo.Update(ctx, ownedReminder(ownerID, id), reminders_repository.UpdateReminderRequest{
        Title: req.Title, DueAt: req.DueAt,
    })
    if err != nil {
        return nil, code, common.RepositoryErrorToDomain(code, err)
    }
    resp := transformToReminderResponse(*item, time.Now())
    return &resp, code, nil
}

func (u *remindersUseCase) Delete(ctx context.Context, ownerID uuid.UUID, id uint) (int, error) {
    code, err := u.deps.RemindersRepo.Delete(ctx, ownedReminder(ownerID, id))
    return code, common.RepositoryErrorToDomain(code, err)
}

// ownedReminder always filters on the owner as well: another user's ID gives 404.
func ownedReminder(ownerID uuid.UUID, id uint) reminders_repository.ReminderFilter {
    return reminders_repository.ReminderFilter{Id: &id, OwnerUserID: &ownerID}
}
```

Three things to notice:

1. The use_case **owns the translation**. The repo only sees concrete instants.
2. `upcoming` and `past` compare two instants, so no timezone is involved. Only `today` needs one, because "today" starts at a different instant for each user. Here the client sends it; if your project stores a timezone per user, pass that value in instead.
3. **Never call `time.LoadLocation` directly** — always go through `common.LoadLocationOrDefault` (rule #10).

```go
// app/use_case/reminders_use_case/validation.go
package reminders_use_case

import "github.com/<owner>/something-backend/app/use_case/common"

// Shape checks (type, length, format) live in the controller's rules.go.
// Only rules about the request as a whole belong here.
func validateUpdateRequest(req UpdateReminderRequest) error {
    if req.Title == nil && req.DueAt == nil {
        return common.NewValidationError("nothing to update")
    }
    return nil
}
```

### Computed response field — derive at the use_case transform, mirror in controller

```go
// app/use_case/reminders_use_case/transform.go
package reminders_use_case

import (
    "time"

    "github.com/<owner>/something-backend/app/repository/reminders_repository"
    "github.com/<owner>/something-backend/pkg/paginate_utils"
)

func transformToReminderResponse(item reminders_repository.Reminder, now time.Time) ReminderResponse {
    status := StatusUpcoming
    if item.DueAt.Before(now) {
        status = StatusPast
    }
    return ReminderResponse{
        ID: item.ID, Title: item.Title, DueAt: item.DueAt, Status: status,
        CreatedAt: item.CreatedAt, UpdatedAt: item.UpdatedAt,
    }
}

func transformToListResponse(items []reminders_repository.Reminder, paginate *paginate_utils.PaginateData, total int64, now time.Time) *ReminderListResponse {
    out := make([]ReminderResponse, len(items)) // never nil, so JSON shows [] and not null
    for i, item := range items {
        out[i] = transformToReminderResponse(item, now)
    }
    return &ReminderListResponse{Items: out, Pagination: paginate_utils.NewPagination(paginate, total)}
}
```

`now` is read once per request and passed in. Anything else the items share (a user setting, a lookup) is fetched once in the use_case and passed in the same way: a query inside the loop is N+1 (rule #11). Times leave the API in UTC (rule #13).

---

## 5. Controller layer

### `models.go` — HTTP DTOs, no binding tags

```go
// app/controller/reminders_controller/models.go
package reminders_controller

import (
    "time"

    "github.com/<owner>/something-backend/pkg/paginate_utils"
)

type CreateReminderRequest struct {
    Title string    `json:"title"`
    DueAt time.Time `json:"due_at"`
}

type UpdateReminderRequest struct {
    Title *string    `json:"title,omitempty"`
    DueAt *time.Time `json:"due_at,omitempty"`
}

type ReminderResponse struct {
    ID        uint      `json:"id"`
    Title     string    `json:"title"`
    DueAt     time.Time `json:"due_at"`
    Status    string    `json:"status"`
    CreatedAt time.Time `json:"created_at"`
    UpdatedAt time.Time `json:"updated_at"`
}

type ReminderListResponse struct {
    Items      []ReminderResponse         `json:"items"`
    Pagination *paginate_utils.Pagination `json:"pagination,omitempty"`
}
```

> **Datetime validation note**: `map_validator` (checked at v0.0.48) has no `Time()` constructor. Validate the string in `rules.go` with `Str().Regex(...)` and declare the DTO field as `time.Time`: `ValidateJSON` decodes into it, and an impossible date such as `2020-13-41` comes back as an error (400). No second `time.Parse` is needed.

### `transform.go` — domain response to HTTP response

The use_case structs carry no JSON tags (rule #6). Sending them directly would put `DueAt` instead of `due_at` on the wire.

```go
// app/controller/reminders_controller/transform.go
package reminders_controller

import "github.com/<owner>/something-backend/app/use_case/reminders_use_case"

func transformReminder(r reminders_use_case.ReminderResponse) ReminderResponse {
    return ReminderResponse{
        ID: r.ID, Title: r.Title, DueAt: r.DueAt, Status: r.Status,
        CreatedAt: r.CreatedAt, UpdatedAt: r.UpdatedAt,
    }
}

func transformReminderList(l reminders_use_case.ReminderListResponse) ReminderListResponse {
    items := make([]ReminderResponse, len(l.Items))
    for i, item := range l.Items {
        items[i] = transformReminder(item)
    }
    return ReminderListResponse{Items: items, Pagination: l.Pagination}
}
```

### `rules.go` — single source of validation truth

```go
// app/controller/reminders_controller/rules.go
package reminders_controller

import "github.com/Rhyanz46/go-map-validator/map_validator"

const (
    maxTitleLength = 255
    iso8601        = `^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$`
)

var CreateReminderRules = map_validator.BuildRoles().
    SetRule("title", map_validator.Str().WithMin(1).WithMax(maxTitleLength)).
    SetRule("due_at", map_validator.Str().Regex(iso8601))

var UpdateReminderRules = map_validator.BuildRoles().
    SetRule("title", map_validator.Str().WithMin(1).WithMax(maxTitleLength).Nullable()).
    SetRule("due_at", map_validator.Str().Regex(iso8601).Nullable())
```

### `interfaces.go`

```go
// app/controller/reminders_controller/interfaces.go
package reminders_controller

import (
    "github.com/<owner>/something-backend/app/use_case/reminders_use_case"

    "github.com/gin-gonic/gin"
)

type RemindersController interface {
    List(c *gin.Context)
    Get(c *gin.Context)
    Create(c *gin.Context)
    Update(c *gin.Context)
    Delete(c *gin.Context)
}

type ControllerDependencies struct {
    RemindersUseCase reminders_use_case.RemindersUseCase
}

type remindersController struct{ deps ControllerDependencies }

func NewRemindersController(deps ControllerDependencies) RemindersController {
    return &remindersController{deps: deps}
}
```

### `controller.go` — canonical handler shape

Every error path goes through `common.SendError`, which sanitizes 5xx and logs with `request_id` (rule #18). Every success goes through `common.SendSuccess` (rule #10). **Never call `c.JSON(...)` directly.**

```go
// app/controller/reminders_controller/controller.go
package reminders_controller

import (
    "errors"
    "net/http"
    "strconv"

    "github.com/<owner>/something-backend/app/controller/common"
    "github.com/<owner>/something-backend/app/use_case/reminders_use_case"

    "github.com/Rhyanz46/go-map-validator/map_validator"
    "github.com/gin-gonic/gin"
)

// @Summary      Create reminder
// @Tags         Reminders
// @Accept       json
// @Produce      json
// @Security     BearerAuth
// @Param        body body CreateReminderRequest true "Reminder payload"
// @Success      201 {object} common.SuccessResponse{data=ReminderResponse}
// @Failure      400 {object} common.ErrorResponse
// @Failure      401 {object} common.ErrorResponse
// @Failure      500 {object} common.ErrorResponse
// @Router       /api/reminders [post]
func (ctrl *remindersController) Create(c *gin.Context) {
    ownerID, err := common.GetUserIDFromContext(c)
    if err != nil {
        common.SendError(c, http.StatusUnauthorized, err)
        return
    }
    req, err := map_validator.ValidateJSON[CreateReminderRequest](c.Request, CreateReminderRules)
    if err != nil {
        common.SendError(c, http.StatusBadRequest, err)
        return
    }

    resp, code, err := ctrl.deps.RemindersUseCase.Create(c.Request.Context(), ownerID, reminders_use_case.CreateReminderRequest{
        Title: req.Title, DueAt: req.DueAt,
    })
    if err != nil {
        common.SendError(c, code, err) // 4xx → err.Error(); 5xx → generic message, real err logged
        return
    }
    common.SendSuccess(c, code, transformReminder(*resp))
}

// @Summary      List reminders
// @Tags         Reminders
// @Produce      json
// @Security     BearerAuth
// @Param        status    query string false "Filter" Enums(upcoming, past, today)
// @Param        timezone  query string false "IANA timezone, used by status=today"
// @Param        page      query int    false "Page number"
// @Param        page-size query int    false "Items per page"
// @Success      200 {object} common.SuccessResponse{data=ReminderListResponse}
// @Failure      400 {object} common.ErrorResponse
// @Failure      401 {object} common.ErrorResponse
// @Failure      500 {object} common.ErrorResponse
// @Router       /api/reminders [get]
func (ctrl *remindersController) List(c *gin.Context) {
    ownerID, err := common.GetUserIDFromContext(c)
    if err != nil {
        common.SendError(c, http.StatusUnauthorized, err)
        return
    }
    paginate, err := common.GetPaginate(c)
    if err != nil {
        common.SendError(c, http.StatusBadRequest, err)
        return
    }

    resp, code, err := ctrl.deps.RemindersUseCase.List(c.Request.Context(), ownerID, reminders_use_case.ListRemindersRequest{
        Status: c.Query("status"), Timezone: c.Query("timezone"),
    }, paginate)
    if err != nil {
        common.SendError(c, code, err)
        return
    }
    common.SendSuccess(c, code, transformReminderList(*resp))
}

// Swagger annotations for the remaining handlers follow the same shape.

func (ctrl *remindersController) Get(c *gin.Context) {
    ownerID, err := common.GetUserIDFromContext(c)
    if err != nil {
        common.SendError(c, http.StatusUnauthorized, err)
        return
    }
    id, err := reminderID(c)
    if err != nil {
        common.SendError(c, http.StatusBadRequest, err)
        return
    }

    resp, code, err := ctrl.deps.RemindersUseCase.Get(c.Request.Context(), ownerID, id)
    if err != nil {
        common.SendError(c, code, err)
        return
    }
    common.SendSuccess(c, code, transformReminder(*resp))
}

func (ctrl *remindersController) Update(c *gin.Context) {
    ownerID, err := common.GetUserIDFromContext(c)
    if err != nil {
        common.SendError(c, http.StatusUnauthorized, err)
        return
    }
    id, err := reminderID(c)
    if err != nil {
        common.SendError(c, http.StatusBadRequest, err)
        return
    }
    req, err := map_validator.ValidateJSON[UpdateReminderRequest](c.Request, UpdateReminderRules)
    if err != nil {
        common.SendError(c, http.StatusBadRequest, err)
        return
    }

    resp, code, err := ctrl.deps.RemindersUseCase.Update(c.Request.Context(), ownerID, id, reminders_use_case.UpdateReminderRequest{
        Title: req.Title, DueAt: req.DueAt,
    })
    if err != nil {
        common.SendError(c, code, err)
        return
    }
    common.SendSuccess(c, code, transformReminder(*resp))
}

func (ctrl *remindersController) Delete(c *gin.Context) {
    ownerID, err := common.GetUserIDFromContext(c)
    if err != nil {
        common.SendError(c, http.StatusUnauthorized, err)
        return
    }
    id, err := reminderID(c)
    if err != nil {
        common.SendError(c, http.StatusBadRequest, err)
        return
    }

    code, err := ctrl.deps.RemindersUseCase.Delete(c.Request.Context(), ownerID, id)
    if err != nil {
        common.SendError(c, code, err)
        return
    }
    common.SendSuccess(c, code, nil)
}

func reminderID(c *gin.Context) (uint, error) {
    id, err := strconv.ParseUint(c.Param("id"), 10, strconv.IntSize)
    if err != nil {
        return 0, errors.New("id must be a positive number")
    }
    return uint(id), nil
}
```

The pattern is always: extract `userID` → validate request → call use_case with the trio `(c.Request.Context(), ownerID, request)` → forward `(result, statusCode, error)` to `common.SendError` / `common.SendSuccess`. The handler never decides 4xx vs 5xx messaging — `SendError` does that based on the status code.

---

## 6. Central wiring — three structs to update

Adding a new feature touches **three constructor files**, in this order:

1. **`app/repository/repositories.go`** — add field + factory call
   ```go
   type Repositories struct {
       // ... existing ...
       Reminders reminders_repository.RemindersRepository
   }
   func NewRepositories(db *gorm.DB) *Repositories {
       // ...
       return &Repositories{
           // ... existing ...
           Reminders: reminders_repository.NewRemindersRepository(reminders_repository.RepositoryDependencies{DB: conn}),
       }
   }
   ```

2. **`app/use_case/use_cases.go`** — same shape
   ```go
   type UseCases struct {
       // ... existing ...
       Reminders reminders_use_case.RemindersUseCase
   }
   func NewUseCase(repos *repository.Repositories) *UseCases {
       // ...
       return &UseCases{
           // ... existing ...
           Reminders: reminders_use_case.NewRemindersUseCase(reminders_use_case.UseCaseDependencies{
               RemindersRepo: repos.Reminders,
           }),
       }
   }
   ```

3. **`app/controller/controllers.go`** — same shape
   ```go
   type Controllers struct {
       // ... existing ...
       Reminders reminders_controller.RemindersController
   }
   func NewControllers(useCases *use_case.UseCases) *Controllers {
       // ...
       return &Controllers{
           // ... existing ...
           Reminders: reminders_controller.NewRemindersController(reminders_controller.ControllerDependencies{
               RemindersUseCase: useCases.Reminders,
           }),
       }
   }
   ```

Compile after each step. If `repositories.go` doesn't compile, do not move to use_cases.go — Stop-and-Wait (rule #2).

---

## 7. Routes — `routes/routes.go`

Add a setup function, then call it from `setupAuthenticatedRoutes`:

```go
// routes/routes.go
func setupAuthenticatedRoutes(r *gin.Engine, ctrls *controller.Controllers) {
    authGroup := r.Group("")
    authGroup.Use(http_middleware.JWTAuthentication)   // must set common.CtxKeyUserID; provided by your project

    // ... existing ...
    setupReminderRoutes(authGroup, ctrls.Reminders)   // ← add this
}

func setupReminderRoutes(r *gin.RouterGroup, c reminders_controller.RemindersController) {
    r.GET("/api/reminders",        c.List)
    r.GET("/api/reminders/:id",    c.Get)
    r.POST("/api/reminders",       c.Create)
    r.PUT("/api/reminders/:id",    c.Update)
    r.DELETE("/api/reminders/:id", c.Delete)
}
```

Group-by-feature is the convention. Don't sprinkle reminder routes across other setup functions.

---

## 8. Stop-and-Wait checkpoint summary

After each layer, surface a status block to the user (rule #2):

```
Repository layer selesai:
- Files: schemas/reminder.go, app/repository/reminders_repository/{models,filters,interfaces,repository}.go
- AutoMigrate: registered Reminder in database/database.go
- Hard rules dipatuhi: Filter Pattern (#8), error trio (#5), three-model (#6)
- Belum disentuh: use_case, controller, routes

Lanjut ke use_case layer?
```

Same template per layer. Don't chain.

---

## 9. Quick checklist before declaring done

- [ ] Schema registered in `database/database.go` `AutoMigrate()`
- [ ] No GORM tags outside `database/schemas/` and `app/repository/<feature>/` (rule #6)
- [ ] No `*gin.Context` outside `app/controller/` and `pkg/http_middleware/` (rule #7)
- [ ] No `time.LoadLocation` outside `app/use_case/common/timezone.go` (rule #10)
- [ ] Every repo/use_case method ends in `(…, int, error)`: status code, then error (rule #5)
- [ ] No loop with `repo.GetOne(...)` inside (rule #11) — mentally simulate N=1000
- [ ] Validation rules in `rules.go` package-level vars; no `binding:` tags in models (rule #9)
- [ ] Three constructor files updated (`repositories.go`, `use_cases.go`, `controllers.go`)
- [ ] Routes registered in `routes/routes.go` `setupAuthenticatedRoutes`
- [ ] All wire formats follow the casing buckets: snake_case JSON keys, kebab-case URL paths/params/query, Pascal-Kebab headers (rule #17)
- [ ] Every error path uses `common.SendError(c, code, err)`; no direct `c.JSON(...)` for errors (rule #18)
- [ ] Use_case / repository log lines include `common_utils.RequestIDFrom(ctx)` (rule #18)
- [ ] `go mod tidy && go build ./...` passes; existing tests still green; `make lint-arch` exits 0

If any box is unchecked, the feature isn't done — fix it before opening the PR.
