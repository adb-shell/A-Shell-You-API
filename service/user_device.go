package service

import (
	"errors"
	"strings"
	"time"

	"github.com/lejianwen/rustdesk-api/v2/model"
	"github.com/lejianwen/rustdesk-api/v2/model/custom_types"
	"gorm.io/gorm"
)

func (us *UserService) normalizeMaxDevices(u *model.User, maxDevices int) int {
	if maxDevices == 0 {
		if u != nil && us.IsAdmin(u) {
			return -1
		}
		return 1
	}
	if maxDevices < -1 {
		return 1
	}
	if maxDevices > 10000 {
		return 10000
	}
	return maxDevices
}

func (us *UserService) NormalizeMaxDevicesForAdminApi(u *model.User, maxDevices int) int {
	return us.normalizeMaxDevices(u, maxDevices)
}

// The web console also passes its token to Web Client. Accounts with a
// finite quota must sign in there as a device to acquire a slot.
func (us *UserService) CanUseDeviceAPI(u *model.User, token *model.UserToken) bool {
	return token.SessionKind == model.SessionKindDevice && token.KeyFingerprint != ""
}

func (us *UserService) normalizeLoginUuid(log *model.LoginLog) string {
	if log == nil {
		return ""
	}
	if uuid := strings.TrimSpace(log.Uuid); uuid != "" {
		return uuid
	}
	if id := strings.TrimSpace(log.DeviceId); id != "" {
		return "device:" + id
	}
	return ""
}

func (us *UserService) shouldBindUserDevice(log *model.LoginLog) bool {
	if log == nil {
		return false
	}
	client := strings.TrimSpace(strings.ToLower(log.Client))
	// Web admin login should not consume device quota. Other client types
	// (including empty/legacy app payloads) are treated as real devices.
	return client != model.LoginLogClientWebAdmin
}

func (us *UserService) ensureUserDeviceBinding(tx *gorm.DB, userID uint, limit int, log *model.LoginLog, auth DeviceLogin) error {
	uuid := us.normalizeLoginUuid(log)
	if uuid == "" {
		return errors.New("DeviceIdentifierMissing")
	}

	now := time.Now()
	device := &model.UserDevice{}
	err := tx.Where("user_id = ? and uuid = ?", userID, uuid).First(device).Error
	if err != nil && !errors.Is(err, gorm.ErrRecordNotFound) {
		return err
	}
	if device.Status == model.UserDeviceStatusBound && device.KeyFingerprint != "" &&
		device.KeyFingerprint != auth.Proof.fingerprint {
		return errors.New("DeviceKeyMismatch")
	}
	// Credentials and proof were verified before this account-locked transaction.
	// Enroll a new/unbound device automatically, but never replace a bound key.
	// Legacy bound rows without a key keep their ID, UUID and first-login time.
	var otherKey int64
	if err := tx.Model(&model.UserDevice{}).Where("user_id = ? AND uuid <> ? AND key_fingerprint = ? AND status = ?",
		userID, uuid, auth.Proof.fingerprint, model.UserDeviceStatusBound).Count(&otherKey).Error; err != nil {
		return err
	}
	if otherKey != 0 {
		return errors.New("DeviceKeyAlreadyBound")
	}
	if device.Status != model.UserDeviceStatusBound && limit > 0 {
		var cnt int64
		if err := tx.Model(&model.UserDevice{}).
			Where("user_id = ? and status = ?", userID, model.UserDeviceStatusBound).
			Count(&cnt).Error; err != nil {
			return err
		}
		if cnt >= int64(limit) {
			return errors.New("DeviceLimitExceeded")
		}
	}
	if device.Id != 0 {
		return tx.Model(device).Updates(map[string]interface{}{
			"status":          model.UserDeviceStatusBound,
			"key_fingerprint": auth.Proof.fingerprint,
			"device_id":       log.DeviceId,
			"hostname":        log.DeviceName,
			"platform":        log.Platform,
			"ip":              log.Ip,
			"last_login_at":   custom_types.AutoTime(now),
		}).Error
	}
	return tx.Create(&model.UserDevice{
		UserId:         userID,
		KeyFingerprint: auth.Proof.fingerprint,
		Uuid:           uuid,
		DeviceId:       log.DeviceId,
		Hostname:       log.DeviceName,
		Platform:       log.Platform,
		Ip:             log.Ip,
		Status:         model.UserDeviceStatusBound,
		FirstLoginAt:   custom_types.AutoTime(now),
		LastLoginAt:    custom_types.AutoTime(now),
	}).Error
}

func (us *UserService) UserDeviceList(page, size uint, userId uint, username string) (list []*model.UserDevice, total int64) {
	tx := DB.Model(&model.UserDevice{})
	if userId > 0 {
		tx = tx.Where("user_id = ?", userId)
	}
	if username != "" {
		uids := make([]uint, 0)
		DB.Model(&model.User{}).Where("username like ?", "%"+username+"%").Pluck("id", &uids)
		if len(uids) == 0 {
			return []*model.UserDevice{}, 0
		}
		tx = tx.Where("user_id in ?", uids)
	}
	tx.Count(&total)
	tx.Order("id desc").Scopes(Paginate(page, size)).Find(&list)
	return
}

func (us *UserService) UserDeviceInfoById(id uint) *model.UserDevice {
	item := &model.UserDevice{}
	DB.Where("id = ?", id).First(item)
	return item
}

func (us *UserService) UnbindUserDevice(item *model.UserDevice) error {
	if item == nil || item.Id == 0 {
		return errors.New("ItemNotFound")
	}
	return us.BatchUnbindUserDevices([]uint{item.Id})
}

func (us *UserService) BatchUnbindUserDevices(ids []uint) error {
	return changeDeviceBindings(ids, false)
}

func (us *UserService) DeleteUserDevice(item *model.UserDevice) error {
	if item == nil || item.Id == 0 {
		return errors.New("ItemNotFound")
	}
	return us.BatchDeleteUserDevices([]uint{item.Id})
}

func (us *UserService) BatchDeleteUserDevices(ids []uint) error {
	return changeDeviceBindings(ids, true)
}

func changeDeviceBindings(ids []uint, deleteRows bool) error {
	if len(ids) == 0 {
		return nil
	}
	// Ownership of these IDs is immutable. Discover owners first, then take
	// the same locks as login in a consistent order and re-read the bindings.
	var owners []uint
	if err := DB.Model(&model.UserDevice{}).Where("id IN ?", ids).
		Distinct("user_id").Order("user_id").Pluck("user_id", &owners).Error; err != nil {
		return err
	}
	if len(owners) == 0 {
		return nil
	}
	return DB.Transaction(func(tx *gorm.DB) error {
		for _, owner := range owners {
			if err := lockLoginAccount(tx, owner); err != nil {
				return err
			}
		}
		bindings := tx.Model(&model.UserDevice{}).Where("id IN ? AND user_id IN ?", ids, owners)
		var items []model.UserDevice
		if err := bindings.Session(&gorm.Session{}).Find(&items).Error; err != nil {
			return err
		}
		for _, item := range items {
			tokens := deviceSessions(tx, item.UserId).Where(
				"device_uuid = ? OR ((device_uuid = '' OR device_uuid IS NULL) AND device_id = ? AND device_id <> '')",
				item.Uuid, item.DeviceId)
			if err := tokens.Delete(&model.UserToken{}).Error; err != nil {
				return err
			}
		}
		if deleteRows {
			return bindings.Delete(&model.UserDevice{}).Error
		}
		return bindings.Update("status", model.UserDeviceStatusUnbound).Error
	})
}

func (us *UserService) ClearUnboundUserDevices(userId uint) error {
	unbound := DB.Model(&model.UserDevice{}).Where("status = ?", model.UserDeviceStatusUnbound)
	if userId > 0 {
		unbound = unbound.Where("user_id = ?", userId)
	}
	var owners []uint
	if err := unbound.Distinct("user_id").Order("user_id").Pluck("user_id", &owners).Error; err != nil {
		return err
	}
	return DB.Transaction(func(tx *gorm.DB) error {
		for _, owner := range owners {
			if err := lockLoginAccount(tx, owner); err != nil {
				return err
			}
			if err := tx.Where("user_id = ? AND status = ?", owner, model.UserDeviceStatusUnbound).
				Delete(&model.UserDevice{}).Error; err != nil {
				return err
			}
		}
		return nil
	})
}
