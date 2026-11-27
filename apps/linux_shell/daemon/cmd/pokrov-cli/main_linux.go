//go:build linux

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"regexp"
	"strings"
	"syscall"
	"time"

	"github.com/Kiwunaka/pokrov-app/linux-daemon/internal/auth"
	"github.com/Kiwunaka/pokrov-app/linux-daemon/internal/protocol"
	"golang.org/x/term"
)

var version = "dev"

const usage = `POKROV CLI

  sudo pokrov-cli login
  sudo pokrov-cli servers
  sudo pokrov-cli connect [--ssh-port 22] [сервер]
       pokrov-cli status
  sudo pokrov-cli disconnect
  sudo pokrov-cli logout

Код входа можно создать на телефоне в профиле POKROV.
Без кода сервера POKROV выбирает сервер автоматически.
Укажите порт SSH на сервере. Значение 0 отключает исключение для SSH.
`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:]); err != nil {
		if ctx.Err() != nil {
			fmt.Fprintln(os.Stderr, "Команда прервана.")
			os.Exit(130)
		}
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string) error {
	if len(args) == 0 || len(args) == 1 && (args[0] == "help" || args[0] == "--help" || args[0] == "-h") {
		fmt.Print(usage)
		return nil
	}
	if len(args) == 1 && args[0] == "--version" {
		fmt.Println(version)
		return nil
	}
	command := args[0]
	var sshPort uint
	var node string
	switch command {
	case "connect":
		flags := flag.NewFlagSet(command, flag.ContinueOnError)
		flags.SetOutput(io.Discard)
		flags.UintVar(&sshPort, "ssh-port", 22, "")
		if err := flags.Parse(args[1:]); errors.Is(err, flag.ErrHelp) {
			fmt.Print(usage)
			return nil
		} else if err != nil || sshPort > 65535 || flags.NArg() > 1 {
			return errors.New("Формат команды: sudo pokrov-cli connect [--ssh-port 22] [сервер].")
		}
		if flags.NArg() == 1 {
			value, err := normalizeNode(flags.Arg(0))
			if err != nil {
				return err
			}
			node = value
		}
	case "login", "servers", "status", "disconnect", "logout":
		if len(args) != 1 {
			return errors.New("Проверьте синтаксис команды в pokrov-cli --help.")
		}
	default:
		return errors.New("Неизвестная команда. Список команд доступен в pokrov-cli --help.")
	}
	if command == "status" {
		snapshot, err := daemonRequest(ctx, "status", nil)
		if err != nil {
			return err
		}
		if snapshot.Phase == "running" && snapshot.CoreEgressValidated != nil && *snapshot.CoreEgressValidated {
			fmt.Println("VPN подключён. Трафик подтверждён.")
		} else if snapshot.Phase == "running" {
			fmt.Println("Туннель запущен. Проверка трафика не завершена.")
		} else if snapshot.LastFailureKind != "" && snapshot.MessageCode != "host_unsupported" {
			return daemonFailure(snapshot.LastFailureKind)
		} else if !snapshot.SupportsLiveConnect {
			return daemonFailure("linux_host_unsupported")
		} else {
			fmt.Println("VPN отключён.")
		}
		return nil
	}
	if os.Geteuid() != 0 {
		return fmt.Errorf("Запустите команду через sudo: sudo pokrov-cli %s.", command)
	}
	store := sessionStore{dir: sessionDir}
	lock, err := store.lock()
	if err != nil {
		return err
	}
	defer lock.Close()
	if command == "disconnect" {
		if _, err = daemonRequest(ctx, "disconnect", nil); err != nil {
			return err
		}
		fmt.Println("VPN отключён.")
		return nil
	}

	portal := newPortal()
	switch command {
	case "login":
		code, err := readCode(ctx)
		if err != nil {
			return err
		}
		previous, _ := store.load(ctx)
		session, err := portal.claim(ctx, code, previous)
		if err != nil {
			return err
		}
		if err = store.save(ctx, session); err != nil {
			return err
		}
		fmt.Println("Вход выполнен. Команда sudo pokrov-cli connect подключит VPN.")
	case "servers":
		managed, err := portal.managed(ctx, store, "")
		if err != nil {
			return err
		}
		fmt.Println("auto	Автоматический выбор")
		for _, entry := range managed.SmartConnect.Shortlist {
			if nodeCodePattern.MatchString(entry.Code) {
				fmt.Println(entry.Code)
			}
		}
	case "connect":
		snapshot, err := daemonRequest(ctx, "status", nil)
		if err != nil {
			return err
		}
		if snapshot.Phase == "running" {
			return daemonFailure("linux_runtime_busy")
		}
		if !snapshot.SupportsLiveConnect {
			return daemonFailure("linux_host_unsupported")
		}
		managed, err := portal.managed(ctx, store, node)
		if err != nil {
			return err
		}
		request, err := managed.connection(node, uint16(sshPort))
		if err != nil {
			return err
		}
		if _, err = daemonRequest(ctx, "connect_profile", request); err != nil {
			return err
		}
		fmt.Println("VPN подключён. Трафик подтверждён.")
	case "logout":
		session, err := store.load(ctx)
		if err != nil {
			return err
		}
		if session.valid() {
			snapshot, err := daemonRequest(ctx, "status", nil)
			if err != nil {
				return err
			}
			if snapshot.Phase == "running" {
				return errors.New("Перед выходом отключите VPN командой sudo pokrov-cli disconnect.")
			}
			var receipt struct {
				OK bool `json:"ok"`
			}
			var failure portalError
			err = portal.request(ctx, http.MethodPost, "/api/client/session/revoke", session.AccessToken, nil, &receipt)
			if errors.As(err, &failure) && failure.status == http.StatusUnauthorized {
				session, err = portal.refresh(ctx, session)
				if err == nil {
					if err = store.save(ctx, session); err != nil {
						return err
					}
					err = portal.request(ctx, http.MethodPost, "/api/client/session/revoke", session.AccessToken, nil, &receipt)
				}
			}
			if err != nil && (!errors.As(err, &failure) || failure.status != http.StatusUnauthorized) {
				return err
			}
			if err == nil && !receipt.OK {
				return errors.New("POKROV не подтвердил выход.")
			}
			if err = store.remove(); err != nil {
				return err
			}
		}
		fmt.Println("Выход из CLI выполнен.")
	}
	return nil
}

var pairingCodePattern = regexp.MustCompile("^[A-Z0-9]{8}$")

func readCode(ctx context.Context) (string, error) {
	const invalidCode = "Введите восемь символов кода привязки устройства."
	var input string
	fd := int(os.Stdin.Fd())
	if term.IsTerminal(fd) {
		fmt.Fprint(os.Stderr, "Одноразовый код из приложения: ")
		state, err := term.GetState(fd)
		if err != nil {
			return "", errors.New(invalidCode)
		}
		restore := context.AfterFunc(ctx, func() {
			_ = term.Restore(fd, state)
			fmt.Fprintln(os.Stderr)
			os.Exit(130)
		})
		data, err := term.ReadPassword(fd)
		restore()
		fmt.Fprintln(os.Stderr)
		if err != nil {
			return "", errors.New(invalidCode)
		}
		input = string(data)
	} else {
		var err error
		input, err = bufio.NewReader(io.LimitReader(os.Stdin, 33)).ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			return "", errors.New(invalidCode)
		}
	}
	code := strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(input), "-", ""))
	if len(input) > 32 || !pairingCodePattern.MatchString(code) {
		return "", errors.New(invalidCode)
	}
	return code, nil
}

func daemonRequest(ctx context.Context, action string, input any) (*protocol.Snapshot, error) {
	const socket = "/run/pokrov/pokrov-linuxd.sock"
	unavailable := errors.New("Служба POKROV недоступна. Проверьте systemctl status pokrov-linuxd.socket.")
	dialer := net.Dialer{Timeout: 5 * time.Second}
	connection, err := dialer.DialContext(ctx, "unix", socket)
	if err != nil {
		return nil, unavailable
	}
	defer connection.Close()
	peer, err := auth.PeerFrom(connection.(*net.UnixConn))
	if err != nil || peer.UID != 0 {
		return nil, unavailable
	}
	if input == nil {
		input = struct{}{}
	}
	payload, err := json.Marshal(input)
	if err != nil {
		return nil, daemonFailure("linux_profile_invalid")
	}
	request := protocol.Request{
		Protocol: protocol.Version, Action: action, Payload: payload,
		RequestID: fmt.Sprintf("cli-%d-%d", os.Getpid(), time.Now().UnixNano()),
	}
	frame, err := json.Marshal(request)
	if err != nil || len(frame)+1 > protocol.MaximumRequestBytes {
		return nil, daemonFailure("linux_profile_invalid")
	}
	_ = connection.SetDeadline(time.Now().Add(130 * time.Second))
	if _, err = connection.Write(append(frame, '\n')); err != nil {
		return nil, unavailable
	}
	stop := context.AfterFunc(ctx, func() {
		if request.IsConnect() {
			_ = connection.SetWriteDeadline(time.Now().Add(2 * time.Second))
			_, _ = connection.Write([]byte{0x03})
			_ = connection.SetReadDeadline(time.Now().Add(35 * time.Second))
		} else {
			_ = connection.Close()
		}
	})
	defer stop()
	line, err := bufio.NewReaderSize(connection, 65536).ReadSlice('\n')
	var response protocol.Response
	if err != nil || json.Unmarshal(line, &response) != nil ||
		response.Protocol != protocol.Version || response.RequestID != request.RequestID {
		return nil, unavailable
	}
	if !response.OK {
		return nil, daemonFailure(response.ErrorCode)
	}
	if response.Snapshot == nil {
		return nil, unavailable
	}
	return response.Snapshot, nil
}

func daemonFailure(code string) error {
	switch code {
	case "linux_host_unsupported":
		return errors.New("Для VPN нужны Ubuntu 24.04 x86-64, systemd-resolved и активный NetworkManager или systemd-networkd.")
	case "linux_runtime_busy":
		return errors.New("Служба занята. Отключите активный VPN командой sudo pokrov-cli disconnect и повторите подключение.")
	case "linux_profile_invalid":
		return errors.New("Служба отклонила профиль VPN. Попробуйте другой сервер.")
	case "linux_egress_unverified":
		return errors.New("Трафик через выбранный VPN не прошёл проверку. Попробуйте другой сервер.")
	case "linux_authorization_denied":
		return errors.New("Для изменения состояния VPN нужны права sudo.")
	default:
		return errors.New("Служба не завершила операцию. Проверьте sudo journalctl -u pokrov-linuxd.")
	}
}
