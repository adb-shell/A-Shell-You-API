package middleware

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/lejianwen/rustdesk-api/v2/http/request/api"
	"github.com/lejianwen/rustdesk-api/v2/service"
)

func BearerToken(c *gin.Context) string {
	parts := strings.Fields(c.GetHeader("Authorization"))
	if len(parts) != 2 || !strings.EqualFold(parts[0], "Bearer") {
		return ""
	}
	return parts[1]
}

func ReadDeviceProof(c *gin.Context, token string) (*service.DeviceProof, []byte, error) {
	body, err := io.ReadAll(http.MaxBytesReader(c.Writer, c.Request.Body, 32<<20))
	if err != nil {
		return nil, nil, err
	}
	c.Request.Body = io.NopCloser(bytes.NewReader(body))
	proof, err := service.VerifyDeviceProof(c.Request, body, token)
	return proof, body, err
}

func requestDeviceIdentity(c *gin.Context, body []byte) (string, string, error) {
	switch c.FullPath() {
	case "/api/currentUser", "/api/session/heartbeat", "/api/logout":
		var info api.LoginForm
		if err := json.Unmarshal(body, &info); err != nil {
			return "", "", err
		}
		if info.NormalizeUuid() == "" {
			return "", "", service.ErrUnauthorized
		}
		return info.NormalizeUuid(), info.NormalizeDeviceId(), nil
	}
	return "", "", nil
}
