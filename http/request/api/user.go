package api

import (
	"strings"

	"github.com/lejianwen/rustdesk-api/v2/model"
)

/*
*

	message LoginRequest {
	  string username = 1;
	  bytes password = 2;
	  string my_id = 4;
	  string my_name = 5;
	  OptionMessage option = 6;
	  oneof union {
	    FileTransfer file_transfer = 7;
	    PortForward port_forward = 8;
	  }
	  bool video_ack_required = 9;
	  uint64 session_id = 10;
	  string version = 11;
	  OSLogin os_login = 12;
	  string my_platform = 13;
	  bytes hwid = 14;
	}
*/

type DeviceInfoInLogin struct {
	Name string `json:"name" label:"name"`
	Os   string `json:"os" label:"os"`
	Type string `json:"type" label:"type"`
}

func (d DeviceInfoInLogin) ClientType() string {
	client := strings.TrimSpace(d.Type)
	if client == "" || strings.EqualFold(client, model.LoginLogClientWebAdmin) {
		return model.LoginLogClientApp
	}
	return client
}

type LoginForm struct {
	ActivationCode string            `json:"activation_code"`
	AutoLogin      bool              `json:"autoLogin" label:"自动登录"`
	DeviceInfo     DeviceInfoInLogin `json:"deviceInfo" label:"设备信息"`
	Id             string            `json:"id" label:"id"`
	MyId           string            `json:"my_id" label:"my_id"`
	DeviceId       string            `json:"device_id" label:"device_id"`
	Type           string            `json:"type" label:"type"`
	Uuid           string            `json:"uuid" label:"uuid"`
	DeviceUuid     string            `json:"device_uuid" label:"device_uuid"`
	Username       string            `json:"username" validate:"required,gte=2,lte=32" label:"用户名"`
	Password       string            `json:"password,omitempty" validate:"gte=4,lte=32" label:"密码"`
}

func (f *LoginForm) NormalizeDeviceId() string {
	if f == nil {
		return ""
	}
	for _, v := range []string{f.Id, f.MyId, f.DeviceId} {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

func (f *LoginForm) NormalizeUuid() string {
	if f == nil {
		return ""
	}
	for _, v := range []string{f.Uuid, f.DeviceUuid} {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

type UserListQuery struct {
	Page       uint   `json:"page" form:"page" validate:"required" label:"页码"`
	PageSize   uint   `json:"pageSize" form:"pageSize" validate:"required" label:"每页数量"`
	Status     int    `json:"status" form:"status" label:"状态"`
	Accessible string `json:"accessible" form:"accessible"`
}

type PeerListQuery struct {
	Page       uint   `json:"page" form:"page" validate:"required" label:"页码"`
	PageSize   uint   `json:"pageSize" form:"pageSize" validate:"required" label:"每页数量"`
	Status     int    `json:"status" form:"status" label:"状态"`
	Accessible string `json:"accessible" form:"accessible"`
}
