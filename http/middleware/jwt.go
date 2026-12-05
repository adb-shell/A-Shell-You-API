package middleware

import "github.com/gin-gonic/gin"

// Legacy entry point must check database revocation, ban status and session kind.
func JwtAuth() gin.HandlerFunc { return BackendUserAuth() }
