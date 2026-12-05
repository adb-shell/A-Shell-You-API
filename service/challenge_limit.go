package service

import (
	"sync"
	"time"
)

// Bound unauthenticated challenge traffic and memory, including shared NATs.
// Reverse proxies must configure trusted proxies; this global budget does not
// depend on the caller's forwarded IP headers.
var challengeBudget = struct {
	sync.Mutex
	second int64
	count  int
	minute int64
	ips    map[string]int
}{ips: make(map[string]int)}

func AllowDeviceChallenge(ip string) bool {
	challengeBudget.Lock()
	defer challengeBudget.Unlock()
	now := time.Now().Unix()
	if challengeBudget.minute != now/60 {
		challengeBudget.minute = now / 60
		challengeBudget.ips = make(map[string]int)
	}
	if challengeBudget.second != now {
		challengeBudget.second = now
		challengeBudget.count = 0
	}
	if challengeBudget.count >= 300 || challengeBudget.ips[ip] >= 1200 {
		return false
	}
	if _, found := challengeBudget.ips[ip]; !found && len(challengeBudget.ips) >= 10000 {
		return false
	}
	challengeBudget.count++
	challengeBudget.ips[ip]++
	return true
}
