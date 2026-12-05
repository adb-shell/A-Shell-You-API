package service

import (
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/lejianwen/rustdesk-api/v2/model"
)

func TestClonedUUIDAndIPCannotReplaceDeviceKey(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	original := loginOK(t, us, user, pcLogin("cloned"))
	proof := &DeviceProof{fingerprint: digestHex([]byte("another TPM"))}
	code, err := us.CreateDeviceActivation(user.Id, proof.fingerprint)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := us.Login(user, pcLogin("cloned"), DeviceLogin{Proof: proof, ActivationCode: code}); err == nil || err.Error() != "DeviceKeyMismatch" {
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

func TestActivationBoundToAccountAndKeyAndPreservesBinding(t *testing.T) {
	us, user := setupLoginTest(t, 1)
	old := &model.UserDevice{UserId: user.Id, Uuid: "existing", Status: model.UserDeviceStatusBound}
	if err := DB.Create(old).Error; err != nil {
		t.Fatal(err)
	}
	proof := &DeviceProof{fingerprint: digestHex([]byte("existing"))}
	if _, err := us.Login(user, pcLogin("existing"), DeviceLogin{Proof: proof}); err == nil || err.Error() != "DeviceActivationRequired" {
		t.Fatalf("enrollment without code: %v", err)
	}
	code, err := us.CreateDeviceActivation(user.Id, proof.fingerprint)
	if err != nil {
		t.Fatal(err)
	}
	wrong := &DeviceProof{fingerprint: digestHex([]byte("wrong"))}
	if _, err := us.Login(user, pcLogin("existing"), DeviceLogin{Proof: wrong, ActivationCode: code}); err == nil {
		t.Fatal("activation not bound to fingerprint")
	}
	token, err := us.Login(user, pcLogin("existing"), DeviceLogin{Proof: proof, ActivationCode: code})
	if err != nil {
		t.Fatal(err)
	}
	var binding model.UserDevice
	if err := DB.First(&binding, old.Id).Error; err != nil || binding.KeyFingerprint != proof.fingerprint {
		t.Fatalf("binding not retained: %v", err)
	}
	if err := us.UnbindUserDevice(&binding); err != nil {
		t.Fatal(err)
	}
	checkDeviceToken(t, us, token, false)
	if _, err := us.Login(user, pcLogin("existing"), DeviceLogin{Proof: proof, ActivationCode: code}); err == nil || err.Error() != "DeviceActivationInvalid" {
		t.Fatalf("activation reused after unbind: %v", err)
	}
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
