# App Package — Layer Rules for `app/`

Rules for everything under `app/`: controller, use case and repository. This guide says **what each layer may do and why**. The complete, compilable code lives in two places and is not repeated here:

- [`feature-recipe.md`](feature-recipe.md): one whole feature (`reminders`), every file in every layer.
- [`bootstrap-new-project.md`](bootstrap-new-project.md): the shared packages (`pkg/`, `app/*/common/`), config, database and `main.go`.

When an example here and one of those files seem to disagree, follow those files. Rule numbers (`#8`) refer to the hard rules in `SKILL.md`.

Read [`instruction_order.md`](instruction_order.md) and [`project_architecture.md`](project_architecture.md) first.

## Contents

- [Folder layout](#folder-layout)
- [Before creating anything under `app/`](#before-creating-anything-under-app)
- [Build order and checkpoints](#build-order-and-checkpoints)
- [Smallest implementation that answers the request](#smallest-implementation-that-answers-the-request)
- [Return signatures](#return-signatures)
- [Models per layer](#models-per-layer)
- [Repository Layer](#repository-layer)
- [Use Case Layer](#use-case-layer)
- [Controller Layer](#controller-layer)
- [Authentication context](#authentication-context)
- [Pagination](#pagination)
- [Comments](#comments)
- [Final checklist](#final-checklist)

## Folder layout

```
app/
├── controller/
│   ├── controllers.go             # wiring: Controllers struct
│   ├── common/                    # SendSuccess, SendError, GetUserIDFromContext, GetPaginate
│   └── <feature>_controller/
│       ├── interfaces.go          # <Feature>Controller, dependencies, constructor
│       ├── models.go              # HTTP DTOs (json tags only)
│       ├── rules.go               # map_validator rules
│       ├── transform.go           # use case response -> HTTP response
│       └── controller.go          # handlers
├── use_case/
│   ├── use_cases.go               # wiring: UseCases struct
│   ├── common/                    # error mapping, timezone helpers
│   └── <feature>_use_case/
│       ├── interfaces.go          # <Feature>UseCase, dependencies, constructor, domain models
│       ├── validation.go          # business validation that needs more than one field
│       ├── transform.go           # repository model -> domain response
│       └── usecase.go             # business logic
└── repository/
    ├── repositories.go            # wiring: Repositories struct
    ├── common/                    # HandleGORMError
    └── <feature>_repository/
        ├── interfaces.go          # <Feature>Repository, dependencies, constructor
        ├── models.go              # repository models + transform from schema
        ├── filters.go             # <Entity>Filter + apply<Entity>Filters
        └── repository.go          # queries
```

## Before creating anything under `app/`

The shared packages must exist first. Check:

```bash
for f in go.mod main.go config/config.go database/database.go database/schemas \
         pkg/paginate_utils pkg/common_utils pkg/http_middleware \
         app/repository/common app/use_case/common app/controller/common routes/routes.go; do
  test -e "$f" || echo "missing: $f"
done
```

If something is missing, stop, list it, and ask whether to create it from `bootstrap-new-project.md`. In an existing project, first look for the same helper under another name (rule #25); do not create a second one.

**Authentication middleware is different.** It decides who can see whose data, and the token format and issuer are facts of the project. Never invent it: ask how the project authenticates, or use what already exists. Until it is wired, handlers answer 401.

## Build order and checkpoints

Work bottom-up, one layer at a time:

```
+-----------+    +------------+    +----------+    +------------+    +--------+
| 1. Schema |--->| 2. Repo    |--->| 3. Use   |--->| 4. Contro- |--->| 5.     |
|           |    |            |    |    case  |    |    ller    |    | Routes |
+-----------+    +------------+    +----------+    +------------+    +--------+
   build + ask      build + ask      build + ask      build + ask     build all
```

After each layer (rule #2):

1. Run the build for it: `go build ./database/...`, `./app/repository/...`, `./app/use_case/...`, `./app/controller/...`, and finally `go build ./... && go vet ./...` plus the lint.
2. Report the command, its result and what was produced.
3. Ask whether to continue, and wait for the answer. A build that fails is fixed before asking.

A single-layer, single-file fix does not need the checkpoints.

## Smallest implementation that answers the request

Build what was asked, and nothing else.

- Only the endpoints, fields and filters the user named. "User management" without details: ask which operations are needed.
- No caching, bulk endpoints, search, event publishing or extra response formats unless requested.
- Offer extras at the end as a question instead of building them.

"Smallest" is about features, never about safety. Validation with length limits, ownership filters, error checks, pagination on lists and the 5xx sanitizing are always part of the smallest version.

## Return signatures

Every public repository and use case method returns the HTTP status code and the error **last**, preceded by its results (rule #5):

| Operation | Signature |
|---|---|
| One result | `(*T, int, error)` |
| Nothing to return (`Delete`) | `(int, error)` |
| Repository `List` | `([]T, int64, int, error)`: rows, total, status, error |
| Repository `Count` | `(int64, int, error)` |

Never `(T, error)` or a bare `error`: the controller would have to guess the status. `ctx context.Context` is always the first parameter.

`common.HandleGORMError` returns two values, so in a function with three results it needs its own line:

```go
if err := r.query(ctx, filter).First(&row).Error; err != nil {
	code, mapped := common.HandleGORMError(err)
	return nil, code, mapped
}
```

## Models per layer

```
database/schemas            GORM structs: columns, constraints, relations
      |   transformFromSchema (inside the repository)
      v
<feature>_repository        repository models + filter
      |   transform.go (inside the use case)
      v
<feature>_use_case          domain models: no gorm tags, no json tags
      |   transform.go (inside the controller)
      v
<feature>_controller        HTTP DTOs: json tags only
```

A struct is never shared between layers, even when the fields are identical today (rule #6). Each layer sees only the one directly below it:

| Layer | May import | Must not import |
|---|---|---|
| Controller | its use case, `app/controller/common` | repositories, `database/schemas`, `gorm` |
| Use case | its repositories, `app/use_case/common` | `database/schemas`, `gorm`, `gin` |
| Repository | `database/schemas`, `gorm`, `app/repository/common` | use cases, controllers, `gin` |

`pkg/paginate_utils` and `pkg/common_utils` are available to all of them.

Schema rules:

- Relations declare what happens on delete, for example `constraint:OnDelete:CASCADE` (rule #23).
- Money is an integer in the smallest unit (`int64`), never a float.
- Index the columns that filters use, starting with the owner column.

## Repository Layer

**Purpose:** read and write data. No business decisions, no HTTP.

### Filter pattern

One filter struct per entity, one `apply<Entity>Filters`, and every query goes through it (rule #8):

```go
type ReminderFilter struct {
	Id          *uint
	Ids         []uint // nil = no filter; empty = match nothing
	OwnerUserID *uuid.UUID
	DueAtFrom   *time.Time // inclusive
	DueAtTo     *time.Time // exclusive
	OrderBy     ReminderOrder
}
```

```go
// One method, any combination of criteria.
reminder, code, err := repo.GetOne(ctx, ReminderFilter{Id: &id, OwnerUserID: &ownerID})

// Not one method per field:
//   GetByID(id), GetByOwner(ownerID), GetByIDAndOwner(id, ownerID)
```

Details that matter:

- **`nil` and empty differ for slices.** Skipping the filter when `len(ids) == 0` turns "none of these" into "every row in the table". Test for `nil`.
- **`OrderBy` is a closed type with constants**, never a string from the request. `ORDER BY` cannot be parameterised, so a free string is SQL injection.
- **Fuzzy search escapes `%` and `_`** in the user's text, and has a length limit from `rules.go`.
- **A join is added once**, even when two filter fields need the same table.
- **Times are compared in UTC.**

### When a separate method is right

A new method is justified when the **return type** differs, not when the criteria differ:

```go
GetOne(ctx context.Context, filter AccountFilter) (*Account, int, error)
GetStatistics(ctx context.Context, filter AccountFilter) (*AccountStatistics, int, error)
```

A batch or aggregate query that avoids N+1 (rule #11) also qualifies. Fetching many rows by ID does not: that is `List` with `Ids`.

### Queries

- Start every query from `deps.DB.WithContext(ctx)`, so cancellation and tracing work.
- `Update` and `Delete` take the filter too, so the owner condition is part of the statement and there is no gap between checking and writing.
- `Delete` checks `RowsAffected`; zero rows is a 404.
- `List` always has a fixed order that ends in a unique column, otherwise pages overlap.

## Use Case Layer

**Purpose:** business rules, authorization on data, and coordination between repositories and external services.

- Receives IDs such as `ownerID uuid.UUID` as parameters, never a `*gin.Context` (rule #7).
- Puts the owner into every filter. A record of another user is a 404, so its existence is not revealed.
- Translates user-facing filters (`status=today`) into repository filters (a time range).
- Uses `common.LoadLocationOrDefault` for timezones (rule #10).
- Never calls a repository inside a loop (rule #11).
- Opens multi-step writes through a repository method that runs them in one transaction; `*gorm.DB` does not appear here (rules #4 and #20).

Naming what a method *does* (`ActivateAccount`, `ResetPassword`) belongs here, not in the repository, which only offers `Update(ctx, filter, data)`.

## Controller Layer

**Purpose:** HTTP in, HTTP out. Every handler has the same five steps:

```
user ID -> path/query params -> body (map_validator) -> one use case call -> SendSuccess / SendError
```

```go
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
		common.SendError(c, code, err)
		return
	}
	common.SendSuccess(c, code, transformReminder(*resp))
}
```

Always:

- Validate bodies with `map_validator.ValidateJSON[T]` and rules declared as a package-level `var` in `rules.go` (rule #9). See [`MAP_VALIDATOR_GUIDE.md`](MAP_VALIDATOR_GUIDE.md).
- Give every string an upper limit with `.WithMax(n)`, use `UUID()` for external IDs and `StrEnum` / `IntEnum` for closed sets.
- Check the error of every path and query parameter, and answer 400.
- Answer through `common.SendSuccess` and `common.SendError` only. `SendError` hides 5xx details from the client and logs them (rule #18).
- Pass `c.Request.Context()` down.

Never:

- `ShouldBindJSON` or `binding:"..."` tags. The tags do not validate anything in this style; Swagger constraints have their own tags, see [`swagger_annotation_guide.md`](swagger_annotation_guide.md).
- `c.JSON(...)` directly.
- Import a repository, or decide business rules here.
- Build rules inside a handler, or do database lookups in a rule.

Naming on the wire: JSON keys are `snake_case`, everything in the URL is `kebab-case` (rule #17).

## Authentication context

```
+--------------+     +-----------------------+     +--------------------+
| Middleware   |---->| Controller            |---->| Use case           |
| verifies the |     | GetUserIDFromContext  |     | ownerID uuid.UUID  |
| token, sets  |     | error -> 401          |     | goes in the filter |
| the user ID  |     +-----------------------+     +--------------------+
+--------------+
```

Only the controller reads the authenticated user (rule #7). If you find an auth lookup in a use case or repository, move it to the controller and pass the value as a parameter. Roles and organization IDs travel the same way.

The middleware proves *who* is calling. Whether that user may touch *this* record is still checked in the use case, through the owner filter.

## Pagination

Every endpoint that returns a list is paginated, using `pkg/paginate_utils`:

| Layer | What it does |
|---|---|
| Controller | `paginate, err := common.GetPaginate(c)` reads `?page=` and `?page-size=`; an error is a 400 |
| Use case | accepts `*paginate_utils.PaginateData`, returns `paginate_utils.NewPagination(paginate, total)` with the items |
| Repository | `.Scopes(paginate_utils.Paginate(paginate))`, and the total from `Count` with the same filter |

No feature parses `page` itself, calculates an offset, or defines its own pagination response.

## Comments

Comments are welcome when they carry something the code cannot say (rule #16):

- why this approach, invariants, gotchas, links to a ticket;
- package docs, and godoc on exported names that are not self-explanatory;
- Swagger annotations on HTTP handlers.

Leave out comments that repeat the code, commented-out code, and TODOs without an owner.

```go
// Repeats the code:
// Title is the title of the reminder
Title string

// Carries information:
DueAtTo *time.Time // exclusive
```

## Final checklist

- [ ] Interfaces defined in the package that implements them; callers hold the interface.
- [ ] Own models in every layer, with a transform between them.
- [ ] Status code and error last in every signature below the controller.
- [ ] One filter struct; no `GetByX` methods.
- [ ] Owner in the filter of every read, update and delete.
- [ ] Rules in `rules.go`; every string has a maximum.
- [ ] Lists paginated, with a fixed order.
- [ ] No ignored errors, no repository call in a loop.
- [ ] Swagger annotations on handlers only.
- [ ] `go build ./...`, `go vet ./...` and the lint pass.
