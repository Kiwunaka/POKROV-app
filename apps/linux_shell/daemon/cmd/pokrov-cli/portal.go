//go:build linux

package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
)

const portalURL = "https://app.pokrov.space"
const maximumPortalResponse = 2 * 1024 * 1024

var nodeCodePattern = regexp.MustCompile("^[a-z0-9][a-z0-9_-]{0,31}$")

type credentials struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	AccountID    string `json:"canonical_account_id"`
}

func (session credentials) valid() bool {
	return session.AccessToken != "" && session.RefreshToken != "" && session.AccountID != ""
}

type sessionReply struct {
	OK               bool        `json:"ok"`
	ExistingDevice   bool        `json:"existing_device"`
	CanonicalAccount string      `json:"canonical_account_id"`
	Session          credentials `json:"session"`
}

type managedProfile struct {
	Status       string          `json:"status"`
	Format       string          `json:"config_format"`
	Config       json.RawMessage `json:"config_payload"`
	SmartConnect struct {
		Selected  string `json:"selected_node_code"`
		Shortlist []struct {
			Code string `json:"code"`
		} `json:"shortlist"`
	} `json:"smart_connect"`
}

type portal struct {
	base   string
	client *http.Client
}

func newPortal() portal {
	return portal{base: portalURL, client: &http.Client{
		Timeout: 25 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}}
}

type portalError struct {
	status int
	code   string
}

func (err portalError) Error() string {
	switch err.code {
	case "device_limit_reached":
		return "Лимит устройств исчерпан. Отвяжите старое устройство в аккаунте POKROV."
	case "pairing_code_invalid":
		return "Код не подошёл. Проверьте восемь символов."
	case "pairing_code_expired", "pairing_code_used":
		return "Код больше не действует. Создайте новый на уже связанном устройстве."
	}
	switch err.status {
	case http.StatusUnauthorized:
		return "Войдите заново командой sudo pokrov-cli login."
	case http.StatusForbidden:
		return "Проверьте, что на аккаунте активен доступ и есть место для устройства."
	case http.StatusConflict:
		return "Запрошенный сервер или код сейчас недоступен."
	case http.StatusTooManyRequests:
		return "Слишком много попыток. Повторите запрос через минуту."
	default:
		return fmt.Sprintf("POKROV отклонил запрос (HTTP %d).", err.status)
	}
}

func (api portal) request(ctx context.Context, method, path, token string, body any, result any) error {
	var data []byte
	if body != nil {
		data, _ = json.Marshal(body)
	}
	request, err := http.NewRequestWithContext(ctx, method, api.base+path, bytes.NewReader(data))
	if err != nil {
		return errors.New("Не удалось подготовить запрос к POKROV.")
	}
	request.Header.Set("Accept", "application/json")
	request.Header.Set("User-Agent", "POKROV-CLI/"+version)
	request.Header.Set("X-POKROV-Access-Preparing", "1")
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	response, err := api.client.Do(request)
	if err != nil {
		return errors.New("Сервер POKROV не ответил. Проверьте интернет и повторите команду.")
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		var failure struct {
			Detail struct {
				Code string `json:"code"`
			} `json:"detail"`
		}
		_ = json.NewDecoder(io.LimitReader(response.Body, 8192)).Decode(&failure)
		return portalError{status: response.StatusCode, code: failure.Detail.Code}
	}
	data, err = io.ReadAll(io.LimitReader(response.Body, maximumPortalResponse+1))
	if err != nil || len(data) > maximumPortalResponse || json.Unmarshal(data, result) != nil {
		return errors.New("Получен неполный ответ от POKROV.")
	}
	return nil
}

func (api portal) claim(ctx context.Context, code string, previous credentials) (credentials, error) {
	var installID [16]byte
	if _, err := rand.Read(installID[:]); err != nil {
		return credentials{}, errors.New("Не удалось создать идентификатор устройства.")
	}
	var reply sessionReply
	err := api.request(ctx, http.MethodPost, "/api/client/device-pairing/claim", previous.AccessToken, map[string]string{
		"code": code, "install_id": "linux-cli-" + hex.EncodeToString(installID[:]),
		"platform": "linux", "device_name": "POKROV CLI", "app_version": version,
	}, &reply)
	if err != nil {
		return credentials{}, err
	}
	if reply.OK && reply.ExistingDevice && previous.valid() && reply.CanonicalAccount == previous.AccountID {
		return previous, nil
	}
	if !reply.OK || !reply.Session.valid() || reply.CanonicalAccount != reply.Session.AccountID {
		return credentials{}, errors.New("POKROV не подтвердил вход на этом устройстве.")
	}
	return reply.Session, nil
}

func (api portal) refresh(ctx context.Context, old credentials) (credentials, error) {
	var reply sessionReply
	err := api.request(ctx, http.MethodPost, "/api/client/session/refresh", "", map[string]string{
		"refresh_token": old.RefreshToken,
	}, &reply)
	if err != nil {
		return credentials{}, err
	}
	if !reply.OK || !reply.Session.valid() || reply.Session.AccountID != old.AccountID {
		return credentials{}, errors.New("POKROV не подтвердил обновление сессии.")
	}
	return reply.Session, nil
}

func (api portal) managed(ctx context.Context, store sessionStore, node string) (managedProfile, error) {
	var profile managedProfile
	session, err := store.load(ctx)
	if err != nil {
		return profile, err
	}
	if !session.valid() {
		return profile, errors.New("Сначала войдите командой sudo pokrov-cli login.")
	}
	path := "/api/client/profile/managed"
	if node != "" {
		path += "?selected_node_code=" + url.QueryEscape(node)
	}
	for attempt := 0; attempt < 6; attempt++ {
		profile = managedProfile{}
		err = api.request(ctx, http.MethodGet, path, session.AccessToken, nil, &profile)
		var failure portalError
		if attempt == 0 && errors.As(err, &failure) && failure.status == http.StatusUnauthorized {
			session, err = api.refresh(ctx, session)
			if err != nil {
				return profile, err
			}
			if err = store.save(ctx, session); err != nil {
				return profile, err
			}
			continue
		}
		if err != nil || profile.Status != "access_preparing" {
			return profile, err
		}
		select {
		case <-ctx.Done():
			return profile, ctx.Err()
		case <-time.After(2 * time.Second):
		}
	}
	return profile, errors.New("POKROV ещё готовит доступ. Повторите команду через несколько секунд.")
}

func normalizeNode(value string) (string, error) {
	code := strings.ToLower(strings.TrimSpace(value))
	if code == "auto" {
		return "", nil
	}
	if !nodeCodePattern.MatchString(code) {
		return "", errors.New("Укажите код сервера из списка sudo pokrov-cli servers.")
	}
	return code, nil
}
