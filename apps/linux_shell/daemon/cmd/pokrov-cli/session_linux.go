//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
)

const sessionDir = "/var/lib/pokrov/cli"
const credentialName = "pokrov-cli-session"

type sessionStore struct {
	dir string
}

func (store sessionStore) lock() (*os.File, error) {
	if err := os.Mkdir(store.dir, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
		return nil, errors.New("Не удалось подготовить хранилище POKROV. Проверьте установку пакета.")
	}
	lock, err := os.OpenFile(filepath.Join(store.dir, "operation.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, errors.New("Не удалось открыть хранилище POKROV.")
	}
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lock.Close()
		return nil, errors.New("Дождитесь завершения другой команды pokrov-cli.")
	}
	return lock, nil
}

func (store sessionStore) load(ctx context.Context) (credentials, error) {
	var session credentials
	data, err := os.ReadFile(filepath.Join(store.dir, credentialName))
	if errors.Is(err, os.ErrNotExist) {
		return session, nil
	}
	if err != nil {
		return session, errors.New("Не удалось прочитать сессию POKROV.")
	}
	decoded, err := systemCredential(ctx, "decrypt", data)
	if err != nil || json.Unmarshal(decoded, &session) != nil || !session.valid() {
		return credentials{}, errors.New("Не удалось открыть сохранённую сессию. Войдите заново командой sudo pokrov-cli login.")
	}
	return session, nil
}

func (store sessionStore) save(ctx context.Context, session credentials) error {
	failure := errors.New("Не удалось сохранить сессию POKROV. Проверьте свободное место и повторите вход.")
	data, err := json.Marshal(session)
	if err != nil {
		return failure
	}
	encrypted, err := systemCredential(ctx, "encrypt", data)
	if err != nil {
		return failure
	}
	f, err := os.CreateTemp(store.dir, ".session-*")
	if err != nil {
		return failure
	}
	defer os.Remove(f.Name())
	_, writeErr := f.Write(encrypted)
	syncErr := f.Sync()
	closeErr := f.Close()
	if writeErr != nil || syncErr != nil || closeErr != nil {
		return failure
	}
	if err = os.Rename(f.Name(), filepath.Join(store.dir, credentialName)); err != nil {
		return failure
	}
	return nil
}

func (store sessionStore) remove() error {
	if err := os.Remove(filepath.Join(store.dir, credentialName)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return errors.New("Не удалось убрать локальную сессию POKROV.")
	}
	return nil
}

func systemCredential(ctx context.Context, operation string, data []byte) ([]byte, error) {
	args := []string{operation, "--name=" + credentialName}
	if operation == "encrypt" {
		args = append(args, "--with-key=host")
	}
	cmd := exec.CommandContext(ctx, "/usr/bin/systemd-creds", append(args, "-", "-")...)
	cmd.Stdin = bytes.NewReader(data)
	return cmd.Output()
}
