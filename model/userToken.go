package model

const (
	SessionKindDevice   = "device"
	SessionKindWebAdmin = "webadmin"
)

type UserToken struct {
	IdModel
	UserId         uint   `json:"user_id" gorm:"default:0;not null;index"`
	DeviceUuid     string `json:"device_uuid" gorm:"default:'';omitempty;"`
	DeviceId       string `json:"device_id" gorm:"default:'';omitempty;"`
	SessionKind    string `json:"-" gorm:"size:16;default:'';not null"`
	KeyFingerprint string `json:"-" gorm:"size:64;default:'';not null;index"`
	LastSeenAt     int64  `json:"last_seen_at" gorm:"default:0;not null;index"`
	Token          string `json:"token" gorm:"default:'';not null;index"`
	ExpiredAt      int64  `json:"expired_at" gorm:"default:0;not null;"`
	TimeModel
}

type UserTokenList struct {
	UserTokens []UserToken `json:"list"`
	Pagination
}
