package main

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func loadQueueOwners(t *testing.T, dir string, configs []config) map[string]string {
	t.Helper()
	owners, seen := map[string]string{}, map[string]bool{}
	for _, cfg := range configs {
		store, err := openStore(filepath.Join(dir, queueDirectory(cfg)))
		noErr(t, err)
		saved := mustLoad(t, store, cfg)
		_ = store.Close()
		must(t, !seen[saved.Owner], "queue owner reused", saved.Owner)
		seen[saved.Owner], owners[queueDirectory(cfg)] = true, saved.Owner
	}
	return owners
}

func TestRepositoryConfigurationAndValidation(t *testing.T) {
	t.Run("fallback_separation_unsafe_queues_and_order_independence", func(t *testing.T) {
		base := testConfig
		base.DeviceID, base.Infrastructure = testDevice, "juhokoskela/yieldd-infra"
		configs, err := repositoryConfigs(base, "juhokoskela/GlassEQ,juhokoskela/yieldd,juhokoskela/yieldd-infra,juhokoskela/GlassEQServer", "juhokoskela/yieldd-infra", `"macos-26"`, "")
		must(t, err == nil && len(configs) == 8, configs, err)
		for _, cfg := range configs {
			must(t, cfg.LocalOnly == (cfg.Repository == base.Infrastructure) && (!cfg.LocalOnly || cfg.Fallback == "") &&
				(cfg.LocalOnly || (cfg.platform() == "linux" && cfg.Fallback == base.Fallback) || (cfg.platform() == "macos" && cfg.Fallback == `"macos-26"`)), cfg)
		}
		must(t, queueDirectory(configs[0]) == "queues/juhokoskela/glasseq/linux" && queueDirectory(configs[1]) == "queues/juhokoskela/glasseq/macos", configs[:2])

		b2 := testConfig
		b2.DeviceID = testDevice
		for _, tc := range []struct{ names, local string }{
			{"", ""}, {"example/a,", ""}, {"example/a,EXAMPLE/A", ""}, {"../a", ""}, {"example/..", ""},
			{"example/a/../../b", ""}, {strings.Repeat("example/a,", 16) + "example/b", ""},
			{"example/a", "example/b"}, {"example/infrastructure", ""},
		} {
			_, err := repositoryConfigs(b2, tc.names, tc.local, "", "")
			must(t, err != nil, "accepted", tc)
		}
		b2.DeviceID = ""
		_, err = repositoryConfigs(b2, "example/infrastructure", "example/infrastructure", "", "")
		must(t, err != nil, "local-only without Mac")

		cfgs, err := repositoryConfigs(testConfig, "example/a,example/b", "", `"macos-26"`, "")
		noErr(t, err)
		dir := filepath.Join(t.TempDir(), "state")
		root, err := openRepositoryStore(dir, cfgs)
		noErr(t, err)
		if other, err := openRepositoryStore(dir, cfgs); err == nil {
			other.Close()
			t.Fatal("deployment lock not exclusive")
		}
		owners := loadQueueOwners(t, dir, cfgs)
		_ = root.Close()
		reordered, err := repositoryConfigs(testConfig, "EXAMPLE/B, example/A", "", `"macos-26"`, "")
		noErr(t, err)
		root, err = openRepositoryStore(dir, reordered)
		noErr(t, err)
		defer root.Close()
		must(t, reflect.DeepEqual(owners, loadQueueOwners(t, dir, reordered)), "owners changed on reorder")

		named, err := repositoryConfigs(testConfig, "example/state.json", "", `"macos-26"`, "")
		noErr(t, err)
		dir2 := filepath.Join(t.TempDir(), "state2")
		var prev map[string]string
		for range 2 {
			r, err := openRepositoryStore(dir2, named)
			noErr(t, err)
			cur := loadQueueOwners(t, dir2, named)
			_ = r.Close()
			must(t, prev == nil || reflect.DeepEqual(prev, cur), "restart changed identities")
			prev = cur
		}
	})

	for _, tc := range []struct {
		name, path string
		symlink    bool
	}{
		{"legacy", "state.json", false}, {"legacy_macos", "macos/state.json", false},
		{"removed_repo", "queues/example/removed/linux/state.json", false},
		{"removed_platform", "queues/example/application/macos/state.json", false},
		{"symlink_root", "queues", true}, {"symlink_repo", "queues/example/application", true},
		{"symlink_journal", "queues/example/application/linux/state.json", true},
	} {
		t.Run("reject_layout/"+tc.name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "state")
			_ = os.Mkdir(dir, 0o700)
			file := filepath.Join(dir, tc.path)
			_ = os.MkdirAll(filepath.Dir(file), 0o700)
			if tc.symlink {
				noErr(t, os.Symlink(t.TempDir(), file))
			} else {
				noErr(t, os.WriteFile(file, []byte("retained cleanup state"), 0o600))
			}
			if store, err := openRepositoryStore(dir, []config{testConfig}); err == nil {
				store.Close()
				t.Fatal("unsafe layout accepted")
			}
			if !tc.symlink {
				data, err := os.ReadFile(file)
				must(t, err == nil && string(data) == "retained cleanup state", "state modified")
			}
		})
	}
}

func TestRepositoryRoutes(t *testing.T) {
	t.Run("providers_label_arrays_and_route_changes", func(t *testing.T) {
		base := testConfig
		base.DeviceID, base.Infrastructure, base.Fallback = testDevice, "juhokoskela/yieldd-infra", `"avrea-ubuntu-latest-arm-2-vcpu"`
		routes := `[{"repository":" SPLCompanyOy/LibreChat ","infrastructure":"SPLCompanyOy/yieldd-infra","fallback":"blacksmith-4vcpu-ubuntu-2404-arm"}]`
		configs, err := repositoryConfigs(base,
			"juhokoskela/GlassEQ,juhokoskela/yieldd,juhokoskela/yieldd-infra,juhokoskela/GlassEQServer,SPLCompanyOy/LibreChat",
			"juhokoskela/yieldd-infra", `"avrea-macos-26-8-vcpu"`, routes)
		must(t, err == nil && len(configs) == 10, configs, err)
		dir := t.TempDir()
		for _, cfg := range configs {
			infra, fb := base.Infrastructure, base.Fallback
			if cfg.Repository == "splcompanyoy/librechat" {
				infra, fb = "splcompanyoy/yieldd-infra", `"blacksmith-4vcpu-ubuntu-2404-arm"`
			}
			if cfg.platform() == "macos" {
				fb = `"avrea-macos-26-8-vcpu"`
			}
			if cfg.LocalOnly {
				fb = ""
			}
			must(t, cfg.Infrastructure == infra && cfg.Fallback == fb && cfg.DeviceID == testDevice, "wrong route", cfg)
			wkr, err := openPlatformCoordinator(t.Context(), cfg, filepath.Join(dir, queueDirectory(cfg)), "offline-token", true, defaultMaxFallbackRunners)
			noErr(t, err)
			api, ok := wkr.loop.worker.bootstrap.(*githubAPI)
			must(t, ok && api.infrastructure == infra && wkr.loop.worker.state.Config == cfg, "client/journal mismatch")
			wkr.close(t.Context())
		}
		arr, err := repositoryConfigs(testConfig, "example/application", "", "", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":["self-hosted","disposable","ARM64"]}]`)
		must(t, err == nil && len(arr) == 1 && arr[0].Infrastructure == "company/bootstrap" && arr[0].Fallback == `["self-hosted","disposable","ARM64"]`, arr, err)

		old, _ := repositoryConfigs(testConfig, "example/application", "", "", "")
		next, _ := repositoryConfigs(testConfig, "example/application", "", "", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":"runner"}]`)
		store, err := openStore(filepath.Join(t.TempDir(), queueDirectory(old[0])))
		noErr(t, err)
		defer store.Close()
		saved := mustLoad(t, store, old[0])
		saved.ScaleSetID = 1
		saved.Leases = map[string]*lease{fixtureRunner: {Name: fixtureRunner, Created: time.Now().UTC(), RunnerID: 99, RunID: 101, DispatchIntent: true}}
		noErr(t, store.save(saved))
		_, err = store.load(next[0])
		must(t, err != nil && strings.Contains(err.Error(), "state belongs to a different configuration"), err)
		must(t, reflect.DeepEqual(saved, mustLoad(t, store, old[0])), "original identity changed")

		c, _, store2 := multipleFallbackFixture(t, 1)
		c.state.Config.Fallback = `["arm64", "runner"]`
		mustDemand(t, c, 1)
		reqCfg := c.state.Config
		reqCfg.Fallback = "[ \"arm64\",\n \"r\\u0075nner\" ]"
		must(t, reflect.DeepEqual(mustLoad(t, store2, reqCfg), c.state), "reformatted labels changed active queue")
		reqCfg.Fallback = `["arm64","other"]`
		_, err = store2.load(reqCfg)
		must(t, err != nil, "active lease accepted different target")

		c3, _, store3, req := localFixture(t)
		mustComplete(t, c3, req)
		old3 := mustLoad(t, store3, c3.state.Config)
		nextCfg := c3.state.Config
		nextCfg.Fallback = `"other-provider"`
		s := mustLoad(t, store3, nextCfg)
		must(t, s.Owner == old3.Owner && s.ScaleSetID == old3.ScaleSetID && s.Config == nextCfg && mustLoad(t, store3, nextCfg).Owner == old3.Owner, s)
		c3.state = s
		mustComplete(t, c3, req)
	})

	for _, tc := range []struct{ name, routes, local string }{
		{"malformed", `[{`, ""}, {"not_array", `{}`, ""}, {"null", `null`, ""}, {"trailing", `[] []`, ""},
		{"unknown_field", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":"runner","typo":true}]`, ""},
		{"unknown_repo", `[{"repository":"example/other","infrastructure":"company/bootstrap","fallback":"runner"}]`, ""},
		{"missing_repo", `[{"infrastructure":"company/bootstrap","fallback":"runner"}]`, ""},
		{"missing_infra", `[{"repository":"example/application","fallback":"runner"}]`, ""},
		{"invalid_infra", `[{"repository":"example/application","infrastructure":"company/../bootstrap","fallback":"runner"}]`, ""},
		{"self_bootstrap", `[{"repository":"example/application","infrastructure":"EXAMPLE/APPLICATION","fallback":"runner"}]`, ""},
		{"missing_fallback", `[{"repository":"example/application","infrastructure":"company/bootstrap"}]`, ""},
		{"null_fallback", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":null}]`, ""},
		{"empty_labels", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":[]}]`, ""},
		{"recursive", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":"yieldd"}]`, ""},
		{"duplicate", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":"runner"},{"repository":"EXAMPLE/APPLICATION","infrastructure":"company/other","fallback":"other"}]`, ""},
		{"local_only", `[{"repository":"example/application","infrastructure":"company/bootstrap","fallback":"runner"}]`, "example/application"},
	} {
		t.Run("reject/"+tc.name, func(t *testing.T) {
			base := testConfig
			base.DeviceID = testDevice
			_, err := repositoryConfigs(base, "example/application", tc.local, "", tc.routes)
			must(t, err != nil, "invalid route accepted")
		})
	}
}

func TestRepositoryGrammarBeforeCaseFolding(t *testing.T) {
	for _, tc := range []struct {
		name  string
		valid bool
	}{
		{"A/._-", true}, {strings.Repeat("a", 39) + "/b", true}, {strings.Repeat("a", 40) + "/b", false},
		{"a/" + strings.Repeat("b", 100), true}, {"a/" + strings.Repeat("b", 101), false},
		{"-a/b", false}, {"a-/b", false}, {"a/.", false}, {"a/..", false}, {"K/repo", false}, {"a/K", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := testConfig
			cfg.Repository = tc.name
			if err := cfg.validate(); (err == nil) != tc.valid {
				t.Fatal(err)
			}
			names, err := repositoryList(tc.name)
			if (err == nil) != tc.valid || tc.valid && names[0] != strings.ToLower(tc.name) {
				t.Fatal(names, err)
			}
		})
	}
	for _, route := range []string{`[{"repository":"K/repo","infrastructure":"a/b"}]`, `[{"repository":"k/repo","infrastructure":"K/repo"}]`} {
		if _, err := parseRepositoryRoutes(route, []string{"k/repo"}, nil); err == nil {
			t.Fatal("route folded non-ASCII identifier")
		}
	}
}
