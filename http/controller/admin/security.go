package admin

import (
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/lejianwen/rustdesk-api/v2/http/response"
	"github.com/lejianwen/rustdesk-api/v2/model"
	"github.com/lejianwen/rustdesk-api/v2/service"
)

type AccountSecurity struct{}

func (s *AccountSecurity) Ban(c *gin.Context)   { s.setBan(c, true) }
func (s *AccountSecurity) Unban(c *gin.Context) { s.setBan(c, false) }

func (s *AccountSecurity) setBan(c *gin.Context, ban bool) {
	var form struct {
		UserId uint   `json:"user_id" binding:"required"`
		Reason string `json:"reason"`
	}
	if err := c.ShouldBindJSON(&form); err != nil {
		response.Fail(c, 101, "参数错误")
		return
	}
	form.Reason = strings.TrimSpace(form.Reason)
	if ban && (form.Reason == "" || len(form.Reason) > 1000) {
		response.Fail(c, 101, "请填写封禁原因（最多1000字节）")
		return
	}
	actor := service.AllService.UserService.CurUser(c)
	if err := service.AllService.UserService.SetAccountBan(actor.Id, form.UserId, ban, form.Reason); err != nil {
		response.Fail(c, 101, err.Error())
		return
	}
	response.Success(c, nil)
}

func (s *AccountSecurity) List(c *gin.Context) {
	var query struct {
		Page     uint   `form:"page"`
		PageSize uint   `form:"page_size"`
		Username string `form:"username"`
	}
	if c.ShouldBindQuery(&query) != nil {
		response.Fail(c, 101, "参数错误")
		return
	}
	if query.PageSize == 0 || query.PageSize > 100 {
		query.PageSize = 20
	}
	tx := service.DB.Model(&model.UserBan{})
	if query.Username != "" {
		tx = tx.Where("username LIKE ?", "%"+query.Username+"%")
	}
	var total int64
	var records []model.UserBan
	if err := tx.Count(&total).Error; err != nil {
		response.Fail(c, 101, "查询失败")
		return
	}
	if err := tx.Order("id DESC").Scopes(service.Paginate(query.Page, query.PageSize)).Find(&records).Error; err != nil {
		response.Fail(c, 101, "查询失败")
		return
	}
	ids := make([]uint, 0, len(records))
	for _, record := range records {
		ids = append(ids, record.UserId)
	}
	var users []model.User
	if len(ids) > 0 {
		if err := service.DB.Select("id", "banned").Where("id IN ?", ids).Find(&users).Error; err != nil {
			response.Fail(c, 101, "查询失败")
			return
		}
	}
	active := make(map[uint]bool)
	for _, user := range users {
		active[user.Id] = user.Banned
	}
	type row struct {
		model.UserBan
		Banned     bool `json:"banned"`
		UserExists bool `json:"user_exists"`
	}
	rows := make([]row, 0, len(records))
	for _, record := range records {
		banned, exists := active[record.UserId]
		rows = append(rows, row{record, banned, exists})
	}
	response.Success(c, gin.H{"list": rows, "total": total})
}

func (s *AccountSecurity) Activation(c *gin.Context) {
	var form struct {
		UserId      uint   `json:"user_id" binding:"required"`
		Fingerprint string `json:"fingerprint" binding:"required"`
	}
	if c.ShouldBindJSON(&form) != nil {
		response.Fail(c, 101, "参数错误")
		return
	}
	code, err := service.AllService.UserService.CreateDeviceActivation(form.UserId, strings.TrimSpace(form.Fingerprint))
	if err != nil {
		response.Fail(c, 101, err.Error())
		return
	}
	c.Header("Cache-Control", "no-store")
	response.Success(c, gin.H{"activation_code": code, "expires_in": 600})
}
