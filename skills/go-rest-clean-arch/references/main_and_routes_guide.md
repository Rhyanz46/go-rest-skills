# `main.go`, Wiring and Routes

How the layers are connected and how a request finds its handler. The complete files are in [`bootstrap-new-project.md`](bootstrap-new-project.md) (Steps 5 to 8); this guide explains the decisions behind them and how to extend them.

Read [`app_package.md`](app_package.md) first.

## Contents

- [Start-up sequence](#start-up-sequence)
- [Configuration](#configuration)
- [Wiring](#wiring)
- [Routes](#routes)
- [Adding an external service](#adding-an-external-service)
- [Checklist](#checklist)

## Start-up sequence

```
+-------------+   +--------------+   +-------------+   +------------------+
| config.Load |-->| InitDatabase |-->| AutoMigrate |-->| NewRepositories  |
+-------------+   +--------------+   +-------------+   +--------+---------+
                                                                |
+-------------+   +--------------+   +----------------+         |
| serve until |<--| SetupRoutes  |<--| NewControllers |<--- NewUseCase
| SIGTERM     |   +--------------+   +----------------+
+-------------+
```

Each step returns an error, and only `main` decides to exit. Nothing below `main` calls `log.Fatal`.

```go
repos := repository.NewRepositories(database.GetDB())
useCases := use_case.NewUseCase(repos)
controllers := controller.NewControllers(useCases)
router := routes.SetupRoutes(&routes.RouterDependencies{Controllers: controllers})
```

`main` uses its own `http.Server` rather than `router.Run`, because it needs a `ReadHeaderTimeout` (slow clients could otherwise hold connections open) and a graceful `Shutdown`.

## Configuration

`config.Load` reads the environment once into `config.APP`:

- **Required values have no fallback.** A missing variable stops the start-up and is named in the error. A default password or `localhost` address hides the mistake until production.
- Optional features are off when their variables are empty, such as Swagger.
- `.env` is for local work and is not committed; `.env.example` lists the names.
- Only `config` reads `os.Getenv`. Other packages receive the value they need.

For a new setting, add the field to its struct, read it in `Load`, and add the name to `.env.example`.

## Wiring

One struct per layer, one field per feature:

| File | Struct | Constructor |
|---|---|---|
| `app/repository/repositories.go` | `Repositories` | `NewRepositories(db)` |
| `app/use_case/use_cases.go` | `UseCases` | `NewUseCase(repos)` |
| `app/controller/controllers.go` | `Controllers` | `NewControllers(useCases)` |

A new feature adds one field and one constructor call to each, from the bottom up, and compiles after each step. [`feature-recipe.md`](feature-recipe.md) section 6 shows the three edits.

- Fields have the interface type, never the concrete struct.
- A use case that needs several repositories gets each one as a field in its own `UseCaseDependencies`; it does not receive the whole `Repositories`.
- Only the wiring files know about concrete constructors, so tests can pass fakes.

## Routes

```go
func SetupRoutes(deps *RouterDependencies) *gin.Engine {
	r := gin.New()
	r.Use(
		http_middleware.RequestID, // first, so everything below can log the ID
		http_middleware.AccessLog,
		gin.CustomRecovery(common.HandlePanic),
	)

	setupAuthenticatedRoutes(r, deps.Controllers)
	return r
}
```

**Authentication belongs to a group, not to the engine.** In Gin, `Use` affects only routes registered after it. Calling `r.Use(auth)` halfway through a function means the position of a line decides whether a route is protected, and moving that line silently opens it.

```go
func setupAuthenticatedRoutes(r *gin.Engine, ctrls *controller.Controllers) {
	authGroup := r.Group("")
	authGroup.Use(http_middleware.JWTAuthentication) // provided by your project; sets common.CtxKeyUserID

	setupReminderRoutes(authGroup, ctrls.Reminders)
}

func setupReminderRoutes(r *gin.RouterGroup, c reminders_controller.RemindersController) {
	r.GET("/api/reminders", c.List)
	r.GET("/api/reminders/:id", c.Get)
	r.POST("/api/reminders", c.Create)
	r.PUT("/api/reminders/:id", c.Update)
	r.DELETE("/api/reminders/:id", c.Delete)
}
```

- One `setup<Feature>Routes` per feature. It receives the group and the controller interface.
- Routes that must be public (login, health check) go in a separate `setupPublicRoutes`, so the list of open endpoints can be reviewed in one place.
- Jobs called by a scheduler get their own group with their own middleware and secret; they do not share the user group.
- Write the full path in each line, so searching for a URL finds it.
- Paths and parameters are `kebab-case` (rule #17).
- The auth middleware has to be the project's own. If it does not exist, ask; do not invent one.
- CORS, when a browser calls the API from another origin, is engine-level middleware with the allowed origins from `config`.
- Swagger UI is registered through the gated `setupSwagger` in [`swagger_annotation_guide.md`](swagger_annotation_guide.md), never as an open route.

## Adding an external service

```
config.Load --> services/<name>_service.New(cfg) --> UseCaseDependencies{Storage: ...}
```

1. Create the client in `main` from `config`, and return its error.
2. Pass it as a second argument: `use_case.NewUseCase(repos, services)`, where `services` is a struct of interfaces.
3. The use case holds the interface; see [`project_architecture.md`](project_architecture.md#external-services).

Add this only when a feature needs it. No external service is mandatory.

## Checklist

- [ ] The program exits with a clear message when a required variable is missing.
- [ ] Every initialization error is returned to `main` and checked.
- [ ] `RequestID` is the first middleware.
- [ ] Protected routes are registered on the authenticated group; public ones are listed in one function.
- [ ] A request without a token gets 401 on every protected route (try it with `curl`).
- [ ] `/swagger/index.html` answers 404 without credentials configured.
- [ ] No secrets, addresses or passwords in the code.
