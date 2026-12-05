package middleware

import (
	"github.com/gin-gonic/gin"
	"github.com/lejianwen/rustdesk-api/v2/service"
)

func RustAuth() gin.HandlerFunc {
	return func(c *gin.Context) {
		//fmt.Println(c.Request.URL, c.Request.Header)
		//获取HTTP_AUTHORIZATION
		token := BearerToken(c)
		if token == "" {
			c.JSON(401, gin.H{
				"error": "Unauthorized",
			})
			c.Abort()
			return
		}
		proof, body, err := ReadDeviceProof(c, token)
		if err != nil {
			c.AbortWithStatusJSON(401, gin.H{"error": "DeviceProofRequired"})
			return
		}
		uuid, id, err := requestDeviceIdentity(c, body)
		if err != nil {
			c.AbortWithStatusJSON(401, gin.H{"error": "DeviceIdentifierMismatch"})
			return
		}
		user, ut, err := service.AllService.UserService.AuthenticateDevice(token, proof, uuid, id)
		if err != nil {
			code := "Unauthorized"
			if err == service.ErrAccountBanned {
				code = "AccountBanned"
			}
			c.AbortWithStatusJSON(401, gin.H{"error": code})
			return
		}

		c.Set("curUser", user)
		c.Set("token", token)

		service.AllService.UserService.AutoRefreshAccessToken(ut)

		c.Next()
	}
}
