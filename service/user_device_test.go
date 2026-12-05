package service

import (
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/lejianwen/rustdesk-api/v2/config"
	"github.com/lejianwen/rustdesk-api/v2/lib/jwt"
	"github.com/lejianwen/rustdesk-api/v2/model"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

func setupLoginTest(t *testing.T, limit int) (*UserService, *model.User) {
	t.Helper()
	db, err := gorm.Open(sqlite.Open(filepath.Join(t.TempDir(), "accounts.db")), &gorm.Config{
		DisableForeignKeyConstraintWhenMigrating: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.DB()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { pool.Close() })
	if err := db.AutoMigrate(&model.User{}, &model.UserDevice{}, &model.UserToken{}, &model.LoginLog{}, &model.Peer{}, &model.DeviceActivation{}, &model.DeviceChallenge{}, &model.UserBan{}); err != nil {
		t.Fatal(err)
	}
	prevDB, prevConfig, prevJWT := DB, Config, Jwt
	DB = db
	Config = &config.Config{App: config.App{TokenExpire: time.Hour}}
	Jwt = jwt.NewJwt(uuid.NewString(), time.Hour)
	t.Cleanup(func() { DB, Config, Jwt = prevDB, prevConfig, prevJWT })
	user := &model.User{Username: "account", MaxDevices: limit}
	if err := DB.Create(user).Error; err != nil {
		t.Fatal(err)
	}
	return &UserService{}, user
}

func pcLogin(uuid string) *model.LoginLog {
	return &model.LoginLog{Client: model.LoginLogClientApp, Uuid: uuid, DeviceId: "pc", Ip: "192.0.2.1"}
}

// Service tests supply a verified identity. Cryptographic verification is
// exercised independently in device_proof_test.go.
func testLogin(us *UserService, user *model.User, entry *model.LoginLog) (*model.UserToken, error) {
	if entry.Client == model.LoginLogClientWebAdmin {
		return us.Login(user, entry)
	}
	fingerprint := digestHex([]byte(entry.Uuid))
	code := uuid.NewString()
	if err := DB.Create(&model.DeviceActivation{UserId: user.Id, KeyFingerprint: fingerprint,
		CodeHash: digestHex([]byte(code)), ExpiresAt: time.Now().Add(time.Minute).Unix()}).Error; err != nil {
		return nil, err
	}
	return us.Login(user, entry, DeviceLogin{Proof: &DeviceProof{fingerprint: fingerprint}, ActivationCode: code})
}

func loginOK(t *testing.T, us *UserService, user *model.User, entry *model.LoginLog) *model.UserToken {
	t.Helper()
	token, err := testLogin(us, user, entry)
	if err != nil {
		t.Fatal(err)
	}
	return token
}

func checkDeviceToken(t *testing.T, us *UserService, token *model.UserToken, valid bool) {
	t.Helper()
	_, _, err := us.AuthenticateDevice(token.Token, &DeviceProof{fingerprint: token.KeyFingerprint}, token.DeviceUuid, token.DeviceId)
	if got := err == nil; got != valid {
		t.Fatalf("device token id %d accepted = %v, want %v", token.Id, got, valid)
	}
}

func TestSingleDeviceConcurrentSessions(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	admin := loginOK(t, us, user, &model.LoginLog{Client: model.LoginLogClientWebAdmin, DeviceId: "browser"})
	otherUser := &model.User{Username: "other", MaxDevices: 1}
	if err := DB.Create(otherUser).Error; err != nil {
		t.Fatal(err)
	}
	other := loginOK(t, us, otherUser, pcLogin("other"))

	const workers = 8
	type result struct {
		token *model.UserToken
		err   error
	}
	start := make(chan struct{})
	results := make(chan result, workers)
	for i := 0; i < workers; i++ {
		go func() {
			<-start
			token, err := testLogin(us, user, pcLogin("same"))
			results <- result{token, err}
		}()
	}
	close(start)
	var latest uint
	var issued []*model.UserToken
	seen := make(map[string]bool)
	for i := 0; i < workers; i++ {
		r := <-results
		if r.err != nil {
			t.Error(r.err)
			continue
		}
		if seen[r.token.Token] {
			t.Error("multiple logins received the same bearer")
		}
		seen[r.token.Token] = true
		issued = append(issued, r.token)
		if r.token.Id > latest {
			latest = r.token.Id
		}
	}
	for _, token := range issued {
		checkDeviceToken(t, us, token, token.Id == latest)
	}
	checkDeviceToken(t, us, other, true)
	if adminUser, _ := us.InfoByAccessToken(admin.Token); adminUser.Id != user.Id {
		t.Fatal("device login revoked the web console session")
	}
	checkDeviceToken(t, us, admin, false)
}

func TestConcurrentAllocationAndRebind(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	Jwt = jwt.NewJwt("", time.Hour)
	original := loginOK(t, us, user, pcLogin("original"))
	var binding model.UserDevice
	if err := DB.Where("uuid = ?", "original").First(&binding).Error; err != nil {
		t.Fatal(err)
	}
	if err := us.UnbindUserDevice(&binding); err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, original, false)

	type attempt struct {
		uuid  string
		token *model.UserToken
		err   error
	}
	start := make(chan struct{})
	results := make(chan attempt, 2)
	for _, id := range []string{"pc-a", "pc-b"} {
		go func(id string) {
			<-start
			token, err := testLogin(us, user, pcLogin(id))
			results <- attempt{id, token, err}
		}(id)
	}
	close(start)
	var winner attempt
	successes := 0
	for i := 0; i < 2; i++ {
		result := <-results
		if result.err == nil {
			successes++
			winner = result
		} else if result.err.Error() != "DeviceLimitExceeded" {
			t.Errorf("unexpected login error: %v", result.err)
		}
	}
	if successes != 1 {
		t.Fatalf("%d devices acquired the last slot", successes)
	}
	if _, err := testLogin(us, user, pcLogin("original")); err == nil || err.Error() != "DeviceLimitExceeded" {
		t.Fatalf("rebind with all slots occupied: %v", err)
	}
	checkDeviceToken(t, us, winner.token, true)
	var occupied model.UserDevice
	if err := DB.Where("uuid = ?", winner.uuid).First(&occupied).Error; err != nil {
		t.Fatal(err)
	}
	if err := us.BatchUnbindUserDevices([]uint{occupied.Id}); err != nil {
		t.Fatal(err)
	}
	reboundToken := loginOK(t, us, user, pcLogin("original"))
	checkDeviceToken(t, us, winner.token, false)
	checkDeviceToken(t, us, reboundToken, true)
	var rebound model.UserDevice
	if err := DB.Where("uuid = ?", "original").First(&rebound).Error; err != nil {
		t.Fatal(err)
	}
	if rebound.Id != binding.Id || rebound.Status != model.UserDeviceStatusBound ||
		!time.Time(rebound.FirstLoginAt).Equal(time.Time(binding.FirstLoginAt)) {
		t.Fatal("rebind lost the original binding or its first login time")
	}
}

func TestLoginRollbackKeepsPriorSession(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	original := loginOK(t, us, user, pcLogin("same"))
	if err := DB.Exec("CREATE TRIGGER reject_login BEFORE INSERT ON login_logs BEGIN SELECT RAISE(ABORT, 'test rollback'); END").Error; err != nil {
		t.Fatal(err)
	}
	entry := pcLogin("same")
	entry.DeviceName = "replacement"
	if _, err := testLogin(us, user, entry); err == nil {
		t.Fatal("expected the log insertion to fail")
	}
	checkDeviceToken(t, us, original, true)
	var device model.UserDevice
	if err := DB.Where("user_id = ?", user.Id).First(&device).Error; err != nil {
		t.Fatal(err)
	}
	if device.Hostname == entry.DeviceName {
		t.Fatal("failed login changed the existing device")
	}
}

func TestUnbindRacingWithLogin(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	original := loginOK(t, us, user, pcLogin("same"))
	var device model.UserDevice
	if err := DB.Where("user_id = ?", user.Id).First(&device).Error; err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- us.UnbindUserDevice(&device) }()
	replacement, loginErr := testLogin(us, user, pcLogin("same"))
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if loginErr != nil {
		t.Fatal(loginErr)
	}
	if err := DB.First(&device, device.Id).Error; err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, original, false)
	checkDeviceToken(t, us, replacement, device.Status == model.UserDeviceStatusBound)
}

func TestMultipleDeviceSessions(t *testing.T) {
	for _, limit := range []int{2, -1} {
		t.Run(fmt.Sprint(limit), func(t *testing.T) {
			us, user := setupLoginTest(t, limit)
			first := loginOK(t, us, user, pcLogin("a"))
			second := loginOK(t, us, user, pcLogin("b"))
			checkDeviceToken(t, us, first, true)
			checkDeviceToken(t, us, second, true)
		})
	}
}
