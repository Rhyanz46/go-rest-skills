#!/usr/bin/env bash
# Tests for tools/lint.sh. Run: bash tools/lint_test.sh
# Each case builds a throwaway project, so nothing outside a temp dir is touched.
set -u

LINT="$(cd "$(dirname "$0")" && pwd)/lint.sh"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
fails=0; count=0

ok()   { count=$((count + 1)); }
fail() { count=$((count + 1)); fails=$((fails + 1)); printf 'FAIL %s\n' "$1"; }

# project <file> : new empty project with stdin written to <file>
project() {
    rm -rf "$WORK/p"; mkdir -p "$WORK/p/app" "$WORK/p/$(dirname "$1")"
    cat > "$WORK/p/$1"
}
lint() { (cd "$WORK/p" && bash "$LINT" 2>&1 </dev/null); }

# flags <rule> <file> <text the offending line must contain>  (source on stdin)
flags() {
    project "$2"
    if lint | awk -v r="[Rule #$1]" 'index($0,"[Rule #")==1{on=index($0,r)==1;next} on' | grep -qF -- "$3"
    then ok; else fail "rule #$1 should flag in $2: $3"; fi
}
# passes <file>  (source on stdin)
passes() {
    project "$1"
    local out; if out=$(lint); then ok; else fail "should be clean: $1"; printf '%s\n' "$out"; fi
}

UC=app/use_case/x/usecase.go; CT=app/controller/x/controller.go; MD=app/controller/x/models.go
RP=app/repository/x/repository.go; RT=routes/routes.go; SC=database/schemas/x.go

flags 4 $UC 'gin-gonic/gin'      <<< $'import (\n\t"github.com/gin-gonic/gin"\n)'
flags 4 $UC 'gorm.io/gorm'       <<< $'import g "gorm.io/gorm"'
flags 4 $UC 'database/schemas'   <<< $'\t"example.com/x/database/schemas"'
flags 4 $CT 'gorm.io/gorm'       <<< $'\t"gorm.io/gorm"'
flags 4 $RP 'gin-gonic/gin'      <<< $'\t"github.com/gin-gonic/gin"'
flags 6 $UC 'gorm:'              <<< 'ID uint `gorm:"primaryKey"`'
flags 7 $UC 'gin.Context'        <<< 'func A(c *gin.Context) {}'
flags 8 $RP 'GetByEmail'         <<< 'func (r *xRepository) GetByEmail(ctx context.Context) {}'
flags 9 $MD 'binding:'           <<< 'A string `json:"a" binding:"required"`'
flags 9 $CT 'ShouldBindJSON'     <<< 'c.ShouldBindJSON(&req)'
flags 10 $UC 'LoadLocation'      <<< $'\tloc, err := time.LoadLocation(tz)'
flags 10 $UC 'page - 1'          <<< $'\toff := (page - 1) * size'
flags 10 $UC 'p.Page - 1'        <<< $'\toff := (p.Page - 1) * p.Limit'
flags 10 $CT 'gin.H'             <<< $'\tc.JSON(200, gin.H{"a": 1})'
flags 11 $UC 'r.xRepo.GetOne'    <<< $'\tfor _, it := range items {\n\t\tr.xRepo.GetOne(ctx, it.ID)\n\t}'
flags 11 $UC 'r.xRepo.GetOne'    <<< $'\tfor _, it := range items {\n\t\tif it.OK {\n\t\t\tn++\n\t\t}\n\t\tr.xRepo.GetOne(ctx, it.ID)\n\t}'
flags 11 $UC 'r.xRepo.GetOne'    <<< $'\tfor _, a := range as {\n\t\tfor _, b := range a.Bs {\n\t\t\tr.xRepo.GetOne(ctx, b)\n\t\t}\n\t}'
flags 12 $UC 'TODO'              <<< $'\t// TODO: implement'
flags 13 app/use_case/x/transform.go 'item.At.In' <<< $'\tat := item.At.In(loc)'
flags 17 $MD 'createdAt'         <<< 'A string `json:"createdAt"`'
flags 17 $MD 'date_from'         <<< 'A string `form:"date_from"`'
flags 17 $MD 'user_id'           <<< 'A string `uri:"user_id"`'
flags 17 $RT 'template_plan'     <<< $'\tr.GET("/api/template_plan", c.List)'
flags 17 $RT 'template_plan'     <<< $'\tauthGroup.GET("/api/template_plan", c.List)'
flags 17 $RT 'user_admin'        <<< $'\tg := r.Group("/user_admin")'
flags 17 $RT 'userId'            <<< $'\tauthGroup.PUT("/api/users/:userId", c.Update)'
flags 17 $CT 'user_id'           <<< $'\tid := c.Param("user_id")'
flags 18 $CT 'c.JSON('           <<< $'\tc.JSON(500, ErrorResponse{\n\t\tMessage: err.Error(),\n\t})'
flags 18 $UC 'log.Println'       <<< $'\tlog.Println("a")'
flags 19 $UC 'r.xRepo.GetOne'    <<< $'\tres, _ := r.xRepo.GetOne(ctx, f)'
flags 19 $UC 'json.Marshal'      <<< $'\tb, _ := json.Marshal(v)'
flags 19 $CT 'uuid.Parse'        <<< $'\tid, _ := uuid.Parse(raw)'
flags 19 main.go 'godotenv'      <<< $'\t_ = godotenv.Load()'
flags 19 $UC 'i.(string)'        <<< $'\tv := i.(string)'
flags 19 $CT 'userID.(string)'   <<< $'\tid, err := uuid.Parse(userID.(string))'
flags 20 $UC 'WithTimeout'       <<< $'\tctx, cancel := context.WithTimeout(ctx, d)\n\twork(ctx)'
flags 20 $UC 'NewTicker'         <<< $'\tt := time.NewTicker(d)'
flags 20 $UC 'http.Get'          <<< $'\tresp, err := http.Get(u)'
flags 22 $RT 'without BasicAuth' <<< $'\tr.GET("/swagger/*any", ginSwagger.WrapHandler(swaggerFiles.Handler))'
flags 22 $RT 'without BasicAuth' <<< $'\t// gin.BasicAuth SWAGGER_USER\n\tr.GET("/swagger/*any", ginSwagger.WrapHandler(swaggerFiles.Handler))'
flags 22 $RT 'gin.Accounts'      <<< $'\tgin.BasicAuth(gin.Accounts{"u": "p"})'
flags 23 $SC 'many2many'         <<< 'Tags []Tag `gorm:"many2many:x_tags"`'
flags 24 $UC 'uint16(*in.P)'     <<< $'\tp := uint16(*in.P)'
flags 24 $UC 'uint(n)'           <<< $'\tn, err := strconv.Atoi(s)\n\treturn uint(n), err'

passes $CT <<'GO'
package x

func xID(c *gin.Context) (uint, error) {
	id, err := strconv.ParseUint(c.Param("id"), 10, strconv.IntSize)
	if err != nil {
		return 0, errors.New("id must be a positive number")
	}
	return uint(id), nil
}
GO

passes $UC <<'GO'
package x

func (r *xUseCase) A(ctx context.Context) {
	res, code, err := r.xRepo.List(ctx, f)
	for _, it := range res {
		out = append(out, it)
	}
	items, code, err := r.xRepo.List(ctx, g)
	v, ok := i.(string)
	switch t := i.(type) {
	}
	loc, _ := common.LoadLocationOrDefault(tz)
	b, _ := json.Marshal(v) // ignored: known-good value cannot fail
	log.Printf("a request_id=%s", common_utils.RequestIDFrom(ctx))
	ctx, cancel := context.WithTimeout(ctx, d)
	defer cancel()
}
GO
passes app/use_case/x/transform.go <<< $'\tnow := time.Now().In(loc)'
passes $RT <<'GO'
	user, pass := os.Getenv("SWAGGER_USER"), os.Getenv("SWAGGER_PASSWORD")
	swag := r.Group("/swagger", gin.BasicAuth(gin.Accounts{user: pass}))
	swag.GET("/*any", ginSwagger.WrapHandler(swaggerFiles.Handler))
	authGroup.GET("/api/template-plan/:user-id", c.List)
GO

# An open, silent stdin must not make the lint wait.
project $UC <<< 'package x'
( cd "$WORK/p" && sleep 20 | { bash "$LINT" >/dev/null 2>&1; echo $? > "$WORK/rc"; } ) &
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$WORK/rc" ]] && break; sleep 1; done
if [[ "$(cat "$WORK/rc" 2>/dev/null)" == 0 ]]; then ok; else fail "lint waits on open stdin"; fi

# Without perl the lint must fail loudly, never report clean.
mkdir "$WORK/bin"
bash_bin=$(command -v bash)
( cd "$WORK/p" && PATH="$WORK/bin" "$bash_bin" "$LINT" >/dev/null 2>&1 ); rc=$?
if [[ $rc -eq 2 ]]; then ok; else fail "missing perl should exit 2, got $rc"; fi

echo "$((count - fails))/$count passed"
[[ $fails -eq 0 ]]
