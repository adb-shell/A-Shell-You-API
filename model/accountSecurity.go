package model

type DeviceChallenge struct {
	Hash      string `gorm:"primaryKey;size:64"`
	ExpiresAt int64  `gorm:"index;not null"`
}

type DeviceActivation struct {
	IdModel
	UserId         uint   `gorm:"index;not null"`
	KeyFingerprint string `gorm:"size:64;not null"`
	CodeHash       string `gorm:"size:64;uniqueIndex;not null"`
	ExpiresAt      int64  `gorm:"index;not null"`
}

// Ban history survives unbanning. Credential values are never recorded.
type UserBan struct {
	IdModel
	UserId      uint   `json:"user_id" gorm:"index;not null"`
	Username    string `json:"username"`
	Reason      string `json:"reason"`
	Source      string `json:"source"`
	DeviceLimit int    `json:"device_limit"`
	OnlineCount int64  `json:"online_count"`
	SessionIds  string `json:"session_ids"`
	ActorId     uint   `json:"actor_id"`
	BannedAt    int64  `json:"banned_at"`
	UnbannedAt  int64  `json:"unbanned_at" gorm:"default:0;index"`
	UnbannedBy  uint   `json:"unbanned_by"`
}
