package service

import (
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/lejianwen/rustdesk-api/v2/model"
	"gorm.io/gorm"
)

const SessionOnlineWindow = 90 * time.Second

// OpenWorld stores YYYYMMDDHHmm[@legacy-uuid] in Email for product accounts.
// Use the deployment timezone (TZ) just as the admin expiry date does.
func (us *UserService) checkDeviceEntitlement(user *model.User, uuid string) error {
	if us.IsAdmin(user) || user.Email == "" {
		return nil
	}
	parts := strings.SplitN(user.Email, "@", 2)
	expiry, err := time.ParseInLocation("200601021504", parts[0], time.Local)
	if err != nil {
		return errors.New("invalid_expiry_date")
	}
	if !time.Now().Before(expiry) {
		return errors.New("account_expired")
	}
	if len(parts) == 2 && parts[1] != uuid {
		return errors.New("device_uuid_mismatch")
	}
	return nil
}

func (us *UserService) AuthenticateDevice(token string, proof *DeviceProof, uuid, deviceID string) (*model.User, *model.UserToken, error) {
	if proof == nil {
		return nil, nil, ErrUnauthorized
	}
	var candidate model.UserToken
	if err := DB.Where("token = ?", token).First(&candidate).Error; err != nil {
		return nil, nil, ErrUnauthorized
	}
	var user model.User
	var session model.UserToken
	var denied error
	err := DB.Transaction(func(tx *gorm.DB) error {
		if err := lockLoginAccount(tx, candidate.UserId); err != nil {
			return err
		}
		if err := tx.First(&user, candidate.UserId).Error; err != nil {
			return err
		}
		if user.Banned {
			return ErrAccountBanned
		}
		if !us.CheckUserEnable(&user) {
			return ErrUnauthorized
		}
		if err := tx.Where("id = ? AND token = ? AND expired_at > ?", candidate.Id, token, time.Now().Unix()).
			First(&session).Error; err != nil {
			return ErrUnauthorized
		}
		if session.SessionKind != model.SessionKindDevice || session.KeyFingerprint == "" ||
			session.KeyFingerprint != proof.fingerprint {
			return ErrUnauthorized
		}
		if err := us.checkDeviceEntitlement(&user, session.DeviceUuid); err != nil {
			return err
		}
		if uuid != "" && uuid != session.DeviceUuid {
			return ErrUnauthorized
		}
		if deviceID != "" && session.DeviceId != "" && deviceID != session.DeviceId {
			return ErrUnauthorized
		}
		var binding model.UserDevice
		if err := tx.Where("user_id = ? AND uuid = ? AND key_fingerprint = ? AND status = ?",
			user.Id, session.DeviceUuid, proof.fingerprint, model.UserDeviceStatusBound).First(&binding).Error; err != nil {
			return ErrUnauthorized
		}
		session.LastSeenAt = time.Now().Unix()
		if err := tx.Model(&session).UpdateColumn("last_seen_at", session.LastSeenAt).Error; err != nil {
			return err
		}
		banned, err := us.enforceOnlineLimit(tx, &user)
		if banned {
			denied = ErrAccountBanned
		}
		return err
	})
	if err != nil {
		return nil, nil, err
	}
	if denied != nil {
		return nil, nil, denied
	}
	return &user, &session, nil
}

func (us *UserService) enforceOnlineLimit(tx *gorm.DB, user *model.User) (bool, error) {
	limit := us.normalizeMaxDevices(user, user.MaxDevices)
	if limit < 0 {
		return false, nil
	}
	var ids []uint
	now := time.Now()
	err := deviceSessions(tx, user.Id).
		Where("expired_at > ? AND last_seen_at >= ? AND key_fingerprint <> ''", now.Unix(), now.Add(-SessionOnlineWindow).Unix()).
		Order("id").Pluck("id", &ids).Error
	if err != nil || len(ids) <= limit {
		return false, err
	}
	evidence, err := json.Marshal(ids)
	if err != nil {
		return false, err
	}
	err = banAccount(tx, user, "认证在线会话数量超过设备上限", "automatic", 0, limit, int64(len(ids)), string(evidence))
	return err == nil, err
}

func banAccount(tx *gorm.DB, user *model.User, reason, source string, actor uint, limit int, online int64, evidence string) error {
	if user.Banned {
		return nil
	}
	if err := tx.Model(user).UpdateColumn("banned", true).Error; err != nil {
		return err
	}
	if err := tx.Where("user_id = ?", user.Id).Delete(&model.UserToken{}).Error; err != nil {
		return err
	}
	if err := tx.Where("user_id = ?", user.Id).Delete(&model.DeviceActivation{}).Error; err != nil {
		return err
	}
	return tx.Create(&model.UserBan{UserId: user.Id, Username: user.Username, Reason: reason,
		Source: source, ActorId: actor, DeviceLimit: limit, OnlineCount: online,
		SessionIds: evidence, BannedAt: time.Now().Unix()}).Error
}

func (us *UserService) SetAccountBan(actorID, userID uint, ban bool, reason string) error {
	return DB.Transaction(func(tx *gorm.DB) error {
		// Serialize administrator changes to prevent two administrators banning
		// each other using requests that were authenticated before either ban.
		first, second := actorID, userID
		if first > second {
			first, second = second, first
		}
		if err := lockLoginAccount(tx, first); err != nil {
			return err
		}
		if second != first {
			if err := lockLoginAccount(tx, second); err != nil {
				return err
			}
		}
		var actor, user model.User
		if err := tx.First(&actor, actorID).Error; err != nil {
			return err
		}
		if !us.IsAdmin(&actor) || !us.CheckUserEnable(&actor) {
			return ErrUnauthorized
		}
		if err := tx.First(&user, userID).Error; err != nil {
			return err
		}
		if ban {
			if actorID == userID {
				return errors.New("不能封禁当前操作账号")
			}
			return banAccount(tx, &user, reason, "manual", actorID, us.normalizeMaxDevices(&user, user.MaxDevices), 0, "[]")
		}
		if err := tx.Model(&user).UpdateColumn("banned", false).Error; err != nil {
			return err
		}
		// A release always requires fresh authentication.
		if err := tx.Where("user_id = ?", userID).Delete(&model.UserToken{}).Error; err != nil {
			return err
		}
		return tx.Model(&model.UserBan{}).Where("user_id = ? AND unbanned_at = 0", userID).
			Updates(map[string]interface{}{"unbanned_at": time.Now().Unix(), "unbanned_by": actorID}).Error
	})
}

func checkBindingLimit(tx *gorm.DB, userID uint, limit int) error {
	if limit < 0 {
		return nil
	}
	var count int64
	if err := tx.Model(&model.UserDevice{}).Where("user_id = ? AND status = ?", userID, model.UserDeviceStatusBound).
		Count(&count).Error; err != nil {
		return err
	}
	if count > int64(limit) {
		return errors.New("请先解绑超出新上限的设备")
	}
	return nil
}

func (us *UserService) SetDeviceLimit(userID uint, limit int) error {
	return DB.Transaction(func(tx *gorm.DB) error {
		if err := lockLoginAccount(tx, userID); err != nil {
			return err
		}
		var user model.User
		if err := tx.First(&user, userID).Error; err != nil {
			return err
		}
		limit = us.normalizeMaxDevices(&user, limit)
		if err := checkBindingLimit(tx, userID, limit); err != nil {
			return err
		}
		previousLimit := user.MaxDevices
		if err := tx.Model(&user).UpdateColumn("max_devices", limit).Error; err != nil {
			return err
		}
		// A deliberate quota reduction cannot be mistaken for abuse.
		if limit > 0 && (previousLimit < 0 || limit < previousLimit) {
			return deviceSessions(tx, userID).Delete(&model.UserToken{}).Error
		}
		return nil
	})
}
