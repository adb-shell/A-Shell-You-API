package service

import (
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/lejianwen/rustdesk-api/v2/model"
	"github.com/lejianwen/rustdesk-api/v2/model/custom_types"
	"github.com/lejianwen/rustdesk-api/v2/utils"
)

func TestClonedUUIDAndIPCannotReplaceDeviceKey(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	original := loginOK(t, us, user, pcLogin("cloned"))
	proof := &DeviceProof{fingerprint: digestHex([]byte("another TPM"))}
	if _, err := us.Login(user, pcLogin("cloned"), DeviceLogin{Proof: proof, ActivationCode: "ignored-legacy-code"}); err == nil || err.Error() != "DeviceKeyMismatch" {
		t.Fatalf("clone: %v", err)
	}
	if _, _, err := us.AuthenticateDevice(original.Token, proof, "cloned", "pc"); err == nil {
		t.Fatal("stolen token usable on another key")
	}
	if _, err := us.Login(user, pcLogin("cloned")); err == nil {
		t.Fatal("legacy unsigned login accepted")
	}
	checkDeviceToken(t, us, original, true)
	var bans int64
	DB.Model(&model.UserBan{}).Count(&bans)
	if bans != 0 {
		t.Fatal("rejected clone incorrectly banned victim")
	}
}

func TestAutomaticEnrollmentPreservesLegacyBinding(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	old := &model.UserDevice{UserId: user.Id, Uuid: "existing", Status: model.UserDeviceStatusBound,
		FirstLoginAt: custom_types.AutoTime(time.Now().Add(-time.Hour))}
	if err := DB.Create(old).Error; err != nil {
		t.Fatal(err)
	}
	proof := &DeviceProof{fingerprint: digestHex([]byte("existing"))}
	token, err := us.Login(user, pcLogin("existing"), DeviceLogin{Proof: proof})
	if err != nil {
		t.Fatal(err)
	}
	wrong := &DeviceProof{fingerprint: digestHex([]byte("wrong"))}
	if _, err := us.Login(user, pcLogin("existing"), DeviceLogin{Proof: wrong, ActivationCode: "ignored-legacy-code"}); err == nil || err.Error() != "DeviceKeyMismatch" {
		t.Fatalf("bound identity replaced: %v", err)
	}
	var binding model.UserDevice
	if err := DB.First(&binding, old.Id).Error; err != nil || binding.KeyFingerprint != proof.fingerprint || binding.Uuid != old.Uuid ||
		time.Time(binding.FirstLoginAt).Unix() != time.Time(old.FirstLoginAt).Unix() {
		t.Fatalf("binding not retained: %v", err)
	}
	if err := us.UnbindUserDevice(&binding); err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, token, false)
	rebound, err := us.Login(user, pcLogin("existing"), DeviceLogin{Proof: proof})
	if err != nil {
		t.Fatalf("automatic rebind: %v", err)
	}
	checkDeviceToken(t, us, rebound, true)
	checkDeviceToken(t, us, token, false)
	var count int64
	DB.Model(&model.UserDevice{}).Where("user_id = ?", user.Id).Count(&count)
	if count != 1 {
		t.Fatalf("legacy binding duplicated: %d", count)
	}
	var codes int64
	DB.Model(&model.DeviceActivation{}).Count(&codes)
	if codes != 0 {
		t.Fatal("automatic enrollment created activation codes")
	}
	if _, err := us.Login(user, pcLogin("second"), DeviceLogin{Proof: wrong, ActivationCode: "ignored-legacy-code"}); err == nil || err.Error() != "DeviceLimitExceeded" {
		t.Fatalf("legacy field bypassed quota: %v", err)
	}
}

func TestConcurrentFirstEnrollmentWithClonedUUIDAndIP(t *testing.T) {
	for _, legacy := range []bool{false, true} {
		t.Run(fmt.Sprint("legacy=", legacy), func(t *testing.T) {
			us, user := setupLoginTest(t, 1)
			if legacy {
				if err := DB.Create(&model.UserDevice{UserId: user.Id, Uuid: "cloned", Status: model.UserDeviceStatusBound}).Error; err != nil {
					t.Fatal(err)
				}
			}
			type result struct {
				token *model.UserToken
				err   error
			}
			start, results := make(chan struct{}), make(chan result, 8)
			for i := 0; i < 8; i++ {
				go func(i int) {
					<-start
					proof := &DeviceProof{fingerprint: digestHex([]byte(fmt.Sprint("key-", i)))}
					token, err := us.Login(user, pcLogin("cloned"), DeviceLogin{Proof: proof})
					results <- result{token, err}
				}(i)
			}
			close(start)
			successes := 0
			for i := 0; i < 8; i++ {
				r := <-results
				if r.err == nil {
					successes++
					checkDeviceToken(t, us, r.token, true)
				} else if r.err.Error() != "DeviceKeyMismatch" {
					t.Error(r.err)
				}
			}
			if successes != 1 {
				t.Fatalf("cloned identity enrolled %d keys", successes)
			}
			var bound, sessions int64
			DB.Model(&model.UserDevice{}).Where("user_id = ? AND status = ?", user.Id, model.UserDeviceStatusBound).Count(&bound)
			deviceSessions(DB, user.Id).Count(&sessions)
			if bound != 1 || sessions != 1 {
				t.Fatalf("bound=%d sessions=%d", bound, sessions)
			}
		})
	}
}

func TestConcurrentAutomaticEnrollmentRespectsDeviceLimit(t *testing.T) {
	for _, limit := range []int{1, 2} {
		t.Run(fmt.Sprint(limit), func(t *testing.T) {
			us, user := setupLoginTest(t, limit)
			start, results := make(chan struct{}), make(chan error, 6)
			for i := 0; i < 6; i++ {
				go func(i int) {
					<-start
					_, err := testLogin(us, user, pcLogin(fmt.Sprint("pc-", i)))
					results <- err
				}(i)
			}
			close(start)
			successes := 0
			for i := 0; i < 6; i++ {
				if err := <-results; err == nil {
					successes++
				} else if err.Error() != "DeviceLimitExceeded" {
					t.Error(err)
				}
			}
			if successes != limit {
				t.Fatalf("enrolled=%d limit=%d", successes, limit)
			}
			var bound, sessions int64
			DB.Model(&model.UserDevice{}).Where("user_id = ? AND status = ?", user.Id, model.UserDeviceStatusBound).Count(&bound)
			deviceSessions(DB, user.Id).Count(&sessions)
			if bound != int64(limit) || sessions != int64(limit) {
				t.Fatalf("bound=%d sessions=%d", bound, sessions)
			}
		})
	}
}

func TestAutomaticEnrollmentRequiresPasswordAndProof(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	password, err := utils.EncryptPassword("synthetic-correct-password")
	if err != nil {
		t.Fatal(err)
	}
	if err := DB.Model(user).Update("password", password).Error; err != nil {
		t.Fatal(err)
	}
	proof := &DeviceProof{fingerprint: digestHex([]byte("synthetic-device"))}
	wrong := us.InfoByUsernamePassword(user.Username, "wrong-password")
	if wrong.Id != 0 {
		t.Fatal("incorrect password authenticated")
	}
	if _, err := us.Login(wrong, pcLogin("pc"), DeviceLogin{Proof: proof}); err == nil {
		t.Fatal("unauthenticated identity enrolled")
	}
	verified := us.InfoByUsernamePassword(user.Username, "synthetic-correct-password")
	if verified.Id != user.Id {
		t.Fatal("correct credentials rejected")
	}
	if _, err := us.Login(verified, pcLogin("pc")); err == nil || err.Error() != "DeviceProofRequired" {
		t.Fatalf("unsigned enrollment: %v", err)
	}
	var count int64
	DB.Model(&model.UserDevice{}).Count(&count)
	if count != 0 {
		t.Fatal("failed authentication consumed a device slot")
	}
	token, err := us.Login(verified, pcLogin("pc"), DeviceLogin{Proof: proof, ActivationCode: "ignored-legacy-field"})
	if err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, token, true)
}

func TestOnlineOverageCommitsBanAndRevocation(t *testing.T) {
	for _, limit := range []int{1, 2} {
		t.Run(fmt.Sprint(limit), func(t *testing.T) {
			us, user := setupLoginTest(t, limit)
			original := loginOK(t, us, user, pcLogin("a"))
			// Simulate inconsistent sessions left by old code or another writer.
			for i := 0; i < limit; i++ {
				extra := &model.UserToken{UserId: user.Id, SessionKind: model.SessionKindDevice, Token: fmt.Sprintf("extra-%d", i),
					KeyFingerprint: original.KeyFingerprint, DeviceUuid: "a", LastSeenAt: time.Now().Unix(), ExpiredAt: time.Now().Add(time.Hour).Unix()}
				if err := DB.Create(extra).Error; err != nil {
					t.Fatal(err)
				}
			}
			if _, _, err := us.AuthenticateDevice(original.Token, &DeviceProof{fingerprint: original.KeyFingerprint}, "a", "pc"); !errors.Is(err, ErrAccountBanned) {
				t.Fatalf("overage: %v", err)
			}
			var stored model.User
			if err := DB.First(&stored, user.Id).Error; err != nil || !stored.Banned {
				t.Fatalf("ban rolled back: %v", err)
			}
			var audit model.UserBan
			if err := DB.First(&audit).Error; err != nil || audit.OnlineCount != int64(limit+1) || audit.Source != "automatic" {
				t.Fatalf("missing evidence: %+v %v", audit, err)
			}
			checkDeviceToken(t, us, original, false)
			if _, err := testLogin(us, user, pcLogin("a")); !errors.Is(err, ErrAccountBanned) {
				t.Fatalf("banned login: %v", err)
			}
			adminFlag := true
			admin := &model.User{Username: "admin", IsAdmin: &adminFlag, MaxDevices: -1}
			if err := DB.Create(admin).Error; err != nil {
				t.Fatal(err)
			}
			if err := us.SetAccountBan(admin.Id, user.Id, false, ""); err != nil {
				t.Fatal(err)
			}
			checkDeviceToken(t, us, original, false)
			if err := DB.First(&audit, audit.Id).Error; err != nil || audit.UnbannedAt == 0 {
				t.Fatal("unban erased audit")
			}
			loginOK(t, us, user, pcLogin("a"))
		})
	}
}

func TestBindingAndIdentityRecheckedOnEveryRequest(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	token := loginOK(t, us, user, pcLogin("a"))
	proof := &DeviceProof{fingerprint: token.KeyFingerprint}
	if _, _, err := us.AuthenticateDevice(token.Token, proof, "b", "pc"); err == nil {
		t.Fatal("uuid mismatch accepted")
	}
	if _, _, err := us.AuthenticateDevice(token.Token, proof, "a", "other-id"); err == nil {
		t.Fatal("device id mismatch accepted")
	}
	if err := DB.Model(&model.UserDevice{}).Where("user_id = ?", user.Id).Update("status", model.UserDeviceStatusUnbound).Error; err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, token, false)
}

func TestAccountExpiryAndPasswordResetAreServerEnforced(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	user.Email = time.Now().Add(time.Hour).Format("200601021504") + "@a"
	if err := DB.Save(user).Error; err != nil {
		t.Fatal(err)
	}
	token := loginOK(t, us, user, pcLogin("a"))
	if err := DB.Model(user).Update("email", time.Now().Add(-time.Hour).Format("200601021504")).Error; err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, token, false)
	if _, err := testLogin(us, user, pcLogin("a")); err == nil || err.Error() != "account_expired" {
		t.Fatalf("expired login accepted: %v", err)
	}
	if err := DB.Model(user).Update("email", "").Error; err != nil {
		t.Fatal(err)
	}
	if err := DB.Model(user).Update("password", "changed-during-login").Error; err != nil {
		t.Fatal(err)
	}
	stale := *user
	stale.Password = "previous-password"
	if _, err := testLogin(us, &stale, pcLogin("a")); err == nil {
		t.Fatal("stale verified credential accepted after password change")
	}
}

func TestLimitReductionAndBanCannotBeBypassedByUserEdit(t *testing.T) {
	us, user := setupLoginTest(t, 2)
	first := loginOK(t, us, user, pcLogin("a"))
	loginOK(t, us, user, pcLogin("b"))
	if err := us.SetDeviceLimit(user.Id, 1); err == nil {
		t.Fatal("quota lowered below bindings")
	}
	adminFlag := true
	admin := &model.User{Username: "admin", IsAdmin: &adminFlag, MaxDevices: -1}
	if err := DB.Create(admin).Error; err != nil {
		t.Fatal(err)
	}
	if err := us.SetAccountBan(user.Id, admin.Id, true, "bad actor"); err == nil {
		t.Fatal("nonadmin ban accepted")
	}
	if err := us.SetAccountBan(admin.Id, admin.Id, true, "self"); err == nil {
		t.Fatal("self ban accepted")
	}
	if err := us.SetAccountBan(admin.Id, user.Id, true, "manual test"); err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, first, false)
	user.Banned = false
	if err := us.Update(user); err != nil {
		t.Fatal(err)
	}
	if _, err := testLogin(us, user, pcLogin("a")); !errors.Is(err, ErrAccountBanned) {
		t.Fatalf("edit bypassed ban: %v", err)
	}
}
