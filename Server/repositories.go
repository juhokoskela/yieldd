package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/google/uuid"
)

func repositoryConfigs(base config, repositories, localOnly, macOSFallback, routesJSON string) ([]config, error) {
	names, err := repositoryList(repositories)
	if err != nil {
		return nil, err
	}
	var local []string
	if localOnly != "" {
		if local, err = repositoryList(localOnly); err != nil {
			return nil, err
		}
	}
	for _, name := range local {
		if !slices.Contains(names, name) {
			return nil, errors.New("local-only repositories must also appear in --repositories")
		}
	}
	routes, err := parseRepositoryRoutes(routesJSON, names, local)
	if err != nil {
		return nil, err
	}
	var configs []config
	for _, name := range names {
		c := base
		c.Repository, c.LocalOnly = name, slices.Contains(local, name)
		if route, ok := routes[name]; ok {
			c.Infrastructure, c.Fallback = route.Infrastructure, string(route.Fallback)
		}
		platforms := []config{c}
		if macOSFallback != "" {
			mac := c
			mac.Platform, mac.Fallback = "macos", macOSFallback
			platforms = append(platforms, mac)
		}
		for _, queue := range platforms {
			if queue.LocalOnly {
				queue.Fallback = ""
			}
			if err := queue.validate(); err != nil {
				return nil, fmt.Errorf("repository %s: %w", name, err)
			}
			configs = append(configs, queue)
		}
	}
	return configs, nil
}

type repositoryRoute struct {
	Repository     string          `json:"repository"`
	Infrastructure string          `json:"infrastructure"`
	Fallback       json.RawMessage `json:"fallback"`
}

func parseRepositoryRoutes(value string, repositories, localOnly []string) (map[string]repositoryRoute, error) {
	if value == "" {
		return nil, nil
	}
	var entries []repositoryRoute
	if trailing, err := decodeStrictJSON(strings.NewReader(value), &entries); err != nil {
		if trailing {
			return nil, errors.New("unexpected trailing repository-routes data")
		}
		return nil, fmt.Errorf("parse repository-routes: %w", err)
	}
	if entries == nil {
		return nil, errors.New("repository-routes must be a JSON array")
	}
	routes := make(map[string]repositoryRoute, len(entries))
	for _, entry := range entries {
		entry.Repository = strings.TrimSpace(entry.Repository)
		entry.Infrastructure = strings.TrimSpace(entry.Infrastructure)
		if !validRepositoryName(entry.Repository) || !validRepositoryName(entry.Infrastructure) {
			return nil, errors.New("route repository and infrastructure must be OWNER/REPOSITORY")
		}
		entry.Repository = strings.ToLower(entry.Repository)
		entry.Infrastructure = strings.ToLower(entry.Infrastructure)
		if !slices.Contains(repositories, entry.Repository) {
			return nil, fmt.Errorf("repository route %q must also appear in --repositories", entry.Repository)
		}
		if slices.Contains(localOnly, entry.Repository) {
			return nil, fmt.Errorf("local-only repository %s cannot configure a hosted route", entry.Repository)
		}
		if _, ok := routes[entry.Repository]; ok {
			return nil, fmt.Errorf("duplicate repository route %s", entry.Repository)
		}
		routes[entry.Repository] = entry
	}
	return routes, nil
}

func repositoryList(value string) ([]string, error) {
	names := strings.Split(value, ",")
	if len(names) > 16 {
		return nil, errors.New("at most 16 repositories are supported")
	}
	seen := map[string]bool{}
	for i, name := range names {
		name = strings.TrimSpace(name)
		if !validRepositoryName(name) {
			return nil, errors.New("repositories must be a comma-separated list of OWNER/REPOSITORY names")
		}
		name = strings.ToLower(name)
		if seen[name] {
			return nil, fmt.Errorf("duplicate repository %s", name)
		}
		seen[name], names[i] = true, name
	}
	return names, nil
}

func queueDirectory(c config) string { return filepath.Join("queues", c.Repository, c.platform()) }

func openRepositoryStore(directory string, configs []config) (_ *stateStore, err error) {
	store, err := openStore(directory)
	if err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			store.Close()
		}
	}()
	for _, path := range []string{"state.json", "macos/state.json"} {
		if _, err := store.root.Lstat(path); err == nil {
			return nil, errors.New("single-repository state found; recover it with the previous version before using a new state volume for multiple repositories")
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
	}
	if info, err := store.root.Lstat("queues"); err == nil {
		if !info.IsDir() {
			return nil, errors.New("queues must be a directory, not a symlink or file")
		}
	} else if errors.Is(err, os.ErrNotExist) {
		return store, nil
	} else {
		return nil, err
	}
	allowed := map[string]bool{}
	for _, c := range configs {
		allowed[filepath.ToSlash(filepath.Join(queueDirectory(c), "state.json"))] = true
	}
	err = fs.WalkDir(store.root.FS(), "queues", func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("queue state cannot contain a symlink: %s", path)
		}
		if !entry.IsDir() && entry.Name() == "state.json" && !allowed[path] {
			return fmt.Errorf("saved queue %s is not configured; restore its repository and platform, finish recovery, then archive its queue directory before removing it", path)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return store, nil
}

type config struct {
	Repository     string `json:"repository"`
	Infrastructure string `json:"infrastructure"`
	Fallback       string `json:"fallback"`
	DeviceID       string `json:"device_id,omitempty"`
	Platform       string `json:"platform,omitempty"`
	LocalOnly      bool   `json:"local_only,omitempty"`
}

func (c config) platform() string {
	if c.Platform == "macos" {
		return "macos"
	}
	return "linux"
}

func (c config) scaleSetName() string {
	if c.platform() == "macos" {
		return "yieldd-macos"
	}
	return "yieldd"
}

var repositoryPattern = regexp.MustCompile(`^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?/[A-Za-z0-9_.-]{1,100}$`)

func validRepositoryName(value string) bool {
	_, name, _ := strings.Cut(value, "/")
	return repositoryPattern.MatchString(value) && name != "." && name != ".."
}

func (c config) validate() error {
	if c.Platform != "" && c.Platform != "macos" {
		return errors.New("invalid coordinator platform")
	}
	if c.DeviceID != "" {
		if id, err := uuid.Parse(c.DeviceID); err != nil || id.String() != c.DeviceID {
			return errors.New("device-id must be a lowercase UUID")
		}
	}
	if !validRepositoryName(c.Repository) || !validRepositoryName(c.Infrastructure) {
		return errors.New("repository and infrastructure must be OWNER/REPOSITORY")
	}
	if strings.EqualFold(c.Repository, c.Infrastructure) && !c.LocalOnly {
		return errors.New("application and infrastructure repositories must differ")
	}
	if c.LocalOnly {
		if c.DeviceID == "" || c.Fallback != "" {
			return errors.New("local-only queues require a device and cannot configure a fallback")
		}
		return nil
	}
	labels, err := fallbackLabels(c.Fallback)
	if err != nil {
		return err
	}
	if len(labels) == 0 {
		return errors.New("fallback must contain at least one label")
	}
	for _, label := range labels {
		if strings.TrimSpace(label) != label || label == "" || len(label) > 255 || strings.EqualFold(label, "yieldd") || strings.EqualFold(label, "yieldd-linux") || strings.EqualFold(label, "yieldd-macos") || strings.ContainsAny(label, "\x00\r\n") {
			return errors.New("fallback labels must be nonempty and cannot target a yieldd scale set")
		}
	}
	return nil
}

func fallbackLabels(value string) ([]string, error) {
	var label string
	var labels []string
	if json.Unmarshal([]byte(value), &label) == nil {
		return []string{label}, nil
	}
	if json.Unmarshal([]byte(value), &labels) == nil {
		return labels, nil
	}
	return nil, errors.New("fallback must be a JSON label string or array")
}

func (c config) sameRoute(other config) bool {
	if c == other {
		return true
	}
	raw := c.Fallback
	c.Fallback = other.Fallback
	if c != other || c.LocalOnly {
		return false
	}
	left, err := fallbackLabels(raw)
	if err != nil {
		return false
	}
	right, err := fallbackLabels(other.Fallback)
	return err == nil && slices.Equal(left, right)
}
