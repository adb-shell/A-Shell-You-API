package main

import (
	"path/filepath"
	"testing"

	"github.com/lejianwen/rustdesk-api/v2/global"
	"github.com/lejianwen/rustdesk-api/v2/model"
	"github.com/sirupsen/logrus"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

func TestExistingSessionsSurviveSchemaUpgrade(t *testing.T) {
	db, err := gorm.Open(sqlite.Open(filepath.Join(t.TempDir(), "upgrade.db")), &gorm.Config{})
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.DB()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { pool.Close() })
	prevDB, prevLogger := global.DB, global.Logger
	global.DB, global.Logger = db, logrus.New()
	t.Cleanup(func() { global.DB, global.Logger = prevDB, prevLogger })

	for _, sql := range []string{
		"CREATE TABLE user_tokens (id INTEGER PRIMARY KEY, token TEXT, device_id TEXT, device_uuid TEXT)",
		"CREATE TABLE login_logs (device_name TEXT, user_token_id INTEGER, client TEXT)",
		"INSERT INTO user_tokens (id, token) VALUES (1, 'old-device'), (2, 'old-admin'), (3, 'missing-log')",
		"INSERT INTO login_logs (user_token_id, client) VALUES (1, 'app'), (2, 'webadmin')",
	} {
		if err := db.Exec(sql).Error; err != nil {
			t.Fatal(err)
		}
	}
	ensureSchemaCompatibility()
	if err := db.Exec("DELETE FROM login_logs").Error; err != nil {
		t.Fatal(err)
	}
	ensureSchemaCompatibility()
	var tokens []model.UserToken
	if err := db.Order("id").Find(&tokens).Error; err != nil {
		t.Fatal(err)
	}
	expected := map[string]string{
		"old-device":  model.SessionKindDevice,
		"old-admin":   model.SessionKindWebAdmin,
		"missing-log": model.SessionKindDevice,
	}
	if len(tokens) != len(expected) {
		t.Fatalf("upgrade retained %d of %d sessions", len(tokens), len(expected))
	}
	for _, token := range tokens {
		if kind, ok := expected[token.Token]; !ok || token.SessionKind != kind {
			t.Fatalf("unexpected session kind for id %d: %q", token.Id, token.SessionKind)
		}
	}
}
