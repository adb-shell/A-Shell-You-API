package service

import (
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math/big"
	"net/http"
	"strings"
	"time"

	"github.com/lejianwen/rustdesk-api/v2/model"
	"gorm.io/gorm"
)

var ErrUnauthorized = errors.New("Unauthorized")
var ErrAccountBanned = errors.New("AccountBanned")

func digestHex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func randomSecret() (string, error) {
	var data [32]byte
	if _, err := rand.Read(data[:]); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(data[:]), nil
}

func NewDeviceChallenge() (string, error) {
	nonce, err := randomSecret()
	if err != nil {
		return "", err
	}
	now := time.Now().Unix()
	if err := DB.Where("expires_at < ?", now).Delete(&model.DeviceChallenge{}).Error; err != nil {
		return "", err
	}
	return nonce, DB.Create(&model.DeviceChallenge{Hash: digestHex([]byte(nonce)), ExpiresAt: now + 60}).Error
}

// DeviceProof can only be produced by verification in this package.
type DeviceProof struct{ fingerprint string }

func (p *DeviceProof) Fingerprint() string { return p.fingerprint }

// Public keys use Windows BCRYPT_RSAPUBLIC_BLOB, restricted to RSA-2048.
func parseDeviceKey(encoded string) (*rsa.PublicKey, string, error) {
	blob, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil || len(blob) < 24 || len(blob) > 300 {
		return nil, "", ErrUnauthorized
	}
	if binary.LittleEndian.Uint32(blob) != 0x31415352 ||
		binary.LittleEndian.Uint32(blob[4:]) != 2048 ||
		binary.LittleEndian.Uint32(blob[8:]) != 3 ||
		binary.LittleEndian.Uint32(blob[12:]) != 256 ||
		binary.LittleEndian.Uint32(blob[16:]) != 0 ||
		binary.LittleEndian.Uint32(blob[20:]) != 0 || len(blob) != 283 ||
		blob[24] != 1 || blob[25] != 0 || blob[26] != 1 {
		return nil, "", ErrUnauthorized
	}
	key := &rsa.PublicKey{N: new(big.Int).SetBytes(blob[27:]), E: 65537}
	if key.N.BitLen() != 2048 {
		return nil, "", ErrUnauthorized
	}
	return key, digestHex(blob), nil
}

func VerifyDeviceProof(request *http.Request, body []byte, token string) (*DeviceProof, error) {
	raw := request.Header.Get("X-OpenWorld-Proof")
	if len(raw) == 0 || len(raw) > 2048 {
		return nil, ErrUnauthorized
	}
	decoded, err := base64.RawURLEncoding.DecodeString(raw)
	if err != nil {
		return nil, ErrUnauthorized
	}
	var proof struct {
		Challenge string `json:"challenge"`
		PublicKey string `json:"public_key"`
		Signature string `json:"signature"`
	}
	if json.Unmarshal(decoded, &proof) != nil || len(proof.Challenge) != 43 {
		return nil, ErrUnauthorized
	}
	key, fingerprint, err := parseDeviceKey(proof.PublicKey)
	if err != nil {
		return nil, err
	}
	signature, err := base64.RawURLEncoding.DecodeString(proof.Signature)
	if err != nil || len(signature) != 256 {
		return nil, ErrUnauthorized
	}
	message := strings.Join([]string{"OpenWorld-Device-v1", proof.Challenge, request.Method,
		request.URL.RequestURI(), digestHex(body), digestHex([]byte(token))}, "\n")
	hash := sha256.Sum256([]byte(message))
	if rsa.VerifyPKCS1v15(key, crypto.SHA256, hash[:], signature) != nil {
		return nil, ErrUnauthorized
	}
	result := DB.Where("hash = ? AND expires_at >= ?", digestHex([]byte(proof.Challenge)), time.Now().Unix()).
		Delete(&model.DeviceChallenge{})
	if result.Error != nil {
		return nil, result.Error
	}
	if result.RowsAffected != 1 {
		return nil, ErrUnauthorized
	}
	return &DeviceProof{fingerprint: fingerprint}, nil
}

func (us *UserService) CreateDeviceActivation(userID uint, fingerprint string) (string, error) {
	bytes, err := hex.DecodeString(fingerprint)
	if err != nil || len(bytes) != 32 {
		return "", errors.New("InvalidDeviceFingerprint")
	}
	fingerprint = hex.EncodeToString(bytes)
	code, err := randomSecret()
	if err != nil {
		return "", err
	}
	err = DB.Transaction(func(tx *gorm.DB) error {
		if err := lockLoginAccount(tx, userID); err != nil {
			return err
		}
		var user model.User
		if err := tx.First(&user, userID).Error; err != nil {
			return err
		}
		if user.Banned {
			return ErrAccountBanned
		}
		if err := tx.Where("user_id = ? AND key_fingerprint = ?", userID, fingerprint).
			Delete(&model.DeviceActivation{}).Error; err != nil {
			return err
		}
		return tx.Create(&model.DeviceActivation{UserId: userID, KeyFingerprint: fingerprint,
			CodeHash: digestHex([]byte(code)), ExpiresAt: time.Now().Add(10 * time.Minute).Unix()}).Error
	})
	return code, err
}

func consumeDeviceActivation(tx *gorm.DB, userID uint, fingerprint, code string) error {
	if code == "" {
		return errors.New("DeviceActivationRequired")
	}
	result := tx.Where("user_id = ? AND key_fingerprint = ? AND code_hash = ? AND expires_at >= ?",
		userID, fingerprint, digestHex([]byte(code)), time.Now().Unix()).Delete(&model.DeviceActivation{})
	if result.Error != nil {
		return result.Error
	}
	if result.RowsAffected != 1 {
		return errors.New("DeviceActivationInvalid")
	}
	return nil
}
